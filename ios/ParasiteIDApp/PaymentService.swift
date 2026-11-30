import Combine
import Foundation
import OSLog
import StoreKit

/// One purchasable bundle of scans.
struct CreditBundle: Equatable {
    let productID: String
    let credits: Int
}

/// Buys scan credits through StoreKit 2. No account, no sign-up, no server: the buyer's Apple ID
/// is the only identity involved, and the balance lives on the device (`CreditStore`).
///
/// ## Why In-App Purchase and not Stripe
///
/// App Store Review Guideline 3.1.1 requires In-App Purchase for digital features consumed
/// inside the app. Taking money through a web checkout for in-app scans is a rejection.
///
/// ## A paid purchase cannot be lost
///
/// A transaction is only `finish()`ed **after** its credits are saved to the device. Until it is
/// finished, StoreKit keeps it and redelivers it, on the next launch and through
/// `Transaction.updates`. So if the app is killed mid-purchase, the Keychain is briefly
/// unavailable, or the user closes the sheet, the purchase is still credited the next time
/// the app runs. `CreditStore` deduplicates on transaction ID, so it is credited exactly once.
///
/// ## Running this without an Apple Developer account
///
/// `ParasiteID.storekit` is a StoreKit configuration file. With it selected in the scheme, the
/// whole purchase flow runs against a local fake App Store: no $99 membership, no App Store
/// Connect record, no bank details, no real money. Shipping for real needs all of those.
@MainActor
final class PaymentService: ObservableObject {

    /// The business model. Change the offer here and in `ParasiteID.storekit`, nowhere else.
    static let bundles: [CreditBundle] = [
        CreditBundle(productID: "com.parasiteid.credits3", credits: 3),
        CreditBundle(productID: "com.parasiteid.credits10", credits: 10),
        CreditBundle(productID: "com.parasiteid.credits25", credits: 25),
    ]

    static func creditAmount(forProductID id: String) -> Int? {
        bundles.first { $0.productID == id }?.credits
    }

    /// Loaded products, smallest bundle first.
    @Published private(set) var products: [Product] = []
    @Published private(set) var state: State = .idle

    enum State: Equatable {
        case idle
        case loading
        /// The product ID being bought, so only that row shows a spinner.
        case purchasing(String)
        /// Credits were added. Carries how many, for the confirmation message.
        case purchased(Int)
        case failed(String)
    }

    private let credits: CreditStore
    private var updatesTask: Task<Void, Never>?
    private static let log = Logger(subsystem: "ParasiteID", category: "payment")

    init(credits: CreditStore) {
        self.credits = credits
        // Transactions can arrive outside a purchase call: interrupted purchases, Ask to Buy
        // approvals, or ones left unfinished by a crash. This also delivers unfinished
        // transactions at launch.
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                await self?.handle(update)
            }
        }
    }

    deinit { updatesTask?.cancel() }

    /// Clears the "N scans added" confirmation so it doesn't linger into the next visit.
    /// Errors are left alone: they still describe something the user may need to act on.
    func clearConfirmation() {
        if case .purchased = state { state = .idle }
    }

    // MARK: - Loading

    func loadProducts() async {
        credits.refresh()
        await creditUnfinishedTransactions()

        guard products.isEmpty else { return }
        state = .loading
        do {
            let ids = Set(Self.bundles.map(\.productID))
            let loaded = try await Product.products(for: ids)
            guard !loaded.isEmpty else {
                // Almost always configuration: no .storekit file in the scheme, or product IDs
                // that do not match App Store Connect.
                Self.log.error("no products returned")
                state = .failed("Scans aren't available right now.")
                return
            }
            products = loaded.sorted {
                (Self.creditAmount(forProductID: $0.id) ?? 0) < (Self.creditAmount(forProductID: $1.id) ?? 0)
            }
            state = .idle
        } catch {
            Self.log.error("product load failed: \(String(describing: error), privacy: .public)")
            state = .failed("Couldn't reach the App Store. Check your connection.")
        }
    }

    // MARK: - Buying

    func purchase(_ product: Product) async {
        state = .purchasing(product.id)
        do {
            switch try await product.purchase() {
            case .success(let verification):
                await handle(verification)
            case .userCancelled:
                state = .idle
            case .pending:
                // Ask to Buy or a payment needing approval. The updates listener credits it
                // when it completes.
                state = .failed("That purchase needs approval first. Your scans will be added "
                                + "automatically once it goes through.")
            @unknown default:
                state = .idle
            }
        } catch {
            Self.log.error("purchase failed: \(String(describing: error), privacy: .public)")
            state = .failed("The purchase didn't go through. You haven't been charged.")
        }
    }

    // MARK: - Crediting

    /// Credits anything StoreKit still holds as unfinished. Safe to call repeatedly: a
    /// transaction already credited is recognised and just finished.
    func creditUnfinishedTransactions() async {
        for await verification in Transaction.unfinished {
            await handle(verification)
        }
    }

    /// Verifies a transaction, credits it, and only then finishes it.
    private func handle(_ verification: VerificationResult<Transaction>) async {
        guard case .verified(let transaction) = verification else {
            Self.log.error("unverified transaction rejected")
            state = .failed("That purchase couldn't be verified.")
            return
        }

        guard let amount = Self.creditAmount(forProductID: transaction.productID) else {
            await transaction.finish()
            return
        }

        // A refunded purchase is not credited.
        guard transaction.revocationDate == nil else {
            await transaction.finish()
            return
        }

        switch credits.grant(amount, transactionID: String(transaction.id)) {
        case .granted:
            await transaction.finish()
            state = .purchased(amount)
        case .duplicate:
            await transaction.finish()
            if case .purchasing = state { state = .idle }
        case .notSaved:
            // NOT finished, on purpose. The purchase stays with StoreKit and is credited the
            // next time the app launches or the store sheet opens.
            Self.log.error("credits could not be saved; leaving transaction unfinished")
            state = .failed("Your purchase went through, but we couldn't save the scans to "
                            + "this phone just yet. Reopen the app and they'll be added. "
                            + "You won't be charged again.")
        }
    }
}
