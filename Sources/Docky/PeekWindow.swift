import AppKit
import SwiftUI

/// Peek: linger on a preview card and see the window itself.
///
/// Two styles. "In place" shows the window at its real position and size, as
/// if it had come to the front, without actually switching to it. That is how
/// the Windows taskbar does it. "Beside" shows it large next to the panel.
///
/// Its own panel rather than a resizing card, so the strip's layout never
/// shifts under the pointer while you read.
@MainActor
final class PeekWindow {

    private var panel: NSPanel?
    private var hosting: NSHostingView<PeekView>?
    private var shownID: CGWindowID = 0
    /// Bumped by every show and hide, so a capture that finishes after the
    /// pointer has moved on is dropped.
    private var generation = 0

    var isVisible: Bool { panel?.isVisible ?? false }
    var shownWindowID: CGWindowID { isVisible ? shownID : 0 }

    /// Shows a large capture of `window`. `panelFrame` is the preview strip.
    func show(_ window: WindowSnapshot, title: String, blurred: Bool,
              avoiding panelFrame: CGRect, on screen: NSScreen) {
        generation += 1
        let token = generation
        let id = window.id
        // Off the main thread: a full-resolution capture can take 100 ms+.
        Task {
            let fresh = await Task.detached(priority: .userInitiated) {
                WindowCapture.capture(id, maxHeight: nil, retina: true)
            }.value
            guard token == self.generation,
                  let image = fresh ?? HandleTable.shared.image(for: id) else { return }
            self.present(window, image: image, title: title, blurred: blurred,
                         avoiding: panelFrame, on: screen)
        }
    }

    private func present(_ window: WindowSnapshot, image: CGImage, title: String,
                         blurred: Bool, avoiding panelFrame: CGRect, on screen: NSScreen) {
        shownID = window.id
        let inPlace = Preferences.shared.peekStyle == "place" ? Self.realFrame(of: window) : nil
        let frame = inPlace ?? Self.sideFrame(for: image, avoiding: panelFrame, on: screen)
        let fillsScreen = NSScreen.screens.contains { $0.frame.size == frame.size }
        let content = PeekView(image: image, title: inPlace == nil ? title : nil,
                               blurred: blurred,
                               radius: inPlace == nil ? 14 : (fillsScreen ? 0 : 12))

        let peek = panel ?? makePanel()
        hosting?.rootView = content
        peek.setFrame(frame, display: true)

        guard !peek.isVisible else { return }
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

    private func makePanel() -> NSPanel {
        let hosting = NSHostingView(rootView: PeekView(image: nil, title: nil, blurred: false, radius: 0))
        // The frame is ours to set; the content must not push back on it.
        hosting.sizingOptions = []
        let peek = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        peek.contentView = hosting
        peek.isFloatingPanel = true
        // Below the preview panel, so the strip stays interactive.
        peek.level = .floating
        peek.backgroundColor = .clear
        peek.hasShadow = true
        peek.ignoresMouseEvents = true   // purely a display; never eats clicks
        peek.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        peek.isReleasedWhenClosed = false
        self.panel = peek
        self.hosting = hosting
        return peek
    }

    /// The window's own frame in AppKit coordinates, or nil when it isn't
    /// known or isn't on any connected display.
    private static func realFrame(of window: WindowSnapshot) -> CGRect? {
        let frame = window.frame.flippedForAppKit
        guard frame.width >= 100, frame.height >= 100,
              NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else { return nil }
        return frame
    }

    private static func sideFrame(for image: CGImage, avoiding panelFrame: CGRect,
                                  on screen: NSScreen) -> CGRect {
        // Capped so a huge display doesn't produce an absurd slab.
        let visible = screen.visibleFrame
        let maxHeight = min(visible.height * 0.6, 620)
        let aspect = CGFloat(image.width) / CGFloat(max(image.height, 1))
        var width = min(visible.width * 0.5, 900)
        var height = width / aspect + 34   // title strip
        if height > maxHeight {
            height = maxHeight
            width = (height - 34) * aspect
        }
        // Whichever side of the preview panel has more room.
        let onRight = visible.maxX - panelFrame.maxX >= panelFrame.minX - visible.minX
        let x = onRight ? panelFrame.maxX + 14 : panelFrame.minX - 14 - width
        let y = panelFrame.midY - height / 2
        return CGRect(x: max(visible.minX + 8, min(x, visible.maxX - width - 8)),
                      y: max(visible.minY + 8, min(y, visible.maxY - height - 8)),
                      width: width, height: height)
    }

    func hide() {
        generation += 1
        panel?.orderOut(nil)
        shownID = 0
        // Drop the full-resolution capture. SwiftUI holds it as long as it's
        // the root view, which pinned tens of MB for the process's life.
        hosting?.rootView = PeekView(image: nil, title: nil, blurred: false, radius: 0)
    }
}

extension CGRect {
    /// Between Accessibility/WindowServer coordinates (top-left origin) and
    /// AppKit's (bottom-left). The conversion is its own inverse.
    @MainActor var flippedForAppKit: CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: minX, y: top - maxY, width: width, height: height)
    }
}

private struct PeekView: View {
    let image: CGImage?
    let title: String?
    let blurred: Bool
    let radius: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .blur(radius: blurred ? 30 : 0)
                    .overlay {
                        if blurred {
                            Image(systemName: "eye.slash.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
            }
            if let title {
                Text(title.isEmpty ? "Untitled" : title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(.regularMaterial)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }
}
