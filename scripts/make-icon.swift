// Draws AgentBar's app icon: three usage meters (a track and its fill, as in
// the panel's limit rows) on a dark rounded square, the fullest one amber.
// Writes Resources/AppIcon.icns (via an .iconset and iconutil) and
// Resources/AppIcon-1024.png.
//   swift scripts/make-icon.swift
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AgentBar.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)          // draw in a 1024 grid

    // Background: macOS icon grid (824 px body, ~185 px corner radius), dark gradient.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(shape); ctx.setFillColor(color(0x1e1e2e)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let bg = CGGradient(colorsSpace: nil, colors: [color(0x2a2b3d), color(0x15161e)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])

    // Three meters: track, then fill. Top to bottom: 72% (amber, near its
    // limit), 45% and 20% (cyan → green, the panel's healthy fill).
    let left: CGFloat = 230, width: CGFloat = 564, height: CGFloat = 96, radius: CGFloat = 48
    let rows: [(y: CGFloat, fill: CGFloat, from: UInt32, to: UInt32)] = [
        (650, 0.72, 0xffb347, 0xff7a45),
        (464, 0.45, 0x33ccff, 0x22e6cc),
        (278, 0.20, 0x22e6cc, 0x00ff99),
    ]
    for row in rows {
        let track = CGRect(x: left, y: row.y, width: width, height: height)
        ctx.addPath(CGPath(roundedRect: track, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setFillColor(color(0xffffff, 0.10)); ctx.fillPath()
        let fill = CGRect(x: left, y: row.y, width: max(height, width * row.fill), height: height)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: fill, cornerWidth: radius, cornerHeight: radius, transform: nil)); ctx.clip()
        let g = CGGradient(colorsSpace: nil, colors: [color(row.from), color(row.to)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: fill.minX, y: 0), end: CGPoint(x: fill.maxX, y: 0), options: [])
        ctx.restoreGState()
    }
    ctx.restoreGState()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

for (pt, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for sc in scales {
        let name = "icon_\(pt)x\(pt)\(sc == 2 ? "@2x" : "").png"
        try! draw(pt * sc).write(to: iconset.appendingPathComponent(name))
    }
}
let out = root.appendingPathComponent("Resources")
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
try! draw(1024).write(to: out.appendingPathComponent("AppIcon-1024.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote Resources/AppIcon.icns" : "iconutil failed")
