#if DEBUG
import AppKit
import SwiftUI

/// Draws the real panels off-screen and saves them as images, so a change can
/// be checked without touching the pointer or covering what's on screen.
///
///   DOCKY_RENDER=/some/folder .build/debug/Docky com.google.Chrome …
@MainActor
enum DebugRender {
    static let folder = ProcessInfo.processInfo.environment["DOCKY_RENDER"]
    static var isActive: Bool { folder != nil }
    /// DOCKY_ONSCREEN=1 shows the panels briefly, the only way to see glass.
    static let onscreen = ProcessInfo.processInfo.environment["DOCKY_ONSCREEN"] != nil
    static let offscreen = onscreen ? CGPoint(x: 100, y: 300) : CGPoint(x: -3_000, y: 100)

    static func run() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task {
            for id in CommandLine.arguments.dropFirst() { await render(id) }
            if !onscreen { await renderSettings() }
            exit(0)
        }
        NSApplication.shared.run()
    }

    private static func render(_ bundleID: String) async {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { print(bundleID, "not running"); return }
        let clock = ContinuousClock()
        let listed = await WindowStore.shared.refresh(pid: app.processIdentifier, capture: false)
        print("background refresh captured:",
              listed.filter { HandleTable.shared.image(for: $0.id) != nil }.count, "of", listed.count)
        let took = await clock.measure { _ = await WindowStore.shared.refresh(pid: app.processIdentifier) }
        let again = await clock.measure { _ = await WindowStore.shared.refresh(pid: app.processIdentifier) }
        let windows = await Preferences.shared.windows(for: app.processIdentifier)
        print(bundleID, "windows:", windows.count, "first:", took, "again:", again)
        for w in windows {
            print("  ", w.id, "\(Int(w.frame.width))x\(Int(w.frame.height))",
                  w.isMinimized ? "minimized" : "", w.isElsewhere ? "elsewhere" : "",
                  w.isControllable ? "controllable" : "view-only",
                  HandleTable.shared.image(for: w.id) == nil ? "NO IMAGE" : "")
        }
        guard !windows.isEmpty else { return }
        let panel = PreviewPanel()
        panel.show(app: app, windows: windows, nearIconFrame: CGRect(x: 10, y: 733, width: 52, height: 52),
                   dockFrame: CGRect(x: 6, y: 140, width: 83, height: 804))
        try? await Task.sleep(for: .milliseconds(900))
        let first = HandleTable.shared.box(for: windows[0].id).image
        save(panel.debugWindow, "\(bundleID)-panel")
        if onscreen {
            panel.debugPeek(windows[0], app: app)
            let asked = clock.now
            while !panel.debugPeekVisible, clock.now - asked < .seconds(3) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            print("peek after", clock.now - asked, "pointer over panel:",
                  panel.debugWindow!.frame.contains(NSEvent.mouseLocation))
            try? await Task.sleep(for: .milliseconds(400))
            let shot = Process()
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", folder! + "/\(bundleID)-screen.png"]
            try? shot.run(); shot.waitUntilExit()
            print("live updated:", HandleTable.shared.box(for: windows[0].id).image !== first,
                  "peek shown:", panel.debugPeekVisible)
        }
        panel.hide()
    }

    private static func renderSettings() async {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 460, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(
            rootView: PreviewsTab(prefs: .shared).frame(height: 900))
        window.setFrameOrigin(offscreen)
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(400))
        save(window, "settings")
    }

    private static func save(_ window: NSWindow?, _ name: String) {
        guard let window, let folder, let view = window.contentView else { return }
        let rep: NSBitmapImageRep
        if let image = WindowCapture.capture(CGWindowID(window.windowNumber), maxHeight: nil, retina: true) {
            rep = NSBitmapImageRep(cgImage: image)
        } else if let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            // No glass this way, but the layout is right.
            view.cacheDisplay(in: view.bounds, to: drawn)
            rep = drawn
            print(name, "drawn without the window server")
        } else { print("could not capture", name); return }
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
#endif
