// The round app icons. gameIcon draws the game's own icon from the user's disc; neutralIcon uses nothing from the game
// and is what a shared app carries.
// STATIC.RAW on the disc is the icon the PlayStation 2 shows for saved games: a cube with the symbols of the four
// elements. Its 128x128 texture holds them as a 2x2 square; here each one gets a quarter of a disc.
import AppKit

private typealias RGB = SIMD3<Float>
/// One symbol as smooth functions of the position in its 64x64 tile: the ink, and the colour below it.
private struct Tile {
    var light = [Float](repeating: 0, count: 4096), colour = [RGB](repeating: .zero, count: 4096), ground: Float = 1, mean = RGB.zero
    init(_ texels: [Int], _ tx: Int, _ ty: Int) {
        let c = (0..<4096).map { i -> RGB in
            let t = texels[(ty * 64 + i / 64) * 128 + tx * 64 + i % 64]
            return RGB(Float(t & 31), Float(t >> 5 & 31), Float(t >> 10 & 31)) / 31
        }
        light = c.map { $0.max() }
        ground = light.sorted()[3600]
        // Colour without the lines: an average of the unpainted neighbours.
        for i in 0..<4096 {
            var sum = RGB.zero, weight: Float = 0
            for y in max(4, i / 64 - 6)...max(4, min(59, i / 64 + 6)) { for x in max(4, i % 64 - 6)...max(4, min(59, i % 64 + 6)) {
                let dx = Float(x - i % 64), dy = Float(y - i / 64), free = max(0, light[y * 64 + x] / ground - 0.62)
                let w = free * exp(-(dx * dx + dy * dy) / 9) + 1e-7
                sum += c[y * 64 + x] * w
                weight += w
            } }
            colour[i] = sum / weight
        }
        mean = colour.reduce(.zero, +) / 4096
    }
    /// Cubic B-spline: smooth, without ringing. Positions outside the painted part use its edge.
    func sample<T>(_ x: Float, _ y: Float, _ zero: T, _ add: (T, Int, Float) -> T) -> T {
        let px = min(max(x, 4), 59), py = min(max(y, 4), 59), fx = px - floor(px), fy = py - floor(py)
        func w(_ f: Float) -> [Float] { [(1 - f) * (1 - f) * (1 - f) / 6, (3 * f * f * f - 6 * f * f + 4) / 6, (-3 * f * f * f + 3 * f * f + 3 * f + 1) / 6, f * f * f / 6] }
        let wx = w(fx), wy = w(fy)
        var r = zero
        for j in 0..<4 { for i in 0..<4 { r = add(r, (Int(py) + j - 1) * 64 + Int(px) + i - 1, wx[i] * wy[j]) } }
        return r
    }
    func ink(_ x: Float, _ y: Float) -> Float {
        let ex = min(x, 63 - x) - 3.5, ey = min(y, 63 - y) - 3.5
        guard ex > 0, ey > 0, ex + ey > 4 else { return 0 } // the tile's dark border and its corners
        let t = min(max((0.57 - sample(x, y, Float(0)) { $0 + light[$1] * $2 } / ground) / 0.10, 0), 1)
        return t * t * (3 - 2 * t)
    }
    func fill(_ x: Float, _ y: Float) -> RGB { // evens out away from the symbol
        let d = SIMD2(x - 31.5, y - 31.5), t = min(max(((d * d).sum().squareRoot() - 20) / 14, 0), 1), k = t * t * (3 - 2 * t)
        return sample(x, y, RGB.zero) { $0 + colour[$1] * $2 } * (1 - k) + mean * 1.04 * k
    }
}

