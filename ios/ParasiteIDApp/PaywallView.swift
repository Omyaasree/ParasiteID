import StoreKit
import SwiftUI

/// Buy-scans sheet. Shown from the toolbar badge, from "Get scans", or when a scan is
/// attempted at zero.
///
/// Layout, top to bottom: how many scans you have (the thing the user came to check), what a
/// scan costs, the bundles (each showing what you'd have afterwards), then the promises.
struct PaywallView: View {
    @ObservedObject var payments: PaymentService
    @ObservedObject var credits: CreditStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    balanceCard
                    statusMessages
                    bundleSection
                    promises
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Get scans")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task {
                payments.clearConfirmation()
                await payments.loadProducts()
            }
            .onChange(of: payments.state) { _, state in
                // Close shortly after a successful purchase so the user lands back on the scan
                // screen with the new balance already showing, then clear the confirmation so
                // it is not still there the next time the sheet opens.
                if case .purchased = state {
                    Task {
                        try? await Task.sleep(for: .milliseconds(1500))
                        dismiss()
                        payments.clearConfirmation()
                    }
                }
            }
        }
    }

    // MARK: - Balance

    /// The balance is the biggest thing on the sheet, and its colour says whether the user is
    /// fine, low, or out.
    private var balanceCard: some View {
        let balance = credits.balance
        let tint: Color = balance == 0 ? .orange : (balance == 1 ? .yellow : .teal)

        return VStack(spacing: 6) {
            Text("YOUR SCANS")
                .font(.caption.weight(.semibold))
                .tracking(1.2)
                .foregroundStyle(.secondary)

            Text("\(balance)")
                .font(.system(size: 72, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .animation(.snappy, value: balance)

            Text(balance == 0 ? "You're out of scans" : (balance == 1 ? "scan left" : "scans left"))
                .font(.headline)

            Text("Each scan uses 1. A photo that fails to scan is free.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .background(RoundedRectangle(cornerRadius: 20).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(tint.opacity(0.35), lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("You have \(CreditStore.scansLabel(balance)) left. Each scan uses one.")
    }

    // MARK: - Messages

    @ViewBuilder
    private var statusMessages: some View {
        if case .purchased(let n) = payments.state {
            Label("\(CreditStore.scansLabel(n)) added", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.green)
                .frame(maxWidth: .infinity)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.12)))
                .transition(.scale.combined(with: .opacity))
        }

        if credits.persistenceFailed {
            note("Your balance couldn't be saved to this device, so it may not be here next "
                 + "time you open the app.", color: .orange)
        }

        if case .failed(let message) = payments.state {
            note(message, color: .red)
        }
    }

    private func note(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(color)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(color.opacity(0.10)))
    }

    // MARK: - Bundles

    @ViewBuilder
    private var bundleSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add more scans")
                .font(.headline)

            if payments.products.isEmpty {
                if payments.state == .loading {
                    ProgressView("Loading…").frame(maxWidth: .infinity)
                } else {
                    Button("Try again") { Task { await payments.loadProducts() } }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                }
            } else {
                let best = bestValueID
                ForEach(payments.products, id: \.id) { product in
                    bundleCard(product, isBest: product.id == best)
                }
            }
        }
    }

    private var isPurchasing: Bool {
        if case .purchasing = payments.state { return true }
        return false
    }

    /// The bundle with the lowest price per scan.
    private var bestValueID: String? {
        guard payments.products.count > 1 else { return nil }
        return payments.products.min { perScanPrice($0) < perScanPrice($1) }?.id
    }

    private func perScanPrice(_ product: Product) -> Decimal {
        let count = PaymentService.creditAmount(forProductID: product.id) ?? 1
        return product.price / Decimal(max(count, 1))
    }

    /// Percentage saved per scan compared with the smallest bundle, or nil if it isn't cheaper.
    private func savingsPercent(_ product: Product) -> Int? {
        guard let first = payments.products.first, first.id != product.id else { return nil }
        let base = NSDecimalNumber(decimal: perScanPrice(first)).doubleValue
        let this = NSDecimalNumber(decimal: perScanPrice(product)).doubleValue
        guard base > 0, this < base else { return nil }
        let percent = Int(((1 - this / base) * 100).rounded())
        return percent >= 1 ? percent : nil
    }

    private func bundleCard(_ product: Product, isBest: Bool) -> some View {
        let count = PaymentService.creditAmount(forProductID: product.id) ?? 0
        let buying = payments.state == .purchasing(product.id)
        let after = credits.balance + count
        let each = perScanPrice(product).formatted(product.priceFormatStyle)

        return Button {
            Task { await payments.purchase(product) }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("+\(count) scans")
                        .font(.title3.weight(.bold))
                    Spacer()
                    if buying {
                        ProgressView()
                    } else {
                        Text(product.displayPrice)
                            .font(.title3.weight(.semibold))
                    }
                }

                HStack(spacing: 8) {
                    Text("\(each) each")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let percent = savingsPercent(product) {
                        Text("Save \(percent)%")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                            .foregroundStyle(.green)
                    }
                    Spacer()
                }

                Divider()

                // What the user will actually have, so nobody has to do the sum.
                Label("You'll have \(CreditStore.scansLabel(after))", systemImage: "arrow.right.circle")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.teal)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground)))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(isBest ? Color.teal : Color.clear, lineWidth: 2)
            )
            .overlay(alignment: .topTrailing) {
                if isBest {
                    Text("BEST VALUE")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.teal))
                        .offset(x: -14, y: -10)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressableCardStyle())
        .disabled(isPurchasing)
        .opacity(isPurchasing && !buying ? 0.5 : 1)
        .accessibilityLabel("\(count) scans for \(product.displayPrice). You'll have \(CreditStore.scansLabel(after)).")
    }

    // MARK: - Promises

    private var promises: some View {
        VStack(alignment: .leading, spacing: 12) {
            promise("person.crop.circle.badge.xmark", "No account or sign-up needed.")
            promise("wifi.slash", "Scanning works offline. Only buying needs a connection.")
            promise("lock", "Your photos never leave your phone.")
            promise("iphone", "Scans are saved on this iPhone and don't expire. They don't "
                    + "move to a new phone.")
            promise("creditcard", "One-time purchases. Not a subscription.")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground)))
    }

    private func promise(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 24)
                .foregroundStyle(.teal)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Dims and shrinks slightly while pressed, so a card feels tappable.
private struct PressableCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

#Preview {
    let credits = CreditStore(storage: InMemoryLedgerStorage())
    return PaywallView(payments: PaymentService(credits: credits), credits: credits)
}
