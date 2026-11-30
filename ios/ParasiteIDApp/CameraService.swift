@preconcurrency import AVFoundation
import Combine
import QuartzCore

/// Owns the AVCaptureSession and exposes camera state to SwiftUI.
/// All session work happens on `sessionQueue`; published state is updated on the main actor.
@MainActor
final class CameraService: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case running
        case denied
        case unavailable   // e.g. iOS Simulator, or no camera hardware
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var isCapturing = false
    /// Which camera is live. The preview mirrors itself for `.front`, like the system Camera.
    @Published private(set) var position: AVCaptureDevice.Position = .back
    /// False on a device with only one camera, so the flip button can hide.
    @Published private(set) var canFlip = false
    /// True while the input is being swapped, so the UI can blur the preview and ignore taps.
    @Published private(set) var isSwitching = false
    /// Current zoom, 1 = no zoom.
    @Published private(set) var zoomFactor: CGFloat = 1
    /// Highest zoom the live camera allows (capped at `zoomCeiling`). 1 means zoom is unavailable.
    @Published private(set) var maxZoom: CGFloat = 1
    /// A live "too dark / too bright / blurry" warning, or nil when the frame looks fine.
    @Published private(set) var hint: CaptureHint?

    /// The wide camera has no optical zoom, so every step is a digital crop, and the classifier
    /// has never been evaluated on digitally zoomed photos. Capped low on purpose. Raise it
    /// only after measuring what the model does on zoomed input.
    static let zoomCeiling: CGFloat = 2

    /// Used by the preview layer. Safe to share; configured only on `sessionQueue`.
    nonisolated let session = AVCaptureSession()

    private nonisolated let photoOutput = AVCapturePhotoOutput()
    private nonisolated let videoOutput = AVCaptureVideoDataOutput()
    private nonisolated let analysisQueue = DispatchQueue(label: "ParasiteID.camera.analysis")
    /// The camera currently feeding the session. Written only on `sessionQueue`.
    private nonisolated(unsafe) var activeDevice: AVCaptureDevice?
    /// Last time a frame was measured. Touched only on `analysisQueue`.
    private nonisolated(unsafe) var lastAnalysis: CFTimeInterval = 0
    private var pendingHint: CaptureHint?
    private var pendingHintCount = 0
    private nonisolated let sessionQueue = DispatchQueue(label: "ParasiteID.camera.session")
    private nonisolated(unsafe) var isConfigured = false
    private var captureContinuation: CheckedContinuation<Data, Error>?

    // MARK: - Lifecycle

    func start() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                state = .denied
                return
            }
        default:
            state = .denied
            return
        }

        let result = await configureAndRun()
        state = result
        refreshZoomRange()
        canFlip = Self.device(for: .back) != nil && Self.device(for: .front) != nil
    }

    func stop() {
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        if state == .running { state = .idle }
        clearHint()
    }

    /// Stops the camera while the review screen is up, without leaving the `.running` state, so
    /// the screen behind it stays put. Saves battery and stops the frame analysis. Pair with
    /// `resumeSession()`.
    func pauseSession() {
        clearHint()
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func resumeSession() {
        sessionQueue.async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    private func configureAndRun() async -> State {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                if !isConfigured {
                    if let failure = configureSession() {
                        continuation.resume(returning: failure)
                        return
                    }
                    isConfigured = true
                }
                if !session.isRunning { session.startRunning() }
                continuation.resume(returning: .running)
            }
        }
    }

    /// `AVCaptureDevice.default` returns a shared instance, so zoom set earlier on this camera
    /// survives a flip away and back. Reset it on the device itself, not just in the UI.
    private nonisolated static func resetZoom(on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.cancelVideoZoomRamp()
        device.videoZoomFactor = 1
        device.unlockForConfiguration()
    }

    private nonisolated static func device(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    /// Close-ups of hair/scalp: let the camera refocus continuously on nearby subjects.
    private nonisolated static func applyFocus(to device: AVCaptureDevice) {
        if (try? device.lockForConfiguration()) != nil {
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            device.unlockForConfiguration()
        }
    }

    /// Runs on `sessionQueue`. Returns a failure state, or nil on success.
    private nonisolated func configureSession() -> State? {
        guard let device = Self.device(for: .back) else {
            return .unavailable
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { return .failed("Couldn't use the camera input.") }
            session.addInput(input)
        } catch {
            return .failed("Couldn't open the camera: \(error.localizedDescription)")
        }

        activeDevice = device
        Self.resetZoom(on: device)

        guard session.canAddOutput(photoOutput) else { return .failed("Couldn't set up photo capture.") }
        session.addOutput(photoOutput)
        // Deliberately `.quality`. On recent iPhones it enables the pipeline that preserves fine
        // texture, and fine texture (eggs on hair shafts) is what the model reads. Do not
        // lower this for speed unless the comb holdout has been run through both settings and
        // the verdicts shown not to move: the model was validated on the dataset, not on
        // `.balanced` captures.
        photoOutput.maxPhotoQualityPrioritization = .quality

        // Live frames for the blur/brightness hints. Optional: if it can't be added the camera
        // still works, there are just no hints.
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        videoOutput.setSampleBufferDelegate(self, queue: analysisQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        Self.applyFocus(to: device)
        return nil
    }

    // MARK: - Zoom

    /// Sets the zoom. Clamped to 1...`maxZoom`. Pass `animated` for a smooth ramp (button taps);
    /// leave it off while a pinch is driving the value.
    func setZoom(_ factor: CGFloat, animated: Bool = false) {
        guard state == .running, !isSwitching else { return }
        let clamped = min(max(factor, 1), maxZoom)
        zoomFactor = clamped
        sessionQueue.async { [self] in applyZoom(clamped, animated: animated) }
    }

    private nonisolated func applyZoom(_ factor: CGFloat, animated: Bool) {
        guard let device = activeDevice, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let target = min(factor, device.maxAvailableVideoZoomFactor)
        if animated {
            device.ramp(toVideoZoomFactor: target, withRate: 6)
        } else {
            device.cancelVideoZoomRamp()
            device.videoZoomFactor = target
        }
    }

    /// A new camera starts unzoomed, with its own limit.
    private func refreshZoomRange() {
        let limit = activeDevice?.maxAvailableVideoZoomFactor ?? 1
        maxZoom = min(limit, Self.zoomCeiling)
        zoomFactor = 1
    }

    // MARK: - Live hints

    /// Takes a measurement from the analysis queue. A hint only appears after three readings
    /// in a row (about a second) and only clears the same way, so it doesn't flicker.
    fileprivate func receive(_ quality: FrameQuality) {
        guard state == .running, !isSwitching, !isCapturing else { return }
        let reading = FrameAnalyzer.hint(for: quality)
        if reading == pendingHint {
            pendingHintCount += 1
        } else {
            pendingHint = reading
            pendingHintCount = 1
        }
        if pendingHintCount >= 3, hint != reading { hint = reading }
    }

    private func clearHint() {
        hint = nil
        pendingHint = nil
        pendingHintCount = 0
    }

    // MARK: - Flipping

    /// Swaps between the front and back cameras. If the swap fails the current camera stays
    /// live, so a failed flip never leaves a black preview.
    func flipCamera() async {
        guard state == .running, canFlip, !isSwitching, !isCapturing else { return }
        isSwitching = true
        defer { isSwitching = false }

        let target: AVCaptureDevice.Position = position == .back ? .front : .back
        let switched = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            sessionQueue.async { [self] in
                continuation.resume(returning: switchInput(to: target))
            }
        }
        if switched {
            position = target
            refreshZoomRange()
            clearHint()
        }
    }

    /// Runs on `sessionQueue`.
    private nonisolated func switchInput(to position: AVCaptureDevice.Position) -> Bool {
        guard let device = Self.device(for: position),
              let newInput = try? AVCaptureDeviceInput(device: device) else { return false }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let oldInputs = session.inputs
        oldInputs.forEach { session.removeInput($0) }

        guard session.canAddInput(newInput) else {
            // Put the old camera back rather than leave the session with no input.
            oldInputs.forEach { if session.canAddInput($0) { session.addInput($0) } }
            return false
        }
        session.addInput(newInput)
        activeDevice = device
        Self.resetZoom(on: device)
        Self.applyFocus(to: device)
        return true
    }

    // MARK: - Capture

    /// Captures a still photo and returns JPEG/HEIC data.
    func capturePhoto() async throws -> Data {
        guard state == .running, !isSwitching, captureContinuation == nil else {
            throw CameraError.notReady
        }
        isCapturing = true
        defer { isCapturing = false }

        return try await withCheckedThrowingContinuation { continuation in
            captureContinuation = continuation
            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .quality
            sessionQueue.async { [photoOutput] in
                photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    fileprivate func finishCapture(_ result: Result<Data, Error>) {
        captureContinuation?.resume(with: result)
        captureContinuation = nil
    }
}

enum CameraError: LocalizedError {
    case notReady
    case noImageData

    var errorDescription: String? {
        switch self {
        case .notReady: "The camera isn't ready yet."
        case .noImageData: "The photo couldn't be captured. Please try again."
        }
    }
}

extension CameraService: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
                                 didFinishProcessingPhoto photo: AVCapturePhoto,
                                 error: Error?) {
        let result: Result<Data, Error>
        if let error {
            result = .failure(error)
        } else if let data = photo.fileDataRepresentation() {
            result = .success(data)
        } else {
            result = .failure(CameraError.noImageData)
        }
        Task { @MainActor in self.finishCapture(result) }
    }
}

extension CameraService: AVCaptureVideoDataOutputSampleBufferDelegate {
    /// Measures about three frames a second. Runs on `analysisQueue`.
    nonisolated func captureOutput(_ output: AVCaptureOutput,
                                   didOutput sampleBuffer: CMSampleBuffer,
                                   from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastAnalysis >= 0.33 else { return }
        lastAnalysis = now

        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let quality = FrameAnalyzer.analyze(buffer) else { return }
        Task { @MainActor in self.receive(quality) }
    }
}
