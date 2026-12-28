import AppKit
import SwiftUI

/// The floating preview strip that appears above a hovered Dock icon.
///
/// A non-activating panel: it must never steal focus from whatever the user
/// is doing — hovering the Dock is a glance, not a context switch. Clicks
/// inside it act without the panel ever becoming the active app.
/// Hosting view that forwards scroll-wheel events, so scrolling over the
/// panel steps through windows. (With Scrolly installed, that scroll clicks.)
final class ScrollingHostingView<Content: View>: NSHostingView<Content> {
    var onScrollStep: ((Int) -> Void)?
    var onMiddleClick: (() -> Void)?
    private var accumulated: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        // Accumulate so a trackpad's fine-grained deltas don't fly through
        // the list; one step per ~40 points of travel.
        accumulated += event.scrollingDeltaY + event.scrollingDeltaX
        while abs(accumulated) >= 40 {
            let direction = accumulated > 0 ? -1 : 1
            accumulated -= accumulated > 0 ? 40 : -40
            onScrollStep?(direction)
        }
    }

    override func otherMouseDown(with event: NSEvent) {}

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { onMiddleClick?() }
    }
}

@MainActor
final class PreviewPanel {

    private var panel: NSPanel?
    private var hosting: ScrollingHostingView<PreviewStrip>?
    private var shownPID: pid_t = 0
    private var iconFrame: CGRect = .zero
    private var shownWindows: [WindowSnapshot] = []
    private var shownApp: NSRunningApplication?
    private var shownDockFrame: CGRect = .zero

    /// Scrolling over the panel walks a highlight through the windows. It
    /// deliberately does NOT focus as it goes — raising a window per scroll
    /// notch would yank focus around while you are merely browsing. Click, or
    /// scroll to a card and click it, to commit.
    private var scrollSelection = -1

    /// Focus the nth window shown, for the modifier+1-9 shortcut the cards'
    /// number badges advertise.
    func pick(_ number: Int) {
        let index = number - 1
        guard shownWindows.indices.contains(index), let app = shownApp else { return }
        DockKeeper.shared.restoreBeforeActivating()
        WindowActions.focus(shownWindows[index].id, app: app)
        if Preferences.shared.clickRaisesApp { app.activate() }
        Feedback.shared.commit()
        hide()
    }

    private func stepSelection(_ direction: Int) {
        guard !shownWindows.isEmpty else { return }
        let count = shownWindows.count
        let start = scrollSelection < 0 ? 0 : scrollSelection + direction
        scrollSelection = ((start % count) + count) % count
        Feedback.shared.step()
        // Re-render with the new highlight; no focus change.
        if let app = shownApp {
            show(app: app, windows: shownWindows,
                 nearIconFrame: iconFrame, dockFrame: shownDockFrame)
        }
    }
    private var dismissTimer: Timer?
    private var pointerMisses = 0

    /// Origin held steady while a panel stays up for one app. Recomputing it
    /// on every content change made the panel shift and shrink out from under
    /// the pointer — so minimizing a window dismissed the panel you were
    /// still using.
    private var anchoredOrigin: CGPoint?

    private let peek = PeekWindow()
    private var peekTimer: Timer?
    private var peekCandidate: CGWindowID = 0
    private var lastHoveredCard: CGWindowID = 0
    /// The card under the pointer right now, 0 when between cards.
    private var hoveredCard: CGWindowID = 0
    private var liveTask: Task<Void, Never>?
    private var menuObserver: Any?

    /// Suppresses dismissal briefly after an in-panel action, so the resize
    /// that follows can't be read as "the pointer left".
    private var interactionGraceUntil: Date = .distantPast

    /// True for a panel summoned by keyboard rather than by hovering.
    ///
    /// Such a panel must NOT be dismissed by the pointer-outside poll: the
    /// pointer is wherever the user left it, typically nowhere near the
    /// panel, so polling would hide it within a few ticks and the feature
    /// would appear not to work at all. It dismisses on a click outside, on
    /// the next Dock hover, or once the pointer has entered it and left again.
    private var keyboardInvoked = false
    private var pointerHasEntered = false
    private var outsideClickMonitor: Any?

