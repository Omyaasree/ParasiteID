import PhotosUI
import SwiftUI
import UIKit

struct ContentView: View {
    // One `CreditStore`, shared by the view model (spends credits) and the payment service
    // (adds them). Two instances would mean two balances.
    @StateObject private var credits: CreditStore
    @StateObject private var payments: PaymentService
    @StateObject private var viewModel: ScanViewModel

    @State private var selectedPhoto: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var showingPaywall = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let store = CreditStore()
        _credits = StateObject(wrappedValue: store)
        _payments = StateObject(wrappedValue: PaymentService(credits: store))
        _viewModel = StateObject(wrappedValue: ScanViewModel(credits: store))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                if let data = viewModel.previewImageData,
                   let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("Selected scalp photo")
                } else {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 64, weight: .light))
                        .foregroundStyle(.teal)
                        .accessibilityHidden(true)
                }

                VStack(spacing: 8) {
                    Text("Check for nits")
                        .font(.largeTitle.bold())
                    Text(viewModel.message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button {
                    showingCamera = true
                } label: {
                    Label("Take a photo", systemImage: "camera")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .disabled(viewModel.isScanning || !credits.canScan)

                PhotosPicker(selection: $selectedPhoto, matching: .images) {
                    Label("Choose a close-up photo", systemImage: "photo")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.teal)
                .disabled(viewModel.isScanning || !credits.canScan)

                if !credits.canScan {
                    Button {
                        showingPaywall = true
                    } label: {
                        Label("Get scans", systemImage: "ticket")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                }

                if viewModel.isScanning {
                    ProgressView("Preparing photo…")
                }

                Spacer()
                Text("This tool is a screening aid, not a medical diagnosis.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .navigationTitle("ParasiteID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingPaywall = true
                    } label: {
                        Label(CreditStore.scansLabel(credits.balance), systemImage: "ticket")
                            .labelStyle(.titleAndIcon)
                            .font(.callout.weight(.semibold))
                            .contentTransition(.numericText())
                            .animation(.snappy, value: credits.balance)
                    }
                    // Orange at zero so "you're out" is visible before a scan is attempted.
                    .tint(credits.balance == 0 ? .orange : .teal)
                    .accessibilityLabel("\(CreditStore.scansLabel(credits.balance)) remaining. Tap to buy more.")
                }
            }
            .sheet(isPresented: $showingPaywall) {
                PaywallView(payments: payments, credits: credits)
            }
            .onChange(of: viewModel.needsCredits) { _, needed in
                if needed {
                    showingPaywall = true
                    viewModel.needsCredits = false
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Retry a Keychain that was locked at launch, and credit any purchase that was
                // left unfinished.
                if phase == .active {
                    credits.refresh()
                    Task { await payments.creditUnfinishedTransactions() }
                }
            }
            .fullScreenCover(isPresented: $showingCamera) {
                CameraView { data in
                    viewModel.scan(imageData: data)
                }
            }
            // Driven by the result itself rather than a parallel Bool, so the screen cannot be
            // pushed with nothing to show. Dismissing it writes nil back and returns here.
            .navigationDestination(item: $viewModel.result) { result in
                ResultView(result: result)
            }
            .onChange(of: selectedPhoto) { _, photo in
                guard let photo else { return }
                viewModel.scan(photo: photo)
                // Clear the selection so picking the same photo again - to retry after an
                // error - still fires this handler.
                selectedPhoto = nil
            }
        }
    }
}

#Preview {
    ContentView()
}
