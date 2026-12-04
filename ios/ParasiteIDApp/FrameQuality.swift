import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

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

    /// Measures a captured photo, not a preview frame. Used on the review screen so the
    /// warning describes the photo the user is looking at.
    ///
    /// It decodes to at most `maxPixelSize` on the long edge and measures the **whole** frame.
    /// The detector also looks at the whole frame (it letterboxes it), whereas the live preview
    /// hint only samples the centre square. The decode is the expensive part, so call this off
    /// the main thread.
    static func analyze(imageData: Data, maxPixelSize: Int = 1024) -> FrameQuality? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }

        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)

        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        return pixels.withUnsafeBufferPointer {
            analyze(luma: $0.baseAddress!, width: width, height: height, stride: width, fullFrame: true)
        }
    }

    /// The pixel maths, separated from CoreVideo so it can be tested on plain arrays.
    ///
    /// - Parameter fullFrame: measure the whole image instead of the centre square. The live
    ///   preview uses the centre (cheap, a few times a second); a captured photo uses all of it.
    static func analyze(luma: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int,
                        fullFrame: Bool = false) -> FrameQuality? {
        let regionW = fullFrame ? width : min(regionSide, width, height)
        let regionH = fullFrame ? height : regionW
        guard regionW >= 3, regionH >= 3 else { return nil }

        let x0 = (width - regionW) / 2
        let y0 = (height - regionH) / 2

        @inline(__always) func pixel(_ x: Int, _ y: Int) -> Double {
            Double(luma[(y0 + y) * stride + (x0 + x)])
        }

        var sum = 0.0
        for y in 0..<regionH {
            for x in 0..<regionW { sum += pixel(x, y) }
        }
        let brightness = sum / Double(regionW * regionH)

        // 4-neighbour Laplacian over the interior; its variance rises with fine detail.
        var lapSum = 0.0
        var lapSumSquares = 0.0
        var count = 0.0
        for y in 1..<(regionH - 1) {
            for x in 1..<(regionW - 1) {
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