    /// Call when the user acts inside the panel.
    private func noteInteraction() {
        interactionGraceUntil = Date().addingTimeInterval(1.0)
        pointerMisses = 0
    }

    /// Fired when the pointer-poll dismisses the panel, so the owner can
    /// invalidate any in-flight refresh that would otherwise resurrect it.
    var onAutoDismiss: (() -> Void)?

    /// Fired whenever this panel appears or disappears, so the owner can
    /// reconcile global state (currently the Dock auto-hide suppression).
    var onVisibilityChange: (() -> Void)?

    #if DEBUG
    var debugWindow: NSWindow? { panel }
    var debugPeekVisible: Bool { peek.isVisible }
    func debugPeek(_ window: WindowSnapshot, app: NSRunningApplication) {
        interactionGraceUntil = .distantFuture
        peek.show(window, title: window.title, blurred: false,
                  avoiding: panel?.frame ?? .zero, on: NSScreen.main ?? NSScreen.screens[0])
    }
    #endif

    var isVisible: Bool { panel?.isVisible ?? false }

    /// Which screen edge the Dock hugs, inferred from the icon frame — the
    /// icon's nearest edge *is* the Dock's side. Shared by layout and
    /// positioning so they can't disagree.
    enum DockSide { case left, right, bottom }

    private func dockSide(of iconFrame: CGRect, on screen: NSScreen) -> DockSide {
        let frame = screen.frame
        let distLeft = iconFrame.minX - frame.minX
        let distRight = frame.maxX - iconFrame.maxX
        let distBottom = iconFrame.minY - frame.minY
        if distLeft <= distRight && distLeft <= distBottom { return .left }
        if distRight <= distLeft && distRight <= distBottom { return .right }
        return .bottom
    }

    /// Show the panel centred on the pointer's screen, for the keyboard route
    /// where there is no Dock icon to anchor to.
    func showCentered(app: NSRunningApplication, windows: [WindowSnapshot]) {
        keyboardInvoked = true
        pointerHasEntered = false
        installOutsideClickMonitor()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        // Placement is computed directly (see centeredOrigin) rather than
        // routed through the Dock-relative logic: handing that a zero-size
        // anchor at screen centre made it take the "bottom Dock" branch and
        // stack the panel UPWARD from the middle, so a tall one climbed into
        // the menu bar and, on a notched Mac, behind the notch.
        show(app: app, windows: windows,
             nearIconFrame: CGRect(x: screen.frame.midX, y: screen.frame.midY,
                                   width: 0, height: 0),
             dockFrame: .zero, summonedByKeyboard: true)
    }

    func show(app: NSRunningApplication, windows: [WindowSnapshot],
              nearIconFrame iconFrame: CGRect, dockFrame: CGRect = .zero,
              summonedByKeyboard: Bool = false) {
        let sameApp = shownPID == app.processIdentifier && (panel?.isVisible ?? false)
        if !sameApp { scrollSelection = -1 }
        // A hover re-using the panel makes it hover-owned again: clear the
        // keyboard-summoned exemption, or the pointer poll stays disabled and
        // the panel never dismisses on its own again.
        if !summonedByKeyboard {
            keyboardInvoked = false
            pointerHasEntered = false
            if let monitor = outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
                outsideClickMonitor = nil
            }
        }
        shownPID = app.processIdentifier

