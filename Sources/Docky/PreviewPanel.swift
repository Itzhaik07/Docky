import AppKit
import SwiftUI

/// The floating preview strip that appears above a hovered Dock icon.
///
/// A non-activating panel: it must never steal focus from whatever the user
/// is doing — hovering the Dock is a glance, not a context switch. Clicks
/// inside it act without the panel ever becoming the active app.
@MainActor
final class PreviewPanel {

    private var panel: NSPanel?
    private var hosting: NSHostingView<PreviewStrip>?
    private var shownPID: pid_t = 0
    private var iconFrame: CGRect = .zero
    private var dismissTimer: Timer?
    private var pointerMisses = 0

    /// Fired when the pointer-poll dismisses the panel, so the owner can
    /// invalidate any in-flight refresh that would otherwise resurrect it.
    var onAutoDismiss: (() -> Void)?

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

    func show(app: NSRunningApplication, windows: [WindowSnapshot],
              nearIconFrame iconFrame: CGRect) {
        shownPID = app.processIdentifier

        let screen = NSScreen.screens.first { $0.frame.intersects(iconFrame) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let side = dockSide(of: iconFrame, on: screen)

        // Layout: match the Dock unless overridden. A side Dock gets a
        // vertical stack running parallel to it; a bottom Dock gets a row.
        let vertical: Bool
        switch Preferences.shared.previewLayout {
        case "vertical": vertical = true
        case "horizontal": vertical = false
        default: vertical = (side != .bottom)
        }

        // Cap the strip to the screen and scroll past the cap, so an app
        // with 15 windows doesn't build a panel taller than the display.
        let thumb = Preferences.shared.thumbnailSize
        let visible = screen.visibleFrame
        let estimated = CGFloat(windows.count) * (thumb + 44) + 60
        let axisRoom = (vertical ? visible.height : visible.width) - 60
        let scrollCap: CGFloat? = estimated > axisRoom ? axisRoom : nil

        let content = PreviewStrip(
            appName: app.localizedName ?? "",
            thumbHeight: thumb,
            vertical: vertical,
            scrollCap: scrollCap,
            appIcon: app.icon,
            windows: windows,
            thumbnail: { HandleTable.shared.image(for: $0) },
            onSelect: { [weak self] id in
                WindowActions.focus(id, app: app)
                self?.hide()
            },
            onClose: { [weak self] id in
                WindowActions.close(id)
                // The AX close lands asynchronously in the target app;
                // refresh shortly after so the card disappears.
                self?.refreshSoon(app: app, iconFrame: iconFrame)
            },
            onMinimize: { [weak self] id in
                WindowActions.minimize(id)
                self?.refreshSoon(app: app, iconFrame: iconFrame)
            })

        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
            hosting?.rootView = content
        } else {
            let hosting = NSHostingView(rootView: content)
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

        let size = hosting?.fittingSize ?? panel.contentView?.fittingSize ?? .zero
        let origin = position(size: size, iconFrame: iconFrame, side: side, on: screen)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()

        self.iconFrame = iconFrame
        startDismissWatch()
    }

    /// The Dock reliably tells us when the pointer moves between icons, but
    /// not always when it leaves the Dock altogether — so a shown panel can
    /// outlive the hover that caused it. While visible (and only then), poll
    /// the pointer: outside both the panel and the icon for two consecutive
    /// ticks (~300 ms) means the user has moved on.
    private func startDismissWatch() {
        pointerMisses = 0
        guard dismissTimer == nil else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPointer() }
        }
    }

    private func checkPointer() {
        guard let panel, panel.isVisible else { return }
        let mouse = NSEvent.mouseLocation
        // Inset generously: the corridor between icon and panel must not
        // count as "outside" while the pointer travels it.
        let overPanel = panel.frame.insetBy(dx: -24, dy: -24).contains(mouse)
        let overIcon = iconFrame.insetBy(dx: -16, dy: -16).contains(mouse)
        if overPanel || overIcon {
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
        panel?.orderOut(nil)
        shownPID = 0
        dismissTimer?.invalidate()
        dismissTimer = nil
        pointerMisses = 0
    }

    private func refreshSoon(app: NSRunningApplication, iconFrame: CGRect) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            let windows = await WindowStore.shared.refresh(pid: app.processIdentifier)
            self.update(app: app, windows: windows, nearIconFrame: iconFrame)
        }
    }

    /// Place the strip adjacent to the icon, clear of the Dock, clamped to
    /// the visible frame (which macOS already defines as "not under the
    /// Dock" — the second line of defense).
    private func position(size: CGSize, iconFrame: CGRect,
                          side: DockSide, on screen: NSScreen) -> CGPoint {
        let visible = screen.visibleFrame
        let gap: CGFloat = 12

        var origin: CGPoint
        switch side {
        case .left:
            origin = CGPoint(x: iconFrame.maxX + gap,
                             y: iconFrame.midY - size.height / 2)
        case .right:
            origin = CGPoint(x: iconFrame.minX - gap - size.width,
                             y: iconFrame.midY - size.height / 2)
        case .bottom:
            origin = CGPoint(x: iconFrame.midX - size.width / 2,
                             y: iconFrame.maxY + gap)
        }

        origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - size.width - 8))
        origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - size.height - 8))
        return origin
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
    let thumbnail: (CGWindowID) -> CGImage?
    let onSelect: (CGWindowID) -> Void
    let onClose: (CGWindowID) -> Void
    let onMinimize: (CGWindowID) -> Void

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
            }
            .padding(.horizontal, 4)

            cardArea
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .fixedSize()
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
            window: window,
            image: thumbnail(window.id),
            thumbHeight: thumbHeight,
            onSelect: onSelect,
            onClose: onClose,
            onMinimize: onMinimize)
    }
}

private struct WindowCard: View {
    let window: WindowSnapshot
    let image: CGImage?
    let thumbHeight: CGFloat
    let onSelect: (CGWindowID) -> Void
    let onClose: (CGWindowID) -> Void
    let onMinimize: (CGWindowID) -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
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
                        .strokeBorder(hovering ? Color.accentColor : .clear, lineWidth: 2))

                // Traffic lights, shown on hover. They coexist with the
                // minimized state — DockDoor replaces them with a status
                // label, which costs you the controls exactly when you
                // want to act on the window (their issue #1471).
                if hovering {
                    HStack(spacing: 5) {
                        TrafficDot(color: .red, symbol: "xmark") { onClose(window.id) }
                        TrafficDot(color: .yellow, symbol: "minus") { onMinimize(window.id) }
                    }
                    .padding(5)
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

            if !window.title.isEmpty {
                Text(window.title)
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: thumbHeight * 1.6)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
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
