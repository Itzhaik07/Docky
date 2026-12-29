import AppKit
import os

/// Keeps an auto-hiding Dock out while the pointer is on a Docky panel.
///
/// The Dock hides when WindowServer tells it the pointer has left. While a
/// panel is up, this holds back exactly those events, and only those sent to
/// the Dock, so it believes the pointer is still on the icon. No setting
/// changes and no screen space is claimed, so no window moves (see
/// `DockKeeper` for the version that did). When the last panel goes, the Dock
/// is handed the exit it missed and hides as usual. If Docky dies mid-hold the
/// tap dies with it, and the next mouse move puts everything right.
///
/// Panels call `hold` before they draw, not after: the first panel takes long
/// enough to draw that the pointer could already be off the Dock. The tap has
/// its own thread for the same reason.
///
/// Side effect: while held, the Dock's selected icon doesn't clear, so
/// `DockWatcher` reports no exit. The panels' own pointer watch dismisses them.
@MainActor
final class DockHolder {
    static let shared = DockHolder()

    private var owners: Set<ObjectIdentifier> = []
    private var tap: DockTap?
    private var zone: CGRect = .zero
    private var releasedAt: Date = .distantPast

    private init() {}

    /// Get ready before the first hover, and again if the Dock relaunches.
    func prepare() {
        guard let pid = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier,
              tap?.pid != pid else { return }
        tap?.stop()
        tap = DockTap(pid: pid)
        if tap == nil { NSLog("[Docky] couldn't watch the Dock's events; it will hide on its own") }
    }

    /// `owner`'s panel is up beside `icon`. Safe to call repeatedly.
    func hold(for owner: AnyObject, icon: CGRect, dock: CGRect) {
        #if DEBUG
        if DebugRender.isActive { return }
        #endif
        guard Self.dockAutoHides, !icon.isEmpty else { return }
        let screen = DockGap.screen(for: icon)
        prepare()
        owners.insert(ObjectIdentifier(owner))
        zone = Self.zone(dock: dock.isEmpty ? icon : dock,
                         side: DockGap.side(of: icon, on: screen.frame), screen: screen.frame)
        // Events count from the top of the primary screen, AppKit from its bottom.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        tap?.hold(zone: CGRect(x: zone.minX, y: top - zone.maxY, width: zone.width, height: zone.height))
    }

    func release(_ owner: AnyObject) {
        guard owners.remove(ObjectIdentifier(owner)) != nil, owners.isEmpty else { return }
        releasedAt = Date()
        tap?.release()
    }

    /// True when a hover the Dock has just reported is left over from a hold.
    /// Catching up, it names the old icon once more after the pointer has
    /// gone, and believing it made the closed panel flash back up.
    var hoverIsStale: Bool {
        Date().timeIntervalSince(releasedAt) < 1
            && !zone.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
    }

    /// Where the Dock should keep hearing about the pointer: its strip, out to
    /// the screen edge. Measured from the strip's thickness because the Dock
    /// may still be sliding out when a panel appears.
    nonisolated static func zone(dock: CGRect, side: DockGap.Side, screen: CGRect) -> CGRect {
        let slack: CGFloat = 12   // it floats up to 10 pt off the edge
        switch side {
        case .left:
            return CGRect(x: screen.minX, y: dock.minY, width: dock.width + slack, height: dock.height)
        case .right:
            return CGRect(x: screen.maxX - dock.width - slack, y: dock.minY,
                          width: dock.width + slack, height: dock.height)
        case .bottom:
            return CGRect(x: dock.minX, y: screen.minY, width: dock.width, height: dock.height + slack)
        }
    }

    private static var dockAutoHides: Bool {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        return CFPreferencesGetAppBooleanValue("autohide" as CFString, "com.apple.dock" as CFString, nil)
    }
}

/// The event tap on one Dock process. It passes everything through until told
/// to hold.
private final class DockTap: @unchecked Sendable {
    private struct State {
        /// Where the Dock still hears about the pointer; nil when not holding.
        var zone: CGRect?
        var missedExit: CGEvent?
    }

    let pid: pid_t
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private var port: CFMachPort!

    private static let moved = CGEventType.mouseMoved.rawValue
    /// Mouse exited: WindowServer sends it, CGEventType has no name for it.
    private static let exited: UInt32 = 9

    init?(pid: pid_t) {
        self.pid = pid
        let port = CGEvent.tapCreateForPid(
            pid: pid, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << Self.moved | 1 << Self.exited),
            callback: { _, type, event, info in
                let tap = Unmanaged<DockTap>.fromOpaque(info!).takeUnretainedValue()
                return tap.swallows(type, event) ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let port else { return nil }
        self.port = port
        // The thread keeps `self` alive for as long as the callback can run.
        let thread = Thread { [self] in
            CFRunLoopAddSource(CFRunLoopGetCurrent(),
                               CFMachPortCreateRunLoopSource(nil, self.port, 0), .commonModes)
            while CFMachPortIsValid(self.port) {
                CFRunLoopRunInMode(.defaultMode, 60, false)
            }
        }
        thread.name = "Docky Dock tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() { CFMachPortInvalidate(port) }

    func hold(zone: CGRect) {
        state.withLockUnchecked { $0.zone = zone }
    }

    func release() {
        let exit = state.withLockUnchecked { state in
            defer { state = State() }
            return state.missedExit
        }
        exit?.postToPid(pid)
    }

    private func swallows(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout {
            CGEvent.tapEnable(tap: port, enable: true)
            return false
        }
        guard type.rawValue == Self.moved || type.rawValue == Self.exited else { return false }
        return state.withLockUnchecked { state in
            guard let zone = state.zone else { return false }
            if zone.contains(event.location) {
                state.missedExit = nil
                return false
            }
            if type.rawValue == Self.exited { state.missedExit = event.copy() }
            return true
        }
    }
}