/// The disc, 1024x1024. `file` must be the original STATIC.RAW.
func gameIcon(_ file: [UInt8], size: Int) -> CGImage {
    func u16(_ o: Int) -> Int { Int(file[o]) | Int(file[o + 1]) << 8 }
    func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
    precondition(u32(0) == 0x10000, "not a PlayStation 2 icon")
    var at = 20 + u32(16) * (8 * u32(4) + 16) // header, vertices
    let frames = u32(at + 16)
    at += 20
    for _ in 0..<frames { at += 8 + 8 * u32(at + 4) }
    var texels: [Int] = []
    if u32(8) & 8 != 0 { // run-length coded
        at += 4
        while texels.count < 128 * 128 {
            let n = u16(at)
            at += 2
            if n >= 0xff00 { for _ in 0..<(0x10000 - n) { texels.append(u16(at)); at += 2 } } else { texels += Array(repeating: u16(at), count: n); at += 2 }
        }
    } else { texels = (0..<128 * 128).map { u16(at + $0 * 2) } }

    let n = 1024, centre = SIMD2<Float>(512, 504), radius: Float = 440
    let tiles = [Tile(texels, 0, 0), Tile(texels, 1, 0), Tile(texels, 0, 1), Tile(texels, 1, 1)]
    var pixels = [UInt8](repeating: 255, count: n * n * 4)
    for y in 0..<n { for x in 0..<n {
        let p = SIMD2(Float(x) + 0.5, Float(y) + 0.5) - centre, right = p.x > 0, below = p.y > 0
        // The symbol sits in the largest circle that fits into the quarter.
        let middle = radius * 0.415, scale: Float = 5.85
        let u = (p.x - (right ? middle : -middle)) / scale + 31.5, v = (p.y - (below ? middle : -middle)) / scale + 31.5
        let tile = tiles[(below ? 2 : 0) + (right ? 1 : 0)]
        var c = tile.fill(u, v)
        let r = (p * p).sum().squareRoot() / radius
        c *= 1.06 - 0.20 * r * r - 0.05 * p.y / radius // a little depth
        let cross = min(max(6.5 - min(abs(p.x), abs(p.y)), 0), 1), rim = min(max((r - 0.972) * radius / 1.5, 0), 1)
        c *= 1 - max(tile.ink(u, v), max(cross, rim)) * 0.93
        for k in 0..<3 { pixels[(y * n + x) * 4 + k] = UInt8(min(max(c[k], 0), 1) * 255 + 0.5) }
    } }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!, opaque = CGImageAlphaInfo.noneSkipLast.rawValue
    let art = CGContext(data: &pixels, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space, bitmapInfo: opaque)!.makeImage()!
    return round(size) { c in c.draw(art, in: CGRect(x: 0, y: 0, width: 1024, height: 1024)) }
}

/// Four plain quarters around a play button.
func neutralIcon(size: Int) -> CGImage {
    round(size) { c in
        let m = CGPoint(x: 512, y: 520)
        for (i, rgb) in [(0.90, 0.72, 0.36), (0.78, 0.86, 0.92), (0.30, 0.52, 0.74), (0.45, 0.58, 0.36)].enumerated() {
            c.setFillColor(CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1))
            c.move(to: m)
            c.addArc(center: m, radius: 460, startAngle: .pi / 2 * CGFloat(i), endAngle: .pi / 2 * CGFloat(i + 1), clockwise: false)
            c.fillPath()
        }
        c.setFillColor(CGColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 1))
        c.fillEllipse(in: CGRect(x: m.x - 215, y: m.y - 215, width: 430, height: 430))
        c.setFillColor(CGColor(gray: 0.97, alpha: 1))
        c.setStrokeColor(CGColor(gray: 0.97, alpha: 1))
        c.setLineWidth(36)
        c.setLineJoin(.round)
        c.addLines(between: [CGPoint(x: m.x - 58, y: m.y + 96), CGPoint(x: m.x - 58, y: m.y - 96), CGPoint(x: m.x + 108, y: m.y)])
        c.closePath()
        c.drawPath(using: .fillStroke)
    }
}

private func round(_ size: Int, _ paint: (CGContext) -> Void) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!, s = CGFloat(size) / 1024
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: s, y: s)
    c.interpolationQuality = .high
    let disc = CGRect(x: 72, y: 80, width: 880, height: 880)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: CGColor(gray: 0, alpha: 0.35))
    c.setFillColor(CGColor(gray: 0.1, alpha: 1))
    c.fillEllipse(in: disc)
    c.restoreGState()
    c.addEllipse(in: disc)
    c.clip()
    paint(c)
    return c.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: url, options: .atomic)
}
