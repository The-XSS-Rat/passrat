// Draws the PassRat key icon at every size macOS asks for.
import AppKit
let folder = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let s = points * scale, u = CGFloat(s) / 32
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: s, pixelsHigh: s, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    NSColor(red: 1, green: 0.75, blue: 0.24, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 2.5 * u, y: 2.5 * u, width: 27 * u, height: 27 * u), xRadius: 6 * u, yRadius: 6 * u).fill()
    NSColor(white: 0.12, alpha: 1).set()
    let ring = NSBezierPath(ovalIn: NSRect(x: 7.5 * u, y: 12 * u, width: 8 * u, height: 8 * u)); ring.lineWidth = 2.8 * u; ring.stroke()
    NSRect(x: 15.5 * u, y: 14.6 * u, width: 9 * u, height: 2.8 * u).fill()
    NSRect(x: 21.7 * u, y: 11 * u, width: 2.8 * u, height: 5 * u).fill()
    try! image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
}
