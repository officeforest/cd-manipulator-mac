import CoreGraphics
import Foundation
import ImageIO

func makeRGBA(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, a])!
}

func renderIconImage(pixelSize: Int) -> CGImage? {
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let s = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: s, y: s)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let bgRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: 185, cornerHeight: 185, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: makeRGBA(0, 0, 0, 0.45))
    ctx.setFillColor(makeRGBA(0.08, 0.10, 0.15, 1.0))
    ctx.addPath(bgPath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    if let bgGrad = CGGradient(
        colorsSpace: space,
        colors: [makeRGBA(0.18, 0.22, 0.32), makeRGBA(0.07, 0.09, 0.14)] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    }
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(makeRGBA(1, 1, 1, 0.14))
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()

    let center = CGPoint(x: 512, y: 512)
    let outerR: CGFloat = 322
    let holeR: CGFloat = 54

    let discRing = CGMutablePath()
    discRing.addEllipse(in: CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2))
    discRing.addEllipse(in: CGRect(x: center.x - holeR, y: center.y - holeR, width: holeR * 2, height: holeR * 2))

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: makeRGBA(0, 0, 0, 0.55))
    ctx.addPath(discRing)
    ctx.setFillColor(makeRGBA(0.75, 0.80, 0.88, 1.0))
    ctx.drawPath(using: .eoFill)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(discRing)
    ctx.clip(using: .evenOdd)

    if let metalGrad = CGGradient(
        colorsSpace: space,
        colors: [
            makeRGBA(0.96, 0.98, 1.00),
            makeRGBA(0.74, 0.79, 0.86),
            makeRGBA(0.91, 0.94, 0.98),
            makeRGBA(0.58, 0.65, 0.74)
        ] as CFArray,
        locations: [0.0, 0.42, 0.62, 1.0]
    ) {
        ctx.drawLinearGradient(metalGrad, start: CGPoint(x: 220, y: 804), end: CGPoint(x: 804, y: 220), options: [])
    }

    let wedges: [(CGFloat, CGFloat, CGColor)] = [
        (22, 52, makeRGBA(0.20, 0.82, 1.00, 0.40)),
        (46, 74, makeRGBA(0.25, 0.95, 0.68, 0.34)),
        (118, 148, makeRGBA(0.88, 0.35, 0.98, 0.32)),
        (142, 168, makeRGBA(1.00, 0.72, 0.28, 0.28))
    ]
    for (degStart, degEnd, color) in wedges {
        for offsetDeg in [CGFloat(0), CGFloat(180)] {
            let a1 = (degStart + offsetDeg) * .pi / 180.0
            let a2 = (degEnd + offsetDeg) * .pi / 180.0
            let wedge = CGMutablePath()
            wedge.move(to: center)
            wedge.addArc(center: center, radius: outerR + 10, startAngle: a1, endAngle: a2, clockwise: false)
            wedge.closeSubpath()
            ctx.addPath(wedge)
            ctx.setFillColor(color)
            ctx.fillPath()
        }
    }

    for r in stride(from: CGFloat(130), through: CGFloat(295), by: CGFloat(27)) {
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        ctx.setStrokeColor(r < 175 ? makeRGBA(0.10, 0.45, 0.95, 0.22) : makeRGBA(1, 1, 1, 0.22))
        ctx.setLineWidth(2.2)
        ctx.strokeEllipse(in: rect)
    }

    let hubR: CGFloat = 110
    let hubRing = CGMutablePath()
    hubRing.addEllipse(in: CGRect(x: center.x - hubR, y: center.y - hubR, width: hubR * 2, height: hubR * 2))
    hubRing.addEllipse(in: CGRect(x: center.x - holeR, y: center.y - holeR, width: holeR * 2, height: holeR * 2))
    ctx.addPath(hubRing)
    ctx.setFillColor(makeRGBA(0.18, 0.22, 0.30, 0.38))
    ctx.drawPath(using: .eoFill)

    ctx.setStrokeColor(makeRGBA(1, 1, 1, 0.55))
    ctx.setLineWidth(3.0)
    ctx.strokeEllipse(in: CGRect(x: center.x - hubR, y: center.y - hubR, width: hubR * 2, height: hubR * 2))

    ctx.setStrokeColor(makeRGBA(1, 1, 1, 0.65))
    ctx.setLineWidth(4.5)
    ctx.strokeEllipse(in: CGRect(x: center.x - outerR + 2, y: center.y - outerR + 2, width: (outerR - 2) * 2, height: (outerR - 2) * 2))
    ctx.restoreGState()

    ctx.setStrokeColor(makeRGBA(1, 1, 1, 0.45))
    ctx.setLineWidth(3.0)
    ctx.strokeEllipse(in: CGRect(x: center.x - holeR, y: center.y - holeR, width: holeR * 2, height: holeR * 2))

    let badgeCenter = CGPoint(x: 742, y: 274)
    let badgeR: CGFloat = 108
    let badgeRect = CGRect(x: badgeCenter.x - badgeR, y: badgeCenter.y - badgeR, width: badgeR * 2, height: badgeR * 2)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: makeRGBA(0, 0, 0, 0.45))
    ctx.fillEllipse(in: badgeRect)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addEllipse(in: badgeRect)
    ctx.clip()
    if let badgeGrad = CGGradient(
        colorsSpace: space,
        colors: [makeRGBA(0.20, 0.64, 1.00), makeRGBA(0.02, 0.38, 0.88)] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            badgeGrad,
            start: CGPoint(x: badgeCenter.x, y: badgeCenter.y + badgeR),
            end: CGPoint(x: badgeCenter.x, y: badgeCenter.y - badgeR),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.setStrokeColor(makeRGBA(1, 1, 1, 0.90))
    ctx.setLineWidth(7.0)
    ctx.strokeEllipse(in: badgeRect)

    ctx.saveGState()
    ctx.setStrokeColor(makeRGBA(1, 1, 1, 0.98))
    ctx.setLineWidth(16.0)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let bx = badgeCenter.x
    let by = badgeCenter.y
    ctx.move(to: CGPoint(x: bx, y: by + 48))
    ctx.addLine(to: CGPoint(x: bx, y: by - 20))
    ctx.move(to: CGPoint(x: bx - 34, y: by + 10))
    ctx.addLine(to: CGPoint(x: bx, y: by - 24))
    ctx.addLine(to: CGPoint(x: bx + 34, y: by + 10))
    ctx.move(to: CGPoint(x: bx - 44, y: by - 48))
    ctx.addLine(to: CGPoint(x: bx + 44, y: by - 48))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw NSError(domain: "IconGen", code: 1)
    }
    CGImageDestinationAddImage(dest, image, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "IconGen", code: 2)
    }
}

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Assets/AppIcon.icns"
let outURL = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let tmpIconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("CDMAppIcon_\(ProcessInfo.processInfo.processIdentifier).iconset")
try? FileManager.default.removeItem(at: tmpIconset)
try FileManager.default.createDirectory(at: tmpIconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpIconset) }

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

var renderedBySize: [Int: CGImage] = [:]
for (filename, px) in specs {
    let img: CGImage
    if let cached = renderedBySize[px] {
        img = cached
    } else {
        guard let created = renderIconImage(pixelSize: px) else {
            fputs("Failed to render \(px)x\(px)\n", stderr)
            exit(1)
        }
        renderedBySize[px] = created
        img = created
    }
    try writePNG(img, to: tmpIconset.appendingPathComponent(filename))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tmpIconset.path, "-o", outURL.path]
try proc.run()
proc.waitUntilExit()

if proc.terminationStatus != 0 {
    let icnsSizes = [16, 32, 64, 128, 256, 512, 1024]
    guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "com.apple.icns" as CFString, icnsSizes.count, nil) else {
        exit(1)
    }
    for sz in icnsSizes {
        if let img = renderedBySize[sz] { CGImageDestinationAddImage(dest, img, nil) }
    }
    guard CGImageDestinationFinalize(dest) else { exit(1) }
}
print("Generated icon: \(outURL.path)")
