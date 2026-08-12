import AppKit
import SwiftUI

/// The dominant colour of an app's icon, for tinting its selection ring.
///
/// Small touch, disproportionate effect: selecting a Chrome window glows
/// Chrome-yellow, Slack glows aubergine. It makes the switcher feel like it
/// knows what it's showing you rather than painting everything system-blue.
///
/// Computed once per app and cached — icon pixels don't change at runtime.
@MainActor
enum AppTint {
    private static var cache: [pid_t: Color] = [:]

    static func color(for app: NSRunningApplication) -> Color {
        switch Preferences.shared.accentSource {
        case "accent":
            return .accentColor
        case "custom":
            return Color(hue: Preferences.shared.customAccentHue,
                         saturation: 0.75, brightness: 0.9)
        default:
            let pid = app.processIdentifier
            if let cached = cache[pid] { return cached }
            let color = dominant(of: app.icon) ?? .accentColor
            cache[pid] = color
            return color
        }
    }

    /// Average the icon at 1×1 — the cheapest possible dominant-colour
    /// approximation — then push saturation up so muted averages still read
    /// as a colour rather than grey.
    private static func dominant(of icon: NSImage?) -> Color? {
        guard let icon,
              let tiff = icon.tiffRepresentation,
              let source = CGImageSourceCreateWithData(tiff as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }

        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        let alpha = Double(pixel[3]) / 255
        guard alpha > 0.05 else { return nil }
        // Un-premultiply so transparent icon margins don't wash it out.
        let r = Double(pixel[0]) / 255 / alpha
        let g = Double(pixel[1]) / 255 / alpha
        let b = Double(pixel[2]) / 255 / alpha

        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        NSColor(red: min(r, 1), green: min(g, 1), blue: min(b, 1), alpha: 1)
            .usingColorSpace(.deviceRGB)?
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)

        // A 1×1 average is inherently desaturated; lift it back into colour.
        return Color(hue: Double(hue),
                     saturation: min(Double(saturation) * 2.2, 0.9),
                     brightness: max(Double(brightness), 0.55))
    }

    static func forget(_ pid: pid_t) { cache.removeValue(forKey: pid) }
}
