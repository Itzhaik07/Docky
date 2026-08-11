// Renders Docky's app icon at every size macOS wants, as vector drawing —
// no source bitmap, so it's crisp at 16px and 1024px alike and anyone can
// retune it by editing constants and re-running.
//
//   swiftc -O Tools/MakeIcon/main.swift -o /private/tmp/claude-501/s/730238560142/scratchpad/replay/tmp/make-icon
//   /private/tmp/claude-501/s/730238560142/scratchpad/replay/tmp/make-icon Assets/AppIcon.iconset
//   iconutil -c icns Assets/AppIcon.iconset -o Assets/AppIcon.icns
//
// Composition: the macOS squircle (824pt on the 1024 grid, per Apple's Big
// Sur+ template), an indigo gradient, a translucent Dock bar with the middle
// app tile lit, and a preview card floating above it — the app explaining
// itself in one picture.

import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func draw(in size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    defer { image.unlockFocus() }

    let s = size / 1024.0
    func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
        NSRect(x: x * s, y: y * s, width: w * s, height: h * s)
    }

    // Squircle: 824pt centered on the 1024 grid, radius ~185 (Apple template).
    let squircle = NSBezierPath(roundedRect: r(100, 100, 824, 824),
                                xRadius: 185 * s, yRadius: 185 * s)
    squircle.addClip()

    // Background gradient, indigo to deep violet.
    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.36, green: 0.42, blue: 0.98, alpha: 1),
        ending: NSColor(calibratedRed: 0.16, green: 0.12, blue: 0.45, alpha: 1))!
    gradient.draw(in: squircle, angle: -90)

    // Soft glow behind the card, so it reads as floating.
    let glow = NSBezierPath(ovalIn: r(272, 350, 480, 420))
    NSColor.white.withAlphaComponent(0.10).setFill()
    glow.fill()

    // The Dock bar.
    let dock = NSBezierPath(roundedRect: r(232, 172, 560, 104), xRadius: 30 * s, yRadius: 30 * s)
    NSColor.white.withAlphaComponent(0.26).setFill()
    dock.fill()

    // Three app tiles; the middle one is the hovered app, lit.
    let tileY: CGFloat = 192
    let tileSize: CGFloat = 64
    for (index, x) in [286.0, 480.0, 674.0].enumerated() {
        let tile = NSBezierPath(roundedRect: r(x, tileY, tileSize, tileSize),
                                xRadius: 16 * s, yRadius: 16 * s)
        if index == 1 {
            NSColor.white.withAlphaComponent(0.95).setFill()
        } else {
            NSColor.white.withAlphaComponent(0.42).setFill()
        }
        tile.fill()
    }

    // The preview card, floating above the lit tile.
    let cardRect = r(292, 380, 440, 330)
    let card = NSBezierPath(roundedRect: cardRect, xRadius: 40 * s, yRadius: 40 * s)
    NSColor(calibratedWhite: 0.97, alpha: 1).setFill()
    card.fill()

    // Card "content": a soft sky-gradient window body.
    let bodyRect = r(292 + 28, 380 + 28, 440 - 56, 330 - 108)
    let body = NSBezierPath(roundedRect: bodyRect, xRadius: 20 * s, yRadius: 20 * s)
    let bodyGradient = NSGradient(
        starting: NSColor(calibratedRed: 0.62, green: 0.74, blue: 1.0, alpha: 1),
        ending: NSColor(calibratedRed: 0.42, green: 0.52, blue: 0.95, alpha: 1))!
    bodyGradient.draw(in: body, angle: -90)

    // Traffic lights on the card header.
    let dotY: CGFloat = 380 + 330 - 52
    let dotColors = [
        NSColor(calibratedRed: 1.00, green: 0.38, blue: 0.35, alpha: 1),
        NSColor(calibratedRed: 1.00, green: 0.78, blue: 0.25, alpha: 1),
        NSColor(calibratedRed: 0.28, green: 0.83, blue: 0.36, alpha: 1),
    ]
    for (index, color) in dotColors.enumerated() {
        let dot = NSBezierPath(ovalIn: r(292 + 34 + CGFloat(index) * 40, dotY, 26, 26))
        color.setFill()
        dot.fill()
    }

    return image
}

func writePNG(_ image: NSImage, to path: String, pixels: Int) {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else { fatalError("rep failed") }
    rep.size = image.size
    guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png failed") }
    try! png.write(to: URL(fileURLWithPath: path))
}

// The ten renditions iconutil expects. Render each size natively — vector
// redraw, not downscale — so small sizes stay sharp.
let renditions: [(name: String, points: Int, scale: Int)] = [
    ("icon_16x16", 16, 1), ("icon_16x16@2x", 16, 2),
    ("icon_32x32", 32, 1), ("icon_32x32@2x", 32, 2),
    ("icon_128x128", 128, 1), ("icon_128x128@2x", 128, 2),
    ("icon_256x256", 256, 1), ("icon_256x256@2x", 256, 2),
    ("icon_512x512", 512, 1), ("icon_512x512@2x", 512, 2),
]

for rendition in renditions {
    let pixels = rendition.points * rendition.scale
    let image = draw(in: CGFloat(pixels))
    writePNG(image, to: "\(outDir)/\(rendition.name).png", pixels: pixels)
    print("\(rendition.name).png (\(pixels)px)")
}
print("done → \(outDir)")