        let screen = NSScreen.screens.first { $0.frame.intersects(iconFrame) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let side = dockSide(of: iconFrame, on: screen)

        // Layout: match the Dock unless overridden. A side Dock gets a
        // vertical stack running parallel to it; a bottom Dock gets a row.
        let vertical: Bool
        switch Preferences.shared.layout(for: app) {
        case "vertical": vertical = true
        case "horizontal": vertical = false
        default: vertical = (side != .bottom)
        }

        // Cap the strip to the screen and scroll past the cap, so an app
        // with 15 windows doesn't build a panel taller than the display.
        let thumb = Preferences.shared.thumbnailSize
        let visible = screen.visibleFrame
        // Cards are ~1.6x as wide as tall, so the horizontal estimate must
        // use width per card, not height — the old shared formula massively
        // under-estimated a row and let wide panels run off the screen.
        let perCard = vertical ? (thumb + 44) : (thumb * 1.6 + 10)
        let estimated = CGFloat(windows.count) * perCard + 60
        // Centred panels must fit the safe area (notch excluded), not merely
        // the visible frame, or a tall one is clamped back under the notch.
        let insets = screen.safeAreaInsets
        let safeHeight = visible.height - insets.top - insets.bottom
        let axisRoom = (vertical ? (summonedByKeyboard ? safeHeight : visible.height)
                                 : visible.width) - 60
        let scrollCap: CGFloat? = estimated > axisRoom ? axisRoom : nil

        let content = PreviewStrip(
            appName: app.localizedName ?? "",
            thumbHeight: thumb,
            vertical: vertical,
            scrollCap: scrollCap,
            appIcon: app.icon,
            windows: windows,
            blurred: Preferences.shared.isBlurred(app),
            tint: AppTint.color(for: app),
            showTitles: Preferences.shared.showTitles,
            showNumbers: Preferences.shared.showNumbers,
            opacity: Preferences.shared.panelOpacity,
            radius: Preferences.shared.cornerRadius,
            highlighted: scrollSelection >= 0 && scrollSelection < windows.count
                ? windows[scrollSelection].id : nil,
            thumbnail: { HandleTable.shared.box(for: $0) },
            onCardHover: { [weak self] id, hovering in
                self?.cardHover(id, hovering: hovering, app: app, windows: windows)
            },
            onQuit: { [weak self] in
                DockKeeper.shared.restoreBeforeActivating()
                app.terminate(); self?.hide()
            },
            onHide: { [weak self] in
                DockKeeper.shared.restoreBeforeActivating()
                app.hide(); self?.hide()
            },
            onNewWindow: { [weak self] in
                DockKeeper.shared.restoreBeforeActivating()
                // The universal "new window" gesture: reactivate the app and
                // send Cmd-N to it. Works for anything with a File > New.
                app.activate()
                WindowActions.sendNewWindow(to: app)
                self?.hide()
            },
            onSelect: { [weak self] id in
                // Let the Dock resume auto-hiding BEFORE the app comes
                // forward, or it lays out for the Dock-occupied screen and
                // keeps that size afterwards.
                DockKeeper.shared.restoreBeforeActivating()
                // Option-click opens a NEW window of the app instead of
                // focusing the one you clicked.
                if NSEvent.modifierFlags.contains(.option) {
                    app.activate()
                    WindowActions.sendNewWindow(to: app)
                } else {
                    WindowActions.focus(id, app: app)
                    if Preferences.shared.clickRaisesApp { app.activate() }
                }
                self?.hide()
            },
            onClose: { [weak self] id in
                self?.noteInteraction()
                Feedback.shared.commit()
                WindowActions.close(id)
                // The AX close lands asynchronously in the target app;
                // refresh shortly after so the card disappears.
                self?.refreshSoon(app: app, iconFrame: iconFrame)
            },
            onMinimize: { [weak self] id in
                self?.noteInteraction()
                Feedback.shared.commit()
                WindowActions.minimize(id)
                self?.refreshSoon(app: app, iconFrame: iconFrame)
            },
            onMenu: { [weak self] action, window in
                self?.perform(action, on: window, app: app)
            })

        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
            hosting?.rootView = content
        } else {
            let hosting = ScrollingHostingView(rootView: content)
            panel = NSPanel(
                contentRect: .zero,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            panel.contentView = hosting
            panel.isFloatingPanel = true
            panel.level = .statusBar
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            self.panel = panel
            self.hosting = hosting
        }

        hosting?.onMiddleClick = { [weak self] in
            guard let self, self.hoveredCard != 0 else { return }
            self.noteInteraction()
            Feedback.shared.commit()
            WindowActions.close(self.hoveredCard)
            self.refreshSoon(app: app, iconFrame: iconFrame)
        }
        hosting?.onScrollStep = { [weak self] direction in
            self?.stepSelection(direction)
        }

        let size = hosting?.fittingSize ?? panel.contentView?.fittingSize ?? .zero
        let wasVisible = panel.isVisible

        // Keep the anchor while the same app's panel stays up; only recompute
        // for a new app, a fresh appearance, or when the old anchor would put
        // the panel off-screen.
        var origin: CGPoint
        if summonedByKeyboard {
            origin = centeredOrigin(size: size, on: screen)
            anchoredOrigin = origin
        } else if wasVisible, sameApp, let anchored = anchoredOrigin,
                  screen.visibleFrame.contains(CGRect(origin: anchored, size: size).insetBy(dx: 4, dy: 4)) {
            origin = anchored
        } else {
            origin = position(size: size, iconFrame: iconFrame,
                              dockFrame: dockFrame.isEmpty ? shownDockFrame : dockFrame,
                              side: side, on: screen, title: app.localizedName ?? "")
            anchoredOrigin = origin
        }
        #if DEBUG
        if DebugRender.isActive { 
            interactionGraceUntil = .distantFuture
            if !DebugRender.onscreen { origin = DebugRender.offscreen }
            print("panel at", CGRect(origin: origin, size: size))
        }
        #endif
        panel.setFrame(CGRect(origin: origin, size: size), display: true)

        // Bloom: fade the panel in on first appearance, honouring the
        // system's Reduce Motion setting.
        let animate = Preferences.shared.animatePanel
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasVisible && animate {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }

        // A peeked window that has just disappeared from the strip (closed
        // from under us) must not keep showing a stale capture.
        if peek.shownWindowID != 0,
           !windows.contains(where: { $0.id == peek.shownWindowID }) {
            peek.hide()
        }
        HandleTable.shared.releaseBoxes(except: windows.map(\.id))
        self.shownWindows = windows
        self.shownApp = app
        if !dockFrame.isEmpty { self.shownDockFrame = dockFrame }
        self.iconFrame = iconFrame
        DockKeeper.shared.keepRevealed()
        onVisibilityChange?()
        startDismissWatch()
        startLiveUpdates()
    }

