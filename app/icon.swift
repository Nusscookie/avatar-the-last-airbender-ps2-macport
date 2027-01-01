// Draws the round app icon: swift app/icon.swift OUT.png SIZE
import AppKit
let size = Int(CommandLine.arguments[2])!, s = CGFloat(size) / 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ h: Int, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }
func gradient(_ a: Int, _ b: Int, _ from: CGFloat, _ to: CGFloat) {
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(a), rgb(b)] as CFArray, locations: nil)!, start: CGPoint(x: 512, y: from), end: CGPoint(x: 512, y: to), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
c.scaleBy(x: s, y: s)
c.interpolationQuality = .high
let disc = CGRect(x: 72, y: 80, width: 880, height: 880)
c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: rgb(0, 0.35))
c.setFillColor(rgb(0xE8641B)); c.fillEllipse(in: disc)
c.restoreGState()
c.saveGState()
c.addEllipse(in: disc); c.clip()
gradient(0xFFC24A, 0xE2541A, 960, 80)
c.restoreGState()
// Three air swirls that start in the middle and curl inwards.
c.translateBy(x: 512, y: 486)
c.setFillColor(rgb(0xFFF8E8))
let reach: CGFloat = 206, turns: CGFloat = 1.6
for arm in 0..<3 {
    let a = CGFloat(arm) * 2 * .pi / 3 + .pi / 2
    func point(_ t: CGFloat, _ side: CGFloat) -> CGPoint {
        let angle = a + .pi - t * turns * 2 * .pi
        let r = 36 + (reach - 36) * pow(1 - t, 1.25) + side * (28 - 12 * t)
        return CGPoint(x: cos(a) * reach + cos(angle) * r, y: sin(a) * reach + sin(angle) * r)
    }
    // A band that gets thinner towards its round end.
    let band = CGMutablePath()
    band.addLines(between: (0...600).map { point(CGFloat($0) / 600, 1) } + (0...600).reversed().map { point(CGFloat($0) / 600, -1) })
    band.closeSubpath()
    c.addPath(band); c.fillPath()
    for (t, w) in [(CGFloat(0), CGFloat(28)), (1, 16)] {
        let e = point(t, 0)
        c.fillEllipse(in: CGRect(x: e.x - w, y: e.y - w, width: 2 * w, height: 2 * w))
    }
}
let rep = NSBitmapImageRep(cgImage: c.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
