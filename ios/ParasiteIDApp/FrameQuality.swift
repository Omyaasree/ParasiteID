import CoreVideo
import Foundation

/// A live-preview warning shown before the shutter. Advice only: it never blocks a capture.
nonisolated enum CaptureHint: Equatable {
    case tooDark
    case tooBright
    case blurry

    var message: String {
        switch self {
        case .tooDark:   "Too dark. Move to better light."
        case .tooBright: "Too bright. Move out of direct glare."
        case .blurry:    "Looks blurry. Hold steady and move a little closer."
        }
    }

    var symbol: String {
        switch self {
        case .tooDark:   "moon.fill"
        case .tooBright: "sun.max.fill"
        case .blurry:    "scope"
        }
    }
}

/// How bright and how sharp the centre of a frame is.
nonisolated struct FrameQuality: Equatable, Sendable {
    /// Mean luma of the centre region, 0 (black) to 255 (white).
    let brightness: Double
    /// Variance of the Laplacian over the centre region. Higher is sharper. Only meaningful
    /// relative to `FrameAnalyzer.blurThreshold`.
    let sharpness: Double
}

/// Measures a preview frame. Runs on the camera's analysis queue, never on the main actor.
nonisolated enum FrameAnalyzer {

    // MARK: Thresholds
    //
    // UNTUNED. These are reasoned starting points, not measured on real close-up hair photos.
    // Brightness is on a 0-255 luma scale and is robust. The blur threshold depends on the
    // lens, the resolution and the scene, so expect to adjust it after trying the camera on a
    // real iPhone. Everything that uses them is advice only, so a wrong value is annoying, not
    // harmful.

    static let tooDarkBelow = 45.0
    static let tooBrightAbove = 225.0
    static let blurThreshold = 40.0

    /// Side of the centre square that is measured. Small on purpose: this runs a few times a
    /// second and the subject of a close-up is in the middle.
    static let regionSide = 256

    /// Reads the Y (luma) plane of a bi-planar YUV frame. Returns nil for any other format.
    static func analyze(_ pixelBuffer: CVPixelBuffer) -> FrameQuality? {
        guard CVPixelBufferIsPlanar(pixelBuffer) else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)

        return analyze(luma: base.assumingMemoryBound(to: UInt8.self),
                       width: width, height: height, stride: stride)
    }

    /// The pixel maths, separated from CoreVideo so it can be tested on plain arrays.
    static func analyze(luma: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> FrameQuality? {
        let side = min(regionSide, width, height)
        guard side >= 3 else { return nil }

        let x0 = (width - side) / 2
        let y0 = (height - side) / 2

        @inline(__always) func pixel(_ x: Int, _ y: Int) -> Double {
            Double(luma[(y0 + y) * stride + (x0 + x)])
        }

        var sum = 0.0
        for y in 0..<side {
            for x in 0..<side { sum += pixel(x, y) }
        }
        let brightness = sum / Double(side * side)

        // 4-neighbour Laplacian over the interior; its variance rises with fine detail.
        var lapSum = 0.0
        var lapSumSquares = 0.0
        var count = 0.0
        for y in 1..<(side - 1) {
            for x in 1..<(side - 1) {
                let lap = 4 * pixel(x, y)
                    - pixel(x - 1, y) - pixel(x + 1, y)
                    - pixel(x, y - 1) - pixel(x, y + 1)
                lapSum += lap
                lapSumSquares += lap * lap
                count += 1
            }
        }
        let mean = lapSum / count
        let variance = lapSumSquares / count - mean * mean

        return FrameQuality(brightness: brightness, sharpness: variance)
    }

    /// The most important problem with this frame, or nil if it looks fine. Light comes before
    /// blur, because a dark frame always reads as blurry and "add light" is the real advice.
    static func hint(for quality: FrameQuality) -> CaptureHint? {
        if quality.brightness < tooDarkBelow { return .tooDark }
        if quality.brightness > tooBrightAbove { return .tooBright }
        if quality.sharpness < blurThreshold { return .blurry }
        return nil
    }
}