    // MARK: - Live thumbnails

    /// Recapture the visible windows for as long as the panel is up.
    ///
    /// Plain repeated captures rather than ScreenCaptureKit streams: a stream
    /// per window costs far more in WindowServer than it saves here, and lights
    /// the screen-recording indicator. The pause scales with how long a round
    /// took, so a busy GPU gets fewer frames instead of a backlog.
    private func startLiveUpdates() {
        guard liveTask == nil, Preferences.shared.livePreviews,
              CGPreflightScreenCaptureAccess() else { return }
        liveTask = Task { [weak self] in
            var pause: Duration = .milliseconds(200)
            while !Task.isCancelled {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, let self, self.isVisible else { return }
                guard Preferences.shared.livePreviews,
                      let app = self.shownApp, !Preferences.shared.isBlurred(app) else {
                    pause = .seconds(1)
                    continue
                }
                let ids = self.shownWindows
                    .filter { !$0.isMinimized && !$0.isElsewhere }.prefix(10).map(\.id)
                let started = ContinuousClock.now
                await WindowStore.captureThumbnails(
                    ids, maxHeight: Preferences.shared.thumbnailSize * 2)
                let floor: Duration = ProcessInfo.processInfo.isLowPowerModeEnabled
                    ? .seconds(1) : .milliseconds(150)
                pause = max(floor, (ContinuousClock.now - started) * 3)
            }
        }
    }

    // MARK: - Card menu

