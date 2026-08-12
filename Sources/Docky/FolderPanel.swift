import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Contents preview for folder and Trash items in the Dock.
///
/// Hover a folder → a grid of what's inside, click to open a file, header
/// button to open the folder itself in Finder. The Trash gets the same
/// treatment — you can see what's in it before deciding anything. There is
/// deliberately **no Empty Trash button**: it's destructive, it would need
/// Finder automation permission, and a hover panel is the wrong place for
/// an irreversible act.
@MainActor
final class FolderPanel {

    struct Entry: Identifiable {
        let url: URL
        let name: String
        let icon: NSImage
        var id: URL { url }
    }

    private var panel: NSPanel?
    private var hosting: NSHostingView<FolderGrid>?
    private var shownURL: URL?
    private var dismissTimer: Timer?
    private var pointerMisses = 0
    private var iconFrame: CGRect = .zero

    var isVisible: Bool { panel?.isVisible ?? false }

    private static let maxEntries = 15

    func show(folder url: URL, title: String,
              nearIconFrame iconFrame: CGRect, dockFrame: CGRect) {
        let (entries, total) = Self.contents(of: url)
        // An empty folder still shows — "Empty" is information too, and for
        // the Trash it's the good news.
        shownURL = url

        let content = FolderGrid(
            title: title.isEmpty ? url.lastPathComponent : title,
            entries: entries,
            overflow: max(0, total - entries.count),
            isEmpty: total == 0,
            onOpen: { [weak self] fileURL in
                NSWorkspace.shared.open(fileURL)
                self?.hide()
            },
            onReveal: { [weak self] in
                NSWorkspace.shared.activateFileViewerSelecting([url])
                self?.hide()
            })

        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
            hosting?.rootView = content
        } else {
            let hosting = NSHostingView(rootView: content)
            panel = NSPanel(contentRect: .zero,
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

        // Same placement rules as the preview panel: clear the icon and the
        // whole Dock strip, clamped to the visible frame.
        let screen = NSScreen.screens.first { $0.frame.intersects(iconFrame) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let size = hosting?.fittingSize ?? .zero
        var exclusion = iconFrame
        if !dockFrame.isEmpty { exclusion = exclusion.union(dockFrame) }
        let visible = screen.visibleFrame
        let frame = screen.frame
        let gap: CGFloat = 12

        let distLeft = iconFrame.minX - frame.minX
        let distRight = frame.maxX - iconFrame.maxX
        let distBottom = iconFrame.minY - frame.minY
        var origin: CGPoint
        if distLeft <= distRight && distLeft <= distBottom {
            origin = CGPoint(x: max(exclusion.maxX, frame.minX + exclusion.width) + gap,
                             y: iconFrame.midY - size.height / 2)
        } else if distRight <= distLeft && distRight <= distBottom {
            origin = CGPoint(x: min(exclusion.minX, frame.maxX - exclusion.width) - gap - size.width,
                             y: iconFrame.midY - size.height / 2)
        } else {
            origin = CGPoint(x: iconFrame.midX - size.width / 2,
                             y: max(exclusion.maxY, frame.minY + exclusion.height) + gap)
        }
        origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - size.width - 8))
        origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - size.height - 8))
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()

        self.iconFrame = iconFrame
        DockKeeper.shared.keepRevealed()
        startDismissWatch()
    }

    func hide() {
        DockKeeper.shared.release()
        panel?.orderOut(nil)
        shownURL = nil
        dismissTimer?.invalidate()
        dismissTimer = nil
        pointerMisses = 0
        // Release the grid's icons with the panel.
        hosting?.rootView = FolderGrid(title: "", entries: [], overflow: 0,
                                       isEmpty: true, onOpen: { _ in }, onReveal: {})
    }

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
        let overPanel = panel.frame.insetBy(dx: -24, dy: -24).contains(mouse)
        let overIcon = iconFrame.insetBy(dx: -16, dy: -16).contains(mouse)
        if overPanel || overIcon {
            pointerMisses = 0
        } else {
            pointerMisses += 1
            let needed = max(1, Int((Preferences.shared.hideDelay / 0.15).rounded()))
            if pointerMisses >= needed { hide() }
        }
    }

    // MARK: - Directory listing

    private static func contents(of url: URL) -> (entries: [Entry], total: Int) {
        let fm = FileManager.default
        guard let all = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])
        else { return ([], 0) }

        // Most recently modified first — for Downloads and the Trash, the
        // thing you want is almost always the newest thing.
        let sorted = all.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate) ?? .distantPast
            return da > db
        }

        let shown = sorted.prefix(maxEntries).map { fileURL in
            Entry(url: fileURL,
                  name: fileURL.lastPathComponent,
                  icon: NSWorkspace.shared.icon(forFile: fileURL.path))
        }
        return (Array(shown), all.count)
    }
}

// MARK: - View

struct FolderGrid: View {
    let title: String
    let entries: [FolderPanel.Entry]
    let overflow: Int
    let isEmpty: Bool
    let onOpen: (URL) -> Void
    let onReveal: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 76, maximum: 76), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button(action: onReveal) {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open in Finder")
            }
            .padding(.horizontal, 4)

            if isEmpty {
                Text("Empty")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(entries) { entry in
                        FileCell(entry: entry, onOpen: onOpen)
                    }
                }
                if overflow > 0 {
                    Text("and \(overflow) more…")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 4)
                }
            }
        }
        .padding(10)
        .frame(width: 356)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FileCell: View {
    let entry: FolderPanel.Entry
    let onOpen: (URL) -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 3) {
            Image(nsImage: entry.icon)
                .resizable()
                .frame(width: 40, height: 40)
            Text(entry.name)
                .font(.system(size: 10))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
                .frame(width: 72)
                .foregroundStyle(.secondary)
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(hovering ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { value in
            hovering = value
            if value { Feedback.shared.glide() }
        }
        .onTapGesture { onOpen(entry.url) }
    }
}
