// xcode: set sdk=iOS

import SwiftUI
import AVFoundation

/// Hosts an AVCaptureVideoPreviewLayer.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// Full-screen camera with a shutter button. Calls `onCapture` with the photo data.
struct CameraView: View {
    let onCapture: (Data) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraService()
    @State private var errorMessage: String?
    @State private var flipTurns = 0
    /// Zoom at the moment a pinch began, so the pinch scales from there.
    @State private var pinchStartZoom: CGFloat?
    /// The photo just taken, waiting for the user to keep or retake it. Nothing is handed to the
    /// scanner until they confirm, so a bad shot never costs a scan.
    @State private var capturedData: Data?
    /// Decoded once when the photo is taken. Building a `UIImage` from the full-resolution data
    /// inside the view body re-decoded it on every re-render.
    @State private var capturedImage: UIImage?
    /// Identifies the photo under review, so a slow quality check for a photo that has since been
    /// retaken can't overwrite the new one.
    @State private var captureID: UUID?
    /// The live warning (blurry, dark...) that was showing when the shutter was pressed.
    @State private var capturedHint: CaptureHint?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch camera.state {
            case .running:
                CameraPreview(session: camera.session)
                    .ignoresSafeArea()
                    // Blur while the camera swaps, like the system Camera, so the brief
                    // black frame isn't visible.
                    .blur(radius: camera.isSwitching ? 24 : 0)
                    .animation(.easeInOut(duration: 0.2), value: camera.isSwitching)
                    .gesture(pinchToZoom)
                shutterOverlay
                    // The review screen is a sibling in this stack, so it hides the shutter
                    // visually but not from VoiceOver. Take it out of the accessibility tree.
                    .accessibilityHidden(capturedData != nil)
            case .idle:
                ProgressView().tint(.white)
            case .denied:
                messageView(
                    title: "Camera access is off",
                    detail: "Enable camera access in Settings to take a photo, or choose one from your library.",
                    showSettings: true
                )
            case .unavailable:
                messageView(
                    title: "No camera available",
                    detail: "This device has no camera (the Simulator doesn't either). Choose a photo from your library instead.",
                    showSettings: false
                )
            case .failed(let reason):
                messageView(title: "Camera error", detail: reason, showSettings: false)
            }

            if let data = capturedData {
                reviewScreen(data)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: capturedData != nil)
        .overlay(alignment: .topTrailing) {
            // Hidden during review: Retake and Use photo are the only choices there.
            if capturedData == nil {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.5))
                }
                .padding()
                .accessibilityLabel("Close camera")
            }
        }
        .task { await camera.start() }
        .onDisappear { camera.stop() }
        .alert("Couldn't take photo", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var shutterOverlay: some View {
        VStack {
            Spacer()
            hintBanner
                .animation(.easeInOut(duration: 0.25), value: camera.hint)
            if camera.maxZoom >= 2 { zoomBar.padding(.bottom, 16) }
            HStack {
                // Same-size placeholder on the left keeps the shutter centred.
                Color.clear.frame(width: 56, height: 56)
                Spacer()
                shutterButton
                Spacer()
                flipButton
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Review

    /// Shows the photo that was just taken. The photo is not scanned until "Use photo".
    private func reviewScreen(_ data: Data) -> some View {
        VStack(spacing: 16) {
            Text("Check your photo")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.top, 16)

            if let image = capturedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 16)
                    .accessibilityLabel("The photo you just took")
            } else {
                Spacer()
            }

            if let hint = capturedHint {
                Label(hint.message, systemImage: hint.symbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.yellow)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            } else {
                Text("Is the area sharp, close up and well lit?")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.75))
            }

            HStack(spacing: 12) {
                Button {
                    retake()
                } label: {
                    Text("Retake").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .accessibilityHint("Goes back to the camera")

                Button {
                    onCapture(data)
                    dismiss()
                } label: {
                    Text("Use photo").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
            }
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        // Keeps VoiceOver on this screen: "Take photo" and the flip button are not reachable.
        .accessibilityAddTraits(.isModal)
    }

    /// Opens the review screen for a fresh photo and pauses the camera behind it.
    private func showReview(for data: Data) {
        let id = UUID()
        captureID = id
        capturedImage = UIImage(data: data)
        capturedData = data
        capturedHint = nil
        camera.pauseSession()

        // Measure the photo itself, off the main thread. Until it finishes the screen shows
        // the neutral prompt rather than a stale reading from the preview.
        Task {
            let hint = await Task.detached(priority: .userInitiated) {
                FrameAnalyzer.analyze(imageData: data).flatMap { FrameAnalyzer.hint(for: $0) }
            }.value
            if captureID == id { capturedHint = hint }
        }
    }

    private func retake() {
        captureID = nil
        capturedData = nil
        capturedImage = nil
        capturedHint = nil
        camera.resumeSession()
    }

    // MARK: - Zoom

    private var pinchToZoom: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStartZoom ?? camera.zoomFactor
                pinchStartZoom = start
                camera.setZoom(start * value.magnification)
            }
            .onEnded { _ in pinchStartZoom = nil }
    }

    private var zoomBar: some View {
        let nearOne = abs(camera.zoomFactor - 1) < 0.15
        let nearTwo = abs(camera.zoomFactor - 2) < 0.15

        return HStack(spacing: 4) {
            zoomButton("1×", selected: nearOne) { camera.setZoom(1, animated: true) }
            // In-between zoom (mid-pinch): show the live value so it isn't a mystery.
            if !nearOne && !nearTwo {
                Text(String(format: "%.1f×", camera.zoomFactor))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.yellow)
                    .frame(minWidth: 40)
            }
            zoomButton("2×", selected: nearTwo) { camera.setZoom(2, animated: true) }
        }
        .padding(4)
        .background(Capsule().fill(.black.opacity(0.45)))
        .opacity(camera.isSwitching ? 0.4 : 1)
        .accessibilityElement(children: .contain)
    }

    private func zoomButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.white)
                .frame(width: 40, height: 32)
                .background(Circle().fill(selected ? Color.yellow : Color.clear))
        }
        .accessibilityLabel("\(title) zoom")
    }

    // MARK: - Live hint

    @ViewBuilder
    private var hintBanner: some View {
        if let hint = camera.hint {
            Label(hint.message, systemImage: hint.symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(.black.opacity(0.6)))
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .accessibilityLabel(hint.message)
        }
    }

    private var shutterButton: some View {
        Button {
            Task {
                do {
                    let data = try await camera.capturePhoto()
                    showReview(for: data)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                Circle().fill(.white).frame(width: 64, height: 64)
            }
        }
        .disabled(camera.isCapturing || camera.isSwitching)
        .opacity(camera.isCapturing ? 0.5 : 1)
        .accessibilityLabel("Take photo")
    }

    @ViewBuilder
    private var flipButton: some View {
        if camera.canFlip {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeInOut(duration: 0.35)) { flipTurns += 1 }
                Task { await camera.flipCamera() }
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(.black.opacity(0.45)))
                    .rotationEffect(.degrees(Double(flipTurns) * 180))
            }
            .disabled(camera.isCapturing || camera.isSwitching)
            .accessibilityLabel(camera.position == .back ? "Switch to front camera"
                                                          : "Switch to back camera")
        } else {
            Color.clear.frame(width: 56, height: 56)
        }
    }

    private func messageView(title: String, detail: String, showSettings: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.fill")
                .font(.system(size: 40))
                .foregroundStyle(.white.opacity(0.7))
            Text(title).font(.headline).foregroundStyle(.white)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            if showSettings {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
            }
        }
        .padding(32)
    }
}