    private func perform(_ action: CardAction, on window: WindowSnapshot,
                         app: NSRunningApplication) {
        Feedback.shared.commit()
        switch action {
        case .fill, .left, .right:
            // Give the Dock its space back first, or the window is fitted
            // around a Dock that is about to slide away.
            DockKeeper.shared.restoreBeforeActivating()
            hide()
            Task {
                try? await Task.sleep(for: .milliseconds(120))
                WindowActions.arrange(window, action == .fill ? .fill
                                      : action == .left ? .left : .right)
                WindowActions.focus(window.id, app: app)
            }
        case .fullScreen:
            DockKeeper.shared.restoreBeforeActivating()
            WindowActions.focus(window.id, app: app)
            WindowActions.toggleFullScreen(window.id)
            hide()
        case .minimize:
            noteInteraction()
            WindowActions.minimize(window.id)
            refreshSoon(app: app, iconFrame: iconFrame)
        case .close:
            noteInteraction()
            WindowActions.close(window.id)
            refreshSoon(app: app, iconFrame: iconFrame)
        case .closeOthers:
            noteInteraction()
            for other in shownWindows where other.id != window.id {
                WindowActions.close(other.id)
            }
            refreshSoon(app: app, iconFrame: iconFrame)
        }
    }

    /// The Dock reliably tells us when the pointer moves between icons, but
    /// not always when it leaves the Dock altogether — so a shown panel can
    /// outlive the hover that caused it. While visible (and only then), poll
    /// the pointer: outside both the panel and the icon for two consecutive
    /// ticks (~300 ms) means the user has moved on.
    /// The grace period used when the Dock itself reports the pointer leaving,
    /// so both dismissal paths honour the user's Hide delay setting.
    var hideDelay: TimeInterval { Preferences.shared.hideDelay }

