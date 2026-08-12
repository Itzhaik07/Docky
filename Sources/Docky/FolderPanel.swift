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

    /// Fired whenever this panel appears or disappears.
    var onVisibilityChange: (() -> Void)?

    /// Guards against a slow listing landing after the pointer moved on.
    private var generation = 0

    nonisolated private static let maxEntries = 15

    /// What a directory read produced. Failure and emptiness are different
    /// facts and must not render the same: the Trash needs Full Disk Access,
    /// which never prompts, so a denied read would otherwise report the user's
    /// full Trash as "Empty".
    enum Listing {
        case contents(entries: [Entry], total: Int)
        case unreadable(needsFullDiskAccess: Bool)
    }

    func show(folder url: URL, title: String,
              nearIconFrame iconFrame: CGRect, dockFrame: CGRect) {
        // Directory listing, per-file date reads and icon loading are file I/O.
        // On a big Downloads folder, a network volume, or a sleeping external
        // drive, doing that on the main actor during a hover freezes the whole
        // UI. Read off-main, render on-main.
        generation += 1
        let token = generation
        shownURL = url
        Task.detached(priority: .userInitiated) {
            let listing = Self.read(url)
            await MainActor.run {
                guard self.generation == token else { return }
                self.present(listing, folder: url, title: title,
                             nearIconFrame: iconFrame, dockFrame: dockFrame)
            }
        }
    }

    private func present(_ listing: Listing, folder url: URL, title: String,
                         nearIconFrame iconFrame: CGRect, dockFrame: CGRect) {
        let entries: [Entry]
        let overflow: Int
        let state: FolderGrid.State
        switch listing {
        case .contents(let found, let total):
            entries = found
            overflow = max(0, total - found.count)
            state = total == 0 ? .empty : .listing
        case .unreadable(let needsFDA):
            entries = []
            overflow = 0
            state = needsFDA ? .needsFullDiskAccess : .unreadable
        }

        let content = FolderGrid(
            title: title.isEmpty
                ? FileManager.default.displayName(atPath: url.path)
                : title,
            entries: entries,
            overflow: overflow,
            state: state,
            onOpen: { [weak self] fileURL in
                NSWorkspace.shared.open(fileURL)
                self?.hide()
            },
            onReveal: { [weak self] in
                NSWorkspace.shared.activateFileViewerSelecting([url])
                self?.hide()
            },
            onGrantAccess: { [weak self] in
                NSWorkspace.shared.open(URL(string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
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
        onVisibilityChange?()
        startDismissWatch()
    }

    func hide() {
        generation += 1
        let wasVisible = panel?.isVisible ?? false
        panel?.orderOut(nil)
        shownURL = nil
        dismissTimer?.invalidate()
        dismissTimer = nil
        pointerMisses = 0
        // Release the grid's icons with the panel.
        hosting?.rootView = FolderGrid(title: "", entries: [], overflow: 0,
                                       state: .empty, onOpen: { _ in },
                                       onReveal: {}, onGrantAccess: {})
        if wasVisible { onVisibilityChange?() }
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

    /// Off-main directory read. Distinguishes "empty" from "couldn't read".
    nonisolated private static func read(_ url: URL) -> Listing {
        let fm = FileManager.default
        let all: [URL]
        do {
            all = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])
        } catch {
            // A denied read on the Trash (or any protected location) means
            // Full Disk Access, which macOS never prompts for — so we have to
            // say it ourselves or the user just sees a lie.
            let denied = (error as NSError).code == NSFileReadNoPermissionError
            return .unreadable(needsFullDiskAccess: denied)
        }

        // Fetch each modification date ONCE rather than inside the comparator,
        // where a sort would re-stat the same file O(log n) times.
        let dated = all.map { fileURL -> (URL, Date) in
            let date = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                          .contentModificationDate) ?? .distantPast
            return (fileURL, date)
        }
        // Most recently modified first — for Downloads and the Trash, the
        // thing you want is almost always the newest thing.
        let sorted = dated.sorted { $0.1 > $1.1 }

        let shown = sorted.prefix(maxEntries).map { pair in
            Entry(url: pair.0,
                  name: pair.0.lastPathComponent,
                  icon: NSWorkspace.shared.icon(forFile: pair.0.path))
        }
        return .contents(entries: Array(shown), total: all.count)
    }
}

// MARK: - View

struct FolderGrid: View {
    enum State { case listing, empty, unreadable, needsFullDiskAccess }

    let title: String
    let entries: [FolderPanel.Entry]
    let overflow: Int
    let state: State
    let onOpen: (URL) -> Void
    let onReveal: () -> Void
    let onGrantAccess: () -> Void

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

            switch state {
            case .empty:
                Text("Empty")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            case .unreadable:
                Text("Can't read this folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            case .needsFullDiskAccess:
                VStack(spacing: 8) {
                    Text("Docky needs Full Disk Access to read this")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open System Settings", action: onGrantAccess)
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            case .listing:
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
