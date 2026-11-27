import Cocoa

let outPath = CommandLine.arguments[1]

func rgb(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255, alpha: a)
}

func renderIcon(px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    let cs = CGColorSpaceCreateDeviceRGB()

    // macOS squircle-style rounded background
    let pad = s * 0.08
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let corner = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    c.saveGState()
    c.addPath(bgPath)
    c.clip()
    let bgGrad = CGGradient(colorsSpace: cs, colors: [rgb(0x161B33), rgb(0x0B0E1A)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

    // Subtle cosmic radial glow behind sparkle
    let center = CGPoint(x: s / 2, y: s / 2)
    let glow = CGGradient(colorsSpace: cs, colors: [rgb(0x4285F4, 0.35), rgb(0x9B72CB, 0.12), rgb(0x0B0E1A, 0)] as CFArray, locations: [0, 0.45, 1])!
    c.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: s * 0.44, options: [])

    // Gemini 4-pointed sparkle
    func drawStar(at pt: CGPoint, r: CGFloat, k: CGFloat) {
        let p = CGMutablePath()
        let d = r * k
        p.move(to: CGPoint(x: pt.x, y: pt.y + r))
        p.addQuadCurve(to: CGPoint(x: pt.x + r, y: pt.y), control: CGPoint(x: pt.x + d, y: pt.y + d))
        p.addQuadCurve(to: CGPoint(x: pt.x, y: pt.y - r), control: CGPoint(x: pt.x + d, y: pt.y - d))
        p.addQuadCurve(to: CGPoint(x: pt.x - r, y: pt.y), control: CGPoint(x: pt.x - d, y: pt.y - d))
        p.addQuadCurve(to: CGPoint(x: pt.x, y: pt.y + r), control: CGPoint(x: pt.x - d, y: pt.y + d))
        p.closeSubpath()
        c.saveGState()
        c.addPath(p)
        c.clip()
        let sg = CGGradient(colorsSpace: cs, colors: [rgb(0x4FC3F7), rgb(0x4285F4), rgb(0x9B72CB), rgb(0xE06C9F)] as CFArray, locations: [0, 0.35, 0.72, 1])!
        c.drawLinearGradient(sg, start: CGPoint(x: pt.x - r, y: pt.y + r), end: CGPoint(x: pt.x + r, y: pt.y - r), options: [])
        c.restoreGState()
    }

    drawStar(at: center, r: s * 0.34, k: 0.20)
    drawStar(at: CGPoint(x: s * 0.72, y: s * 0.73), r: s * 0.085, k: 0.16)
    c.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// Pack standard macOS PNG-based ICNS container
let entries: [(String, Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64),
    ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512),
]

var body = Data()
var cache: [Int: Data] = [:]
for (tag, px) in entries {
    let png = cache[px] ?? { let d = renderIcon(px: px); cache[px] = d; return d }()
    body.append(contentsOf: tag.utf8)
    var len = UInt32(png.count + 8).bigEndian
    body.append(Data(bytes: &len, count: 4))
    body.append(png)
}

var icns = Data("icns".utf8)
var total = UInt32(body.count + 8).bigEndian
icns.append(Data(bytes: &total, count: 4))
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outPath))
