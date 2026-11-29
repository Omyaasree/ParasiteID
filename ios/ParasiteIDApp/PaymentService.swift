import Combine
import Foundation
import OSLog
import StoreKit

/// Buys scan credits through StoreKit 2.
///
/// ## Why In-App Purchase and not Stripe
///
/// App Store Review Guideline 3.1.1 requires In-App Purchase for digital content or features
/// consumed inside the app. Taking a dollar through Stripe or a web checkout for in-app scans
/// is a rejection, not a shortcut. Apple takes 15 % under the Small Business Program (30 %
/// above $1 M/year), so $0.99 nets about $0.84.
///
/// ## Consumables cannot be restored
///
/// `credits3` is a **consumable** product. Apple does not restore consumables, so the balance
/// has to live on the device (`CreditStore`) or on a server keyed to an account. This project
/// keeps it on the device; see `docs/PAYMENT.md` for what that costs.
///
/// ## Running this without an Apple Developer account
///
/// `ParasiteID.storekit` is a StoreKit **configuration file**. With it selected in the scheme,
/// the whole purchase flow runs locally against a fake App Store — no $99 membership, no App
/// Store Connect record, no bank details, no real money. That is what the 9 December demo
/// runs on. Shipping for real needs the paid membership and a signed Paid Applications
/// Agreement, which needs the business entity's tax and banking details from the sponsor.
@MainActor
final class PaymentService: ObservableObject {

    /// The product identifier. Must match `ParasiteID.storekit` and, later, App Store Connect.
    static let productID = "com.parasiteid.credits3"

    /// Credits granted per purchase. The business model lives here and in the `.storekit`
    /// price, nowhere else, so changing the offer is a two-line edit.
    static let creditsPerPurchase = 3

    @Published private(set) var product: Product?
    @Published private(set) var state: State = .idle

    enum State: Equatable {
        case idle
        case loading
        case purchasing
        /// Credits were added. Carries how many, for the confirmation message.
        case purchased(Int)
        case failed(String)
    }

    private let credits: CreditStore
    private var updatesTask: Task<Void, Never>?
    private static let log = Logger(subsystem: "ParasiteID", category: "payment")

    init(credits: CreditStore) {
        self.credits = credits
        // Transactions can arrive outside a purchase call — interrupted purchases, Ask to Buy
        // approvals, or a purchase made on another device. Without this listener those are
        // paid for and never credited.
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                await self?.handle(update)
            }
        }
    }

    deinit { updatesTask?.cancel() }

    /// Price string for the button, e.g. "$0.99". Nil until the product loads.
    var displayPrice: String? { product?.displayPrice }

    // MARK: - Loading

    func loadProduct() async {
        guard product == nil else { return }
        state = .loading
        do {
            let products = try await Product.products(for: [Self.productID])
            guard let first = products.first else {
                // Almost always a configuration problem: no .storekit file selected in the
                // scheme, or the product ID does not match App Store Connect.
                Self.log.error("no product returned for \(Self.productID, privacy: .public)")
                state = .failed("Credits aren't available right now.")
                return
            }
            product = first
            state = .idle
        } catch {
            Self.log.error("product load failed: \(String(describing: error), privacy: .public)")
            state = .failed("Couldn't reach the App Store. Check your connection.")
        }
    }

    // MARK: - Buying

    func purchase() async {
        guard let product else {
            state = .failed("Credits aren't available right now.")
            return
        }

        state = .purchasing
        do {
            switch try await product.purchase() {
            case .success(let verification):
                await handle(verification)
            case .userCancelled:
                state = .idle
            case .pending:
                // Ask to Buy, or a payment needing approval. The listener credits it later.
                state = .failed("That purchase needs approval before it completes.")
            @unknown default:
                state = .idle
            }
        } catch {
            Self.log.error("purchase failed: \(String(describing: error), privacy: .public)")
            state = .failed("The purchase didn't go through. You haven't been charged.")
        }
    }

    // MARK: - Crediting

    /// Verifies a transaction, credits it, then finishes it.
    ///
    /// Order matters: credits are written to the Keychain **before** `finish()`. If the app
    /// dies in between, StoreKit redelivers the unfinished transaction and `CreditStore`
    /// deduplicates on the transaction ID, so the user is credited exactly once either way.
    private func handle(_ verification: VerificationResult<Transaction>) async {
        guard case .verified(let transaction) = verification else {
            Self.log.error("unverified transaction rejected")
            state = .failed("That purchase couldn't be verified.")
            return
        }

        guard transaction.productID == Self.productID else {
            await transaction.finish()
            return
        }

        let granted = credits.grant(Self.creditsPerPurchase,
                                    transactionID: String(transaction.id))
        await transaction.finish()

        if granted {
            state = .purchased(Self.creditsPerPurchase)
        } else {
            state = .idle
        }
    }
}
