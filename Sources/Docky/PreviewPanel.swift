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

    func show(app: NSRunningApplication, windows: [WindowCapture.CapturedWindow],
              nearIconFrame iconFrame: CGRect) {
        let content = PreviewStrip(
            appName: app.localizedName ?? "",
            appIcon: app.icon,
            windows: windows,
            onSelect: { window in
                WindowCapture.focus(window, app: app)
                self.hide()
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
        let origin = position(size: size, iconFrame: iconFrame)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    /// Place the strip adjacent to the icon, on the icon's screen, clear of
    /// the Dock, clamped to the visible frame.
    ///
    /// Dock orientation is inferred from the icon frame itself: the Dock hugs
    /// one screen edge, so the icon's nearest edge *is* the Dock's position.
    /// No API involved — this stays correct across displays, repositioning,
    /// and auto-hide, and avoids a private CoreDock call whose constants were
    /// wrong anyway (it treated a left Dock as bottom, parking the panel on
    /// top of the Dock column).
    private func position(size: CGSize, iconFrame: CGRect) -> CGPoint {
        let screen = NSScreen.screens.first { $0.frame.intersects(iconFrame) }
            ?? NSScreen.main
        guard let screen else { return .zero }
        let frame = screen.frame
        let visible = screen.visibleFrame
        let gap: CGFloat = 12

        let distLeft = iconFrame.minX - frame.minX
        let distRight = frame.maxX - iconFrame.maxX
        let distBottom = iconFrame.minY - frame.minY

        var origin: CGPoint
        if distLeft <= distRight && distLeft <= distBottom {
            // Dock on the left → panel to the icon's right
            origin = CGPoint(x: iconFrame.maxX + gap,
                             y: iconFrame.midY - size.height / 2)
        } else if distRight <= distLeft && distRight <= distBottom {
            // Dock on the right → panel to the icon's left
            origin = CGPoint(x: iconFrame.minX - gap - size.width,
                             y: iconFrame.midY - size.height / 2)
        } else {
            // Dock at the bottom → panel above the icon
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
    let appIcon: NSImage?
    let windows: [WindowCapture.CapturedWindow]
    let onSelect: (WindowCapture.CapturedWindow) -> Void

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

            HStack(spacing: 10) {
                ForEach(windows) { window in
                    WindowCard(window: window, onSelect: onSelect)
                }
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .fixedSize()
    }
}

private struct WindowCard: View {
    let window: WindowCapture.CapturedWindow
    let onSelect: (WindowCapture.CapturedWindow) -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let image = window.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(.quaternary)
                        .overlay(Image(systemName: "macwindow").foregroundStyle(.tertiary))
                }
            }
            .frame(maxWidth: 220, maxHeight: 140)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(hovering ? Color.accentColor : .clear, lineWidth: 2))

            if !window.title.isEmpty {
                Text(window.title)
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: 220)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { onSelect(window) }
    }
}