    /// Dismiss a keyboard-summoned panel when the user clicks elsewhere.
    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    private func startDismissWatch() {
        pointerMisses = 0
        if menuObserver == nil {
            // Closing a card's menu leaves the pointer wherever the menu was.
            menuObserver = NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteInteraction() }
            }
        }
        guard dismissTimer == nil else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPointer() }
        }
    }

    /// Lets the owner leave a panel up while the pointer is on its way to it.
    var pointerIsNear: Bool {
        guard let panel, panel.isVisible else { return false }
        return DockLabel.pointerIsNear(icon: iconFrame, panel: panel.frame)
    }

    private func checkPointer() {
        guard let panel, panel.isVisible else { return }
        guard Date() >= interactionGraceUntil else { pointerMisses = 0; return }
        let mouse = NSEvent.mouseLocation
        // A keyboard-summoned panel only becomes pointer-dismissable once the
        // pointer has actually visited it. Otherwise it would vanish a few
        // ticks after appearing, because the pointer never went near it.
        if keyboardInvoked, !pointerHasEntered {
            if panel.frame.insetBy(dx: -8, dy: -8).contains(mouse) {
                pointerHasEntered = true
            }
            pointerMisses = 0
            return
        }
        if pointerIsNear {
            pointerMisses = 0
        } else {
            pointerMisses += 1
            let needed = max(1, Int((Preferences.shared.hideDelay / 0.15).rounded()))
            if pointerMisses >= needed {
                hide()
                onAutoDismiss?()
            }
        }
    }

    /// Update contents in place if the panel is still showing the same app.
    func update(app: NSRunningApplication, windows: [WindowSnapshot],
                nearIconFrame iconFrame: CGRect) {
        guard isVisible, shownPID == app.processIdentifier else { return }
        if windows.isEmpty {
            hide()
        } else {
            show(app: app, windows: windows, nearIconFrame: iconFrame)
        }
    }

    func hide() {
        let wasVisible = panel?.isVisible ?? false
        keyboardInvoked = false
        pointerHasEntered = false
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        lastHoveredCard = 0
        hoveredCard = 0
        liveTask?.cancel()
        liveTask = nil
        if let observer = menuObserver {
            NotificationCenter.default.removeObserver(observer)
            menuObserver = nil
        }
        peekTimer?.invalidate()
        peekTimer = nil
        peekCandidate = 0
        peek.hide()
        panel?.orderOut(nil)
        HandleTable.shared.releaseBoxes()
        shownPID = 0
        anchoredOrigin = nil
        interactionGraceUntil = .distantPast
        scrollSelection = 0
        if wasVisible { onVisibilityChange?() }
        dismissTimer?.invalidate()
        dismissTimer = nil
        pointerMisses = 0
    }

    /// Dwell on a card → peek. Leaving any card cancels immediately, so the
    /// peek only ever appears for the thing you're actually looking at.
    private func cardHover(_ id: CGWindowID, hovering: Bool,
                           app: NSRunningApplication, windows: [WindowSnapshot]) {
        // Entering the next card can be reported before leaving the last one;
        // that late exit must not cancel the new card's peek.
        if !hovering, hoveredCard != id { return }
        peekTimer?.invalidate()
        peekTimer = nil

        // A soft tick as the pointer crosses onto a card.
        if hovering, id != lastHoveredCard {
            lastHoveredCard = id
            Feedback.shared.glide()
        }

        if hovering { hoveredCard = id } else if hoveredCard == id { hoveredCard = 0 }

        guard hovering, Preferences.shared.peekEnabled else {
            // A short grace: crossing the gap to the next card should slide
            // the peek over to it, not blink it off and on.
            if !hovering, peek.isVisible {
                peekTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if self?.hoveredCard == 0 { self?.peek.hide() }
                    }
                }
            } else if !hovering {
                // Drops a capture still in flight for the card just left.
                peek.hide()
            }
            return
        }
        if peek.isVisible, peek.shownWindowID == id { return }
        peekCandidate = id
        // Once peeking, the next card needs no second wait.
        let delay = peek.isVisible ? 0.05 : Preferences.shared.peekDelay
        peekTimer = Timer.scheduledTimer(
            withTimeInterval: delay, repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.peekCandidate == id,
                      let panel = self.panel, panel.isVisible,
                      let window = windows.first(where: { $0.id == id }),
                      let screen = NSScreen.screens.first(where: {
                          $0.frame.intersects(panel.frame)
                      }) ?? NSScreen.main
                else { return }
                self.peek.show(window,
                               title: window.title,
                               blurred: Preferences.shared.isBlurred(app),
                               avoiding: panel.frame,
                               on: screen)
                Feedback.shared.step()
            }
        }
    }

    private func refreshSoon(app: NSRunningApplication, iconFrame: CGRect) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            _ = await WindowStore.shared.refresh(pid: app.processIdentifier)
            let windows = await Preferences.shared.windows(for: app.processIdentifier)
            self.update(app: app, windows: windows, nearIconFrame: iconFrame)
        }
    }

    /// Genuinely centred placement, for the keyboard route.
    ///
    /// Uses `visibleFrame` (menu bar excluded) further inset by the screen's
    /// safe-area insets, which is what carves out the notch on a MacBook Pro.
    /// `visibleFrame` alone is not enough: a panel taller than the remaining
    /// space still clamps to the top edge and slides under the notch, so the
    /// height is capped to the safe region before centring.
    private func centeredOrigin(size: CGSize, on screen: NSScreen) -> CGPoint {
        var safe = screen.visibleFrame
        let insets = screen.safeAreaInsets
        safe = CGRect(x: safe.minX + insets.left,
                      y: safe.minY + insets.bottom,
                      width: safe.width - insets.left - insets.right,
                      height: safe.height - insets.top - insets.bottom)

        let width = min(size.width, safe.width - 16)
        let height = min(size.height, safe.height - 16)
        return CGPoint(x: safe.midX - width / 2,
                       y: safe.midY - height / 2)
    }

    /// Place the strip adjacent to the icon, clear of the Dock, clamped to
    /// the visible frame (which macOS already defines as "not under the
    /// Dock" — the second line of defense).
    private func position(size: CGSize, iconFrame: CGRect, dockFrame: CGRect,
                          side: DockSide, on screen: NSScreen, title: String) -> CGPoint {
        let visible = screen.visibleFrame
        // Past the Dock's own name label, which appears right beside the icon.
        let gap = DockLabel.clearance(for: title, besideSideDock: side != .bottom)

        // Clear the whole Dock, not just the icon. With auto-hide the Dock
        // may still be sliding out when we place the panel, so the icon sits
        // where the Dock *currently* is rather than where it will settle —
        // position against the icon alone and the panel lands on top of the
        // Dock's final resting place. The Dock's own frame gives us the
        // strip's true extent; project it to its settled screen edge, since
        // that too can be mid-animation.
        var exclusion = iconFrame
        if !dockFrame.isEmpty { exclusion = exclusion.union(dockFrame) }

        var origin: CGPoint
        switch side {
        case .left:
            let settledEdge = max(exclusion.maxX, screen.frame.minX + exclusion.width)
            origin = CGPoint(x: settledEdge + gap,
                             y: iconFrame.midY - size.height / 2)
        case .right:
            let settledEdge = min(exclusion.minX, screen.frame.maxX - exclusion.width)
            origin = CGPoint(x: settledEdge - gap - size.width,
                             y: iconFrame.midY - size.height / 2)
        case .bottom:
            let settledEdge = max(exclusion.maxY, screen.frame.minY + exclusion.height)
            origin = CGPoint(x: iconFrame.midX - size.width / 2,
                             y: settledEdge + gap)
        }

        origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - size.width - 8))
        origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - size.height - 8))

        // Last line of defence: if the result still overlaps the Dock (a
        // clamp against a small screen can push it back), shove it clear.
        var placed = CGRect(origin: origin, size: size)
        if !dockFrame.isEmpty && placed.intersects(exclusion.insetBy(dx: -4, dy: -4)) {
            switch side {
            case .left:   placed.origin.x = exclusion.maxX + gap
            case .right:  placed.origin.x = exclusion.minX - gap - size.width
            case .bottom: placed.origin.y = exclusion.maxY + gap
            }
        }
        return placed.origin
    }
}

