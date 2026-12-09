import CoreImage
import SwiftUI
import UIKit

/// A media preview drawn filling its frame, blurred once into a bitmap instead of with a live
/// `.blur`.
///
/// Human: A live blur is an offscreen render effect on a row that moves. Removed together with the
/// bubbles' shadows, clip masks and material, it took scrolling a media thread on an iPhone from
/// dropping frames to none; which of them cost most was not measured. The preview is static, so
/// the blur is baked once, off the main thread, and the row only moves a plain bitmap. Until the blurred copy is ready (a few milliseconds) the sharp preview shows.
/// Agent: Behaves like `Image(uiImage:).resizable().scaledToFill()`. `radius` is in points, as for
/// `.blur`; 0 shows `image` as it is. READS `image`; WRITES only its own state. Decrypted pixels:
/// the copy lives and dies with the row, never in a cache that would outlast a lock or a wipe.
struct PreBlurredImage: View {
    let image: UIImage
    /// Blur radius in points of the displayed size; 0 for none.
    let radius: CGFloat
    /// Width the image is displayed at, in points, to turn `radius` into pixels.
    let displayWidth: CGFloat

    /// The baked copy with the image it came from. Holding the source keeps its identity from
    /// being reused, so a copy can never show on a row that has moved on to another picture.
    @State private var baked: Baked?

    var body: some View {
        Image(uiImage: shown)
            .resizable()
            .scaledToFill()
            .task(id: Request(image: ObjectIdentifier(image), radius: radius, displayWidth: displayWidth)) {
                guard radius > 0, displayWidth > 0 else {
                    baked = nil
                    return
                }
                let source = image
                let result = await PreviewBlur.blurred(source, radius: radius, displayWidth: displayWidth)
                guard !Task.isCancelled else { return }
                baked = result.map { Baked(source: source, image: $0) }
            }
    }

    private var shown: UIImage {
        guard radius > 0, let baked, baked.source === image else { return image }
        return baked.image
    }

    private struct Baked {
        let source: UIImage
        let image: UIImage
    }

    private struct Request: Equatable {
        let image: ObjectIdentifier
        let radius: CGFloat
        let displayWidth: CGFloat
    }
}

/// Bakes Gaussian blurs of preview images.
///
/// Agent: `blurred` runs the filter off the main actor and keeps nothing. Returns nil only if
/// Core Image cannot render, in which case the sharp preview stays.
enum PreviewBlur {
    nonisolated private static let context = CIContext(options: [.cacheIntermediates: false])

    static func blurred(_ image: UIImage, radius points: CGFloat, displayWidth: CGFloat) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            render(image, radius: points, displayWidth: displayWidth)
        }.value
    }

    /// The blur itself. Edges are clamped first so the result does not fade to clear at the
    /// borders, then cropped back to the image's own extent.
    nonisolated static func render(_ image: UIImage, radius points: CGFloat, displayWidth: CGFloat) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let input = CIImage(cgImage: cg)
        let pixelsPerPoint = CGFloat(cg.width) / max(displayWidth, 1)
        let output = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(points * pixelsPerPoint))
            .cropped(to: input.extent)
        guard let rendered = context.createCGImage(output, from: input.extent) else { return nil }
        return UIImage(cgImage: rendered, scale: image.scale, orientation: image.imageOrientation)
    }
}

#Preview {
    let sample = UIImage(systemName: "photo.fill") ?? UIImage()
    HStack(spacing: 16) {
        PreBlurredImage(image: sample, radius: 0, displayWidth: 120)
            .frame(width: 120, height: 90)
            .clipped()
        PreBlurredImage(image: sample, radius: 1.5, displayWidth: 120)
            .frame(width: 120, height: 90)
            .clipped()
    }
    .padding()
}
