import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generate the standard iconset at build time without a design tool or an asset catalog.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let factor = CGFloat(pixels) / 128
        context.scaleBy(x: factor, y: factor)
        let tile = CGPath(roundedRect: CGRect(x: 11, y: 11, width: 106, height: 106),
                          cornerWidth: 25, cornerHeight: 25, transform: nil)
        context.addPath(tile)
        context.clip()
        // A uniform scanline per gradient step avoids noisy dithering in the PNGs.
        for row in 0..<pixels {
            let y = CGFloat(row) / factor
            let t = min(1, max(0, (y + 0.5 / factor - 11) / 106))
            context.setFillColor(red: 0.06 + 0.06 * t, green: 0.22 + 0.43 * t, blue: 0.64 + 0.36 * t, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 128, height: 1 / factor))
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        for (i, height) in [18, 32, 47, 25, 38].enumerated() {
            let bar = CGRect(x: 29 + 15 * i, y: 53, width: 10, height: height)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.fillPath()
        }
        context.addPath(CGPath(roundedRect: CGRect(x: 25, y: 27, width: 78, height: 18),
                               cornerWidth: 7, cornerHeight: 7, transform: nil))
        context.fillPath()
        context.setFillColor(CGColor(red: 0, green: 0.3, blue: 0.74, alpha: 1))
        context.fillEllipse(in: CGRect(x: 85, y: 32, width: 8, height: 8))
        let filename = "icon_\(points)x\(points)" + (scale == 1 ? "" : "@2x") + ".png"
        let destination = CGImageDestinationCreateWithURL(folder.appendingPathComponent(filename) as CFURL,
                                                         UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
    }
}