// MARK: - SwiftUI content

struct PreviewStrip: View {
    let appName: String
    let thumbHeight: CGFloat
    let vertical: Bool
    let scrollCap: CGFloat?
    let appIcon: NSImage?
    let windows: [WindowSnapshot]
    let blurred: Bool
    let tint: Color
    let showTitles: Bool
    let showNumbers: Bool
    let opacity: Double
    let radius: CGFloat
    let highlighted: CGWindowID?
    let thumbnail: (CGWindowID) -> ThumbnailBox
    let onCardHover: (CGWindowID, Bool) -> Void
    let onQuit: () -> Void
    let onHide: () -> Void
    let onNewWindow: () -> Void
    let onSelect: (CGWindowID) -> Void
    let onClose: (CGWindowID) -> Void
    let onMinimize: (CGWindowID) -> Void
    let onMenu: (CardAction, WindowSnapshot) -> Void
    @State private var headerHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let appIcon {
                    Image(nsImage: appIcon)
                        .resizable()
                        .frame(width: 18, height: 18)
                }
                Text(appName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                if blurred {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if headerHovered {
                    headerButton("plus.rectangle.on.rectangle", "New window", onNewWindow)
                    headerButton("eye.slash", "Hide", onHide)
                    headerButton("power", "Quit", onQuit)
                }
            }
            .padding(.horizontal, 4)
            .onHover { headerHovered = $0 }

            cardArea
        }
        .padding(10)
        .panelSurface(radius: radius, opacity: opacity)
        .fixedSize()
    }

    private func headerButton(_ symbol: String, _ help: String,
                              _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private var cardArea: some View {
        if let cap = scrollCap {
            ScrollView(vertical ? .vertical : .horizontal, showsIndicators: false) {
                cards
            }
            .frame(width: vertical ? nil : cap, height: vertical ? cap : nil)
        } else {
            cards
        }
    }

    private func numberFor(_ window: WindowSnapshot) -> Int? {
        guard showNumbers, let index = windows.firstIndex(where: { $0.id == window.id }),
              index < 9 else { return nil }
        return index + 1
    }

    @ViewBuilder
    private var cards: some View {
        if vertical {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(windows) { window in card(window) }
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                ForEach(windows) { window in card(window) }
            }
        }
    }

    private func card(_ window: WindowSnapshot) -> some View {
        WindowCard(
            number: numberFor(window),
            window: window,
            thumbnail: thumbnail(window.id),
            thumbHeight: thumbHeight,
            blurred: blurred,
            tint: tint,
            showTitle: showTitles,
            highlighted: highlighted == window.id,
            onHover: onCardHover,
            onSelect: onSelect,
            onClose: onClose,
            onMinimize: onMinimize)
        .contextMenu { menu(for: window) }
    }

    @ViewBuilder
    private func menu(for window: WindowSnapshot) -> some View {
        Button("Switch To") { onSelect(window.id) }
        if window.isControllable {
            if !window.isElsewhere {
                Divider()
                Button("Fill Screen") { onMenu(.fill, window) }
                Button("Left Half") { onMenu(.left, window) }
                Button("Right Half") { onMenu(.right, window) }
            }
            Button("Toggle Full Screen") { onMenu(.fullScreen, window) }
            Divider()
            Button(window.isMinimized ? "Restore" : "Minimize") { onMenu(.minimize, window) }
            Button("Close") { onMenu(.close, window) }
        }
        if windows.count > 1 {
            Button("Close Other Windows") { onMenu(.closeOthers, window) }
        }
    }
}

