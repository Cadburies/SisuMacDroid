// Renders the SisuMacDroid app icon: the SISU sails with a USB trident cut
// into them (the seam between the sails is the trident's stem). Geometry is
// in the logo's 1392x1568 display space, mapped onto the 1024 icon grid.
//
// Usage: swift scripts/app-icon.swift Sources/SisuMacDroidApp/Assets.xcassets/AppIcon.appiconset
import AppKit
import CoreGraphics

let teal = CGColor(srgbRed: 0x49 / 255, green: 0xB7 / 255, blue: 0xAE / 255, alpha: 1)
let deep = CGColor(srgbRed: 0x00 / 255, green: 0x8B / 255, blue: 0xAD / 255, alpha: 1)
let sky = CGColor(srgbRed: 0x84 / 255, green: 0xD0 / 255, blue: 0xF0 / 255, alpha: 1)
let paper = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: -CGFloat(pixels) / 1024)  // 1024 grid, top-left origin

    // macOS icon grid: 824pt body centred, continuous-ish corners, soft shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 24,
                  color: CGColor(srgbRed: 0, green: 0.2, blue: 0.3, alpha: 0.30))
    ctx.addPath(bodyPath)
    ctx.setFillColor(paper)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let bg = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        CGColor(srgbRed: 0.91, green: 0.965, blue: 0.98, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

    // Logo space -> icon space.
    let s: CGFloat = 0.70
    let origin = CGPoint(x: 712, y: 30)
    let anchor = CGPoint(x: 512, y: 172)
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: (x - origin.x) * s + anchor.x, y: (y - origin.y) * s + anchor.y)
    }

    func fill(_ color: CGColor, _ build: (CGMutablePath) -> Void) {
        let path = CGMutablePath()
        build(path)
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
    }

    let mast = (x: CGFloat(445), y: CGFloat(30))

    // Jib: deep outer crescent.
    fill(deep) { path in
        path.move(to: p(mast.x, mast.y))
        path.addCurve(to: p(975, 700), control1: p(720, 215), control2: p(985, 470))
        path.addCurve(to: p(883, 937), control1: p(972, 815), control2: p(935, 890))
        path.closeSubpath()
    }
    // Jib: lighter inner body.
    fill(teal) { path in
        path.move(to: p(mast.x, mast.y))
        path.addCurve(to: p(885, 590), control1: p(700, 220), control2: p(900, 420))
        path.addCurve(to: p(808, 782), control1: p(880, 680), control2: p(850, 745))
        path.addLine(to: p(mast.x, mast.y))
    }
    // Mainsail.
    fill(teal) { path in
        path.move(to: p(mast.x, mast.y))
        path.addLine(to: p(550, 817))
        path.addLine(to: p(810, 845))
    }
    // Mainsail light-blue belly.
    fill(sky) { path in
        path.move(to: p(500, 440))
        path.addCurve(to: p(692, 690), control1: p(630, 525), control2: p(725, 610))
        path.addCurve(to: p(550, 817), control1: p(672, 760), control2: p(605, 798))
        path.addLine(to: p(500, 440))
    }
    // Water: a swash in the logo's script stroke.
    fill(deep) { path in
        path.move(to: p(300, 985))
        path.addCurve(to: p(800, 975), control1: p(470, 925), control2: p(640, 1035))
        path.addCurve(to: p(1130, 935), control1: p(930, 930), control2: p(1050, 915))
        path.addCurve(to: p(800, 1010), control1: p(1050, 965), control2: p(930, 1040))
        path.addCurve(to: p(300, 985), control1: p(640, 1060), control2: p(450, 960))
    }

    // USB trident, cut in paper. The stem is the seam between the sails, so the
    // local frame runs from the foot of the seam toward the masthead.
    let foot = CGPoint(x: 846, y: 891)
    let dir = CGVector(dx: mast.x - foot.x, dy: mast.y - foot.y)
    let len = (dir.dx * dir.dx + dir.dy * dir.dy).squareRoot()
    let angle = atan2(dir.dx / len, -(dir.dy / len))  // rotation taking local -y onto dir

    ctx.saveGState()
    let f = p(foot.x, foot.y)
    ctx.translateBy(x: f.x, y: f.y)
    ctx.rotate(by: angle)
    ctx.scaleBy(x: s, y: s)
    ctx.setFillColor(paper)
    ctx.setStrokeColor(paper)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // The logo's hairline seam continues past the arrow to the masthead.
    ctx.setLineWidth(7)
    ctx.move(to: CGPoint(x: 0, y: -700))
    ctx.addLine(to: CGPoint(x: 0, y: -len))
    ctx.strokePath()
    let stem: CGFloat = 22
    ctx.setLineWidth(stem)
    // Stem: from below the foot (base dot) up to the arrow.
    ctx.move(to: CGPoint(x: 0, y: 0))
    ctx.addLine(to: CGPoint(x: 0, y: -690))
    ctx.strokePath()
    // Arrowhead.
    ctx.move(to: CGPoint(x: 0, y: -770))
    ctx.addLine(to: CGPoint(x: 34, y: -680))
    ctx.addLine(to: CGPoint(x: -34, y: -680))
    ctx.closePath()
    ctx.fillPath()
    // Left branch into the mainsail, ending in a circle.
    ctx.move(to: CGPoint(x: 0, y: -300))
    ctx.addLine(to: CGPoint(x: -88, y: -400))
    ctx.addLine(to: CGPoint(x: -88, y: -500))
    ctx.strokePath()
    ctx.fillEllipse(in: CGRect(x: -88 - 30, y: -500 - 30, width: 60, height: 60))
    // Right branch into the jib, ending in a square.
    ctx.move(to: CGPoint(x: 0, y: -230))
    ctx.addLine(to: CGPoint(x: 96, y: -330))
    ctx.addLine(to: CGPoint(x: 96, y: -420))
    ctx.strokePath()
    ctx.fill(CGRect(x: 96 - 26, y: -420 - 52, width: 52, height: 52))
    ctx.restoreGState()

    // Base dot of the trident, in the logo's deep teal (echoes the "i" dot).
    let dot = p(foot.x + 10, foot.y + 55)
    ctx.setFillColor(deep)
    ctx.fillEllipse(in: CGRect(x: dot.x - 26, y: dot.y - 26, width: 52, height: 52))
    ctx.restoreGState()
    return ctx.makeImage()!
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
var images: [String] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let file = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let rep = NSBitmapImageRep(cgImage: render(pixels: points * scale))
        try rep.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(file))
        images.append("""
            { "filename" : "\(file)", "idiom" : "mac", "scale" : "\(scale)x", "size" : "\(points)x\(points)" }
        """)
    }
}
let contents = "{\n  \"images\" : [\n" + images.joined(separator: ",\n") + "\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n"
try contents.write(to: directory.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
