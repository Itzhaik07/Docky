import AppKit
import SwiftUI

/// Peek: linger on a preview card and the window blooms to a large, readable
/// version beside the panel.
///
/// The gap this fills: a 140pt thumbnail tells you *which* window, never
/// *what's in it*. Peek turns "I think that's the right document" into
/// "yes, that one" without the round trip of focusing a window, looking, and
/// switching back. Exposé for exactly one window.
///
/// Its own panel rather than a resizing card, so the strip's layout never
/// shifts under the pointer while you read.
@MainActor
final class PeekWindow {

    private var panel: NSPanel?
    private var hosting: NSHostingView<PeekView>?
    private var shownID: CGWindowID = 0

    var isVisible: Bool { panel?.isVisible ?? false }
    var shownWindowID: CGWindowID { isVisible ? shownID : 0 }

    /// Shows a large capture of `window`, placed clear of `avoiding`.
    func show(_ window: WindowSnapshot, title: String, blurred: Bool,
              avoiding panelFrame: CGRect, on screen: NSScreen) {
        // Capture fresh at full resolution — the cached thumbnail is sized
        // for a card and would look like a blown-up postage stamp.
        let image = WindowCapture.capture(window.id, maxHeight: nil)
            ?? HandleTable.shared.image(for: window.id)
        guard let image else { return }

        shownID = window.id
        let content = PeekView(image: image, title: title, blurred: blurred)

        let peek: NSPanel
        if let existing = self.panel {
            peek = existing
            hosting?.rootView = content
        } else {
            let hosting = NSHostingView(rootView: content)
            peek = NSPanel(contentRect: .zero,
                           styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
            peek.contentView = hosting
            peek.isFloatingPanel = true
            // Below the preview panel, so the strip stays interactive.
            peek.level = .floating
            peek.backgroundColor = .clear
            peek.hasShadow = true
            peek.ignoresMouseEvents = true   // purely a display; never eats clicks
            peek.becomesKeyOnlyIfNeeded = true
            peek.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
            peek.isReleasedWhenClosed = false
            self.panel = peek
            self.hosting = hosting
        }

        // Size to fit the screen's shorter constraint, capped so a huge
        // display doesn't produce an absurd slab.
        let visible = screen.visibleFrame
        let maxWidth = min(visible.width * 0.5, 900)
        let maxHeight = min(visible.height * 0.6, 620)
        let aspect = CGFloat(image.width) / CGFloat(max(image.height, 1))
        var width = maxWidth
        var height = width / aspect + 34   // title strip
        if height > maxHeight {
            height = maxHeight
            width = (height - 34) * aspect
        }
        let size = CGSize(width: width, height: height)

        // Place on whichever side of the preview panel has more room.
        let roomRight = visible.maxX - panelFrame.maxX
        let roomLeft = panelFrame.minX - visible.minX
        var origin = CGPoint(
            x: roomRight >= roomLeft ? panelFrame.maxX + 14 : panelFrame.minX - 14 - width,
            y: panelFrame.midY - height / 2)
        origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - width - 8))
        origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - height - 8))

        peek.setFrame(CGRect(origin: origin, size: size), display: true)

        if !peek.isVisible {
            let animate = Preferences.shared.animatePanel
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            peek.alphaValue = animate ? 0 : 1
            peek.orderFrontRegardless()
            if animate {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    peek.animator().alphaValue = 1
                }
            }
        }
    }

    func hide() {
        panel?.orderOut(nil)
        shownID = 0
        // Drop the full-resolution capture. SwiftUI holds it as long as it's
        // the root view, so merely ordering the panel out pinned ~20 MB for
        // the rest of the process's life.
        hosting?.rootView = PeekView(image: nil, title: "", blurred: false)
    }
}

private struct PeekView: View {
    let image: CGImage?
    let title: String
    let blurred: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .blur(radius: blurred ? 30 : 0)
                    .overlay {
                        if blurred {
                            Image(systemName: "eye.slash.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
            }
            Text(title.isEmpty ? "Untitled" : title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1))
    }
}
