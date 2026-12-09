import Testing
import UIKit
@testable import shroud

/// Un-downloaded photo and video previews are blurred once into a bitmap (`PreviewBlur`) instead
/// of with a live `.blur`, an offscreen effect on a scrolling row. These pin what the baked blur
/// must keep: the size, a visible softening, and solid edges.
@MainActor
struct PreviewBlurTests {
    /// A hard black/white split down the middle: a blur must soften it.
    private func split(width: Int = 80, height: Int = 40) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            UIColor.white.setFill()
            context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        }
    }

    /// Red, green, blue, alpha of one pixel, 0...255.
    private func pixel(_ image: UIImage, x: Int, y: Int) -> [UInt8] {
        guard let cg = image.cgImage else { return [] }
        var data = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let drawn: Void? = data.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.draw(cg, in: CGRect(x: -x, y: -(cg.height - 1 - y), width: cg.width, height: cg.height))
            return ()
        }
        return drawn == nil ? [] : data
    }

    @Test func keepsTheImageSize() throws {
        let image = split()
        let blurred = try #require(PreviewBlur.render(image, radius: 1.5, displayWidth: 80))
        #expect(blurred.cgImage?.width == 80)
        #expect(blurred.cgImage?.height == 40)
    }

    @Test func softensAHardEdge() throws {
        let image = split()
        let sharpLeft = pixel(image, x: 39, y: 20)
        #expect(sharpLeft.first == 0)
        let blurred = try #require(PreviewBlur.render(image, radius: 3, displayWidth: 80))
        // Right next to the split, the black side picks up some of the white.
        let soft = pixel(blurred, x: 39, y: 20)
        #expect((soft.first ?? 0) > 20)
    }

    @Test func edgesStaySolid() throws {
        let blurred = try #require(PreviewBlur.render(split(), radius: 3, displayWidth: 80))
        // A plain Gaussian blur pulls clear pixels in from outside; the clamp keeps edges opaque.
        #expect(pixel(blurred, x: 0, y: 0).last == 255)
        #expect(pixel(blurred, x: 79, y: 39).last == 255)
    }
}
