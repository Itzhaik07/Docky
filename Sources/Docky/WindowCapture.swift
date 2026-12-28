import AppKit
import ApplicationServices

/// Thumbnail capture primitive. Enumeration lives in WindowStore; actions in
/// WindowActions.
enum WindowCapture {

    /// Capture one window via the private WindowServer path.
    ///
    /// `CGSHWCaptureWindowList` rather than ScreenCaptureKit because it also
    /// captures minimised and other-Space windows, which SCK cannot see —
    /// the same reason DockDoor uses it. Needs Screen Recording permission;
    /// without it the array comes back empty and we show a placeholder.
    /// - Parameter maxHeight: downsample to at most this many pixels tall.
    ///   A retina window is ~3000x2000 — roughly 24 MB — and keeping that to
    ///   render a 140pt card is why naive implementations of this app eat
    ///   hundreds of megabytes. The default covers the largest thumbnail the
    ///   size slider allows (280pt at 2x), so big cards stay sharp.
    ///   Pass nil for full resolution (Peek does).
    static func capture(_ windowID: CGWindowID, maxHeight: CGFloat? = 600,
                        retina: Bool = false) -> CGImage? {
        var id = UInt32(windowID)
        let options: CGSWindowCaptureOptions = [
            .ignoreGlobalClipShape, retina ? .bestResolution : .nominalResolution]
        guard let array = CGSHWCaptureWindowList(CGSMainConnectionID(), &id, 1, options),
              CFArrayGetCount(array) > 0
        else { return nil }
        let full = unsafeDowncast(CFArrayGetValueAtIndex(array, 0).map {
            Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue()
        }!, to: CGImage.self)

        guard let maxHeight, CGFloat(full.height) > maxHeight else { return full }
        return downsample(full, to: maxHeight)
    }

    private static func downsample(_ image: CGImage, to maxHeight: CGFloat) -> CGImage {
        let scale = maxHeight / CGFloat(image.height)
        let width = Int((CGFloat(image.width) * scale).rounded())
        let height = Int(maxHeight.rounded())
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return image }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}
