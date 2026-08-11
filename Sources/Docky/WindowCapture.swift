import AppKit
import ApplicationServices

/// Stage-0 window enumeration and thumbnail capture.
///
/// Deliberately the simple version: `kAXWindowsAttribute` only, captured
/// synchronously on demand. Known limitation, accepted for the spike:
/// `kAXWindowsAttribute` is *incomplete for some Electron apps* (verified —
/// it can report 1 of 3 real windows). The full window-store stage adds the
/// off-hot-path brute-force sweep that closes that gap; it must never come
/// back onto the hover path, which is what makes DockDoor pay ~90–150 ms
/// per hover.
enum WindowCapture {

    struct CapturedWindow: Identifiable {
        let id: CGWindowID
        let title: String
        let image: CGImage?
        let axElement: AXUIElement
    }

    /// Enumerate and capture up to `limit` windows of `app`, synchronously.
    @MainActor
    static func windows(of app: NSRunningApplication, limit: Int = 8) -> [CapturedWindow] {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        // Hostile apps cost us a missed preview, not a stall.
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
            let axWindows = windowsRef as? [AXUIElement]
        else { return [] }

        var result: [CapturedWindow] = []
        for axWindow in axWindows.prefix(limit) {
            // AX window → CGWindowID via the private bridge.
            var windowID = CGWindowID(0)
            guard _AXUIElementGetWindow(axWindow, &windowID) == .success, windowID != 0
            else { continue }

            // Skip tiny windows (palettes, hidden helpers).
            var sizeRef: CFTypeRef?
            var size = CGSize.zero
            if AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let sizeValue = sizeRef {
                AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
            }
            if size.width < 100 || size.height < 100 { continue }

            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef)
            let title = (titleRef as? String) ?? ""

            result.append(CapturedWindow(
                id: windowID,
                title: title,
                image: capture(windowID),
                axElement: axWindow))
        }
        return result
    }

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

    /// Raise a window and give it key focus, across Spaces if needed.
    ///
    /// The SLPS sequence (vendored, from DockDoor/alt-tab-macos): make the
    /// owning process frontmost scoped to this window, then post a synthetic
    /// key-window event record so WindowServer actually transfers key status.
    @MainActor
    static func focus(_ window: CapturedWindow, app: NSRunningApplication) {
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(app.processIdentifier, &psn) == noErr else { return }
        _ = _SLPSSetFrontProcessWithOptions(&psn, window.id, SLPSMode.userGenerated.rawValue)

        // Synthetic event record: type 8 (key window), targeting the window id.
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x08] = 0x01
        bytes[0x3a] = 0x10
        var windowID = UInt32(window.id)
        withUnsafeBytes(of: &windowID) { widBytes in
            for i in 0..<4 { bytes[0x3c + i] = widBytes[i] }
        }
        bytes.withUnsafeMutableBufferPointer { buffer in
            _ = SLPSPostEventRecordTo(&psn, buffer.baseAddress!)
        }

        _ = AXUIElementPerformAction(window.axElement, kAXRaiseAction as CFString)
    }
}