enum CardAction { case fill, left, right, fullScreen, minimize, close, closeOthers }

private struct WindowCard: View {
    let number: Int?
    let window: WindowSnapshot
    let thumbnail: ThumbnailBox
    let thumbHeight: CGFloat
    let blurred: Bool
    let tint: Color
    let showTitle: Bool
    let highlighted: Bool
    let onHover: (CGWindowID, Bool) -> Void
    let onSelect: (CGWindowID) -> Void
    let onClose: (CGWindowID) -> Void
    let onMinimize: (CGWindowID) -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let image = thumbnail.image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .blur(radius: blurred ? 18 : 0)
                            .overlay {
                                if blurred {
                                    Image(systemName: "eye.slash.fill")
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                            }
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(.quaternary)
                            .frame(width: 160, height: 100)
                            .overlay(Image(systemName: "macwindow").foregroundStyle(.tertiary))
                    }
                }
                .frame(maxWidth: thumbHeight * 1.6, maxHeight: thumbHeight)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .opacity(window.isMinimized ? 0.55 : 1.0)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(hovering || highlighted ? tint : .clear,
                                      lineWidth: highlighted ? 3 : 2))

                // Traffic lights, shown on hover. They coexist with the
                // minimized state — DockDoor replaces them with a status
                // label, which costs you the controls exactly when you
                // want to act on the window (their issue #1471).
                if hovering, window.isControllable {
                    HStack(spacing: 5) {
                        TrafficDot(color: .red, symbol: "xmark") { onClose(window.id) }
                        TrafficDot(color: .yellow, symbol: "minus") { onMinimize(window.id) }
                    }
                    .padding(5)
                }

                if let number {
                    Text("\(number)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(.black.opacity(0.55)))
                        .padding(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: .bottomLeading)
                }

                if window.isElsewhere {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 18)
                        .background(Capsule().fill(.black.opacity(0.55)))
                        .padding(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: .topTrailing)
                        .help("On another desktop")
                }

                if window.isMinimized {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Image(systemName: "arrow.down.right.square.fill")
                                .foregroundStyle(.yellow)
                                .padding(4)
                        }
                    }
                }
            }

            if showTitle, !window.title.isEmpty {
                Text(window.title)
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: thumbHeight * 1.6)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onHover { value in
            hovering = value
            onHover(window.id, value)
        }
        .onTapGesture { onSelect(window.id) }
    }
}

private struct TrafficDot: View {
    let color: Color
    let symbol: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(color).frame(width: 14, height: 14)
                if hovering {
                    Image(systemName: symbol)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.black.opacity(0.6))
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
