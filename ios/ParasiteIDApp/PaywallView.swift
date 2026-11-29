import StoreKit
import SwiftUI

/// Buy-credits sheet. Shown when the user taps "Get scans", or when they try to scan at zero.
struct PaywallView: View {
    @ObservedObject var payments: PaymentService
    @ObservedObject var credits: CreditStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                Image(systemName: "ticket")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text("\(PaymentService.creditsPerPurchase) scans")
                        .font(.largeTitle.bold())
                    Text("You have \(credits.balance) left.")
                        .foregroundStyle(.secondary)
                }

                // The offline promise is the point of credits, so it is stated on the screen
                // where the user decides to pay.
                VStack(alignment: .leading, spacing: 10) {
                    bullet("wifi.slash", "Scans work offline. Buy once, then use them with no "
                           + "signal — the model runs on your phone.")
                    bullet("lock", "Photos never leave your device.")
                    bullet("iphone", "Credits stay on this iPhone and don't expire.")
                }
                .padding(.horizontal, 8)

                Spacer()

                if case .purchased(let n) = payments.state {
                    Label("\(n) scans added", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.headline)
                }

                // The credits are usable this session but will not survive a relaunch.
                // Saying nothing would mean the user pays and quietly loses them.
                if credits.persistenceFailed {
                    Text("These scans couldn't be saved to this device, so they may not be "
                         + "here next time you open the app. Please contact support.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }

                if case .failed(let message) = payments.state {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button {
                    Task { await payments.purchase() }
                } label: {
                    Group {
                        if payments.state == .purchasing {
                            ProgressView()
                        } else if let price = payments.displayPrice {
                            Text("Buy for \(price)")
                        } else {
                            Text("Loading…")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .disabled(payments.product == nil || payments.state == .purchasing)

                Text("One-time purchase. Not a subscription.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .navigationTitle("Get scans")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task { await payments.loadProduct() }
            .onChange(of: payments.state) { _, state in
                // Close shortly after a successful purchase so the user lands back on the
                // scan screen with their new balance already showing.
                if case .purchased = state {
                    Task {
                        try? await Task.sleep(for: .milliseconds(900))
                        dismiss()
                    }
                }
            }
        }
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 24)
                .foregroundStyle(.teal)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#Preview {
    let credits = CreditStore(service: "preview.credits")
    return PaywallView(payments: PaymentService(credits: credits), credits: credits)
}
