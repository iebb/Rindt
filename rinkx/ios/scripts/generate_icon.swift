// Rebuild the typographic R app icon at the sizes declared by the asset catalog.
// xcrun swiftc ios/scripts/generate_icon.swift -o /tmp/rindt-icons
// /tmp/rindt-icons ios/Runner/Assets.xcassets/AppIcon.appiconset
import Foundation
import CoreGraphics
import CoreText
import ImageIO

struct Catalog: Decodable {
  struct Icon: Decodable { let filename: String; let size: String; let scale: String }
  let images: [Icon]
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: directory.appendingPathComponent("Contents.json")))
let space = CGColorSpace(name: CGColorSpace.sRGB)!
var written = Set<String>()
for icon in catalog.images where written.insert(icon.filename).inserted {
  let points = Double(icon.size.components(separatedBy: "x")[0])!
  let scale = Double(icon.scale.dropLast())!
  let size = Int((points * scale).rounded())
  let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
    bytesPerRow: size * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  context.setFillColor(CGColor(colorSpace: space, components: [0, 122.0 / 255, 1, 1])!)
  context.fill(CGRect(x: 0, y: 0, width: size, height: size))
  let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 700 * CGFloat(size) / 1024, nil)
  let attributes: [NSAttributedString.Key: Any] = [
    NSAttributedString.Key(kCTFontAttributeName as String): font,
    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
  ]
  let line = CTLineCreateWithAttributedString(NSAttributedString(string: "R", attributes: attributes))
  let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
  context.textPosition = CGPoint(x: (CGFloat(size) - bounds.width) / 2 - bounds.minX,
    y: (CGFloat(size) - bounds.height) / 2 - bounds.minY)
  CTLineDraw(line, context)
  let target = CGImageDestinationCreateWithURL(directory.appendingPathComponent(icon.filename) as CFURL,
    "public.png" as CFString, 1, nil)!
  CGImageDestinationAddImage(target, context.makeImage()!, nil)
  guard CGImageDestinationFinalize(target) else { fatalError("Could not write \(icon.filename)") }
}
print("Generated \(written.count) opaque Rindt icons")
