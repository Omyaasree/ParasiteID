import Foundation
import Combine
import PhotosUI
import SwiftUI

protocol ImageDetector {
    func detect(imageData: Data) async throws -> DetectionResult
}

/// Keeps the photo selection flow usable until the Core ML model is integrated.
struct MockImageDetector: ImageDetector {
    func detect(imageData: Data) async throws -> DetectionResult {
        DetectionResult(
            label: "Demo only",
            confidence: 0.87,
            summary: "Demo result with a placeholder score. Model inference is not connected yet."
        )
    }
}

@MainActor
final class ScanViewModel: ObservableObject {
    @Published private(set) var result: DetectionResult?
    @Published private(set) var selectedImageData: Data?
    @Published private(set) var isScanning = false
    @Published var message = "Take or choose a close-up photo to begin."

    static let outOfCreditsMessage = "You're out of scans. Get more to keep going."

    /// Raised when a scan was refused for want of credits. `ContentView` shows the paywall and
    /// clears it.
    @Published var needsCredits = false

    private let detector: any ImageDetector
    /// Nil in previews and tests that are not about billing. Then scanning is never gated.
    private let credits: CreditStore?

    init(detector: (any ImageDetector)? = nil, credits: CreditStore? = nil) {
        self.detector = detector ?? MockImageDetector()
        self.credits = credits
    }

    /// Refuses the scan when there are no credits. Checked before any work starts, so an
    /// out-of-credits tap costs nothing. The UI disables the buttons too; this is the backstop.
    private func outOfCredits() -> Bool {
        credits?.refresh()
        guard let credits, !credits.canScan else { return false }
        needsCredits = true
        message = Self.outOfCreditsMessage
        return true
    }

    func scan(photo: PhotosPickerItem) async {
        guard !outOfCredits() else { return }
        isScanning = true
        result = nil
        selectedImageData = nil

        do {
            guard let imageData = try await photo.loadTransferable(type: Data.self) else {
                message = "That photo could not be loaded. Please choose another one."
                isScanning = false
                return
            }
            await process(imageData: imageData)
        } catch {
            message = "We couldn't process that photo. Please try another one."
            isScanning = false
        }
    }

    /// Entry point for photos taken with the in-app camera.
    func scan(imageData: Data) async {
        guard !outOfCredits() else { return }
        isScanning = true
        result = nil
        selectedImageData = nil
        await process(imageData: imageData)
    }

    private func process(imageData: Data) async {
        selectedImageData = imageData
        do {
            let detection = try await detector.detect(imageData: imageData)
            // A credit is spent only once a result exists. A photo that failed to load or
            // decode never reaches this line, so it costs nothing.
            credits?.consume()
            result = detection
            message = detection.summary
        } catch {
            selectedImageData = nil
            message = "We couldn't process that photo. Please try another one."
        }
        isScanning = false
    }
}
