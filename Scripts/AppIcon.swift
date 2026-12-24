import SwiftUI
import ImageIO

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let logo = CGImageSourceCreateImageAtIndex(source, 0, nil),
      logo.width == logo.height, logo.width >= 512,
      let colors = CGColorSpace(name: CGColorSpace.sRGB) else {
    fatalError("需要正方形品牌原图")
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let edge = (CGFloat(pixels) * 100 / 1024).rounded()
        let bounds = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        let plate = bounds.insetBy(dx: edge, dy: edge)
        let mask = RoundedRectangle(cornerRadius: plate.width * 0.225, style: .continuous)
        let bitmap = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                               bytesPerRow: 0, space: colors,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.clear(bounds)
        bitmap.addPath(mask.path(in: plate).cgPath)
        bitmap.clip()
        bitmap.interpolationQuality = .high
        bitmap.draw(logo, in: plate)
        let suffix = scale == 2 ? "@2x" : ""
        let target = output.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        let writer = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, bitmap.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
    }
}
