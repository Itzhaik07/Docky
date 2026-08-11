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
    static func capture(_ windowID: CGWindowID) -> CGImage? {
        var id = UInt32(windowID)
        let options: CGSWindowCaptureOptions = [.ignoreGlobalClipShape, .nominalResolution]
        guard let array = CGSHWCaptureWindowList(CGSMainConnectionID(), &id, 1, options),
              CFArrayGetCount(array) > 0
        else { return nil }
        return unsafeDowncast(CFArrayGetValueAtIndex(array, 0).map {
            Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue()
        }!, to: CGImage.self)
    }
}
