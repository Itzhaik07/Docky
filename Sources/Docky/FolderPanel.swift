import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Contents preview for folder and Trash items in the Dock.
///
/// Hover a folder → a grid of what's inside with real content previews,
/// click to open a file, header button to reveal the folder in Finder. The
/// Trash gets the same treatment plus an Empty button.
///
/// Emptying is irreversible, so it asks first — and it deletes the Trash's
/// contents directly rather than driving Finder, which would need Automation
/// permission on top of the Full Disk Access the read already requires.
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
                DockKeeper.shared.restoreBeforeActivating()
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
            },
            isTrash: Self.isTrash(url),
            onEmptyTrash: { [weak self] in
                self?.confirmEmptyTrash(url)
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

        let distLeft = iconFrame.minX - frame.minX
        let distRight = frame.maxX - iconFrame.maxX
        let distBottom = iconFrame.minY - frame.minY
        // Past the Dock's own name label, which appears right beside the icon.
        let gap = DockLabel.clearance(for: title, besideSideDock: min(distLeft, distRight) <= distBottom)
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
                                       onReveal: {}, onGrantAccess: {},
                                       isTrash: false, onEmptyTrash: {})
        if wasVisible { onVisibilityChange?() }
    }

    private func startDismissWatch() {
        pointerMisses = 0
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
        if pointerIsNear {
            pointerMisses = 0
        } else {
            pointerMisses += 1
            let needed = max(1, Int((Preferences.shared.hideDelay / 0.15).rounded()))
            if pointerMisses >= needed { hide() }
        }
    }

    // MARK: - Emptying the Trash

    nonisolated static func isTrash(_ url: URL) -> Bool {
        url.lastPathComponent == ".Trash"
            || url.path.hasSuffix("/.Trash")
    }

    /// Ask before deleting. This is the only irreversible thing Docky can do,
    /// and it must never happen from a stray click on a hover panel.
    private func confirmEmptyTrash(_ url: URL) {
        let (count, bytes) = Self.trashSize(url)
        guard count > 0 else { return }
        hide()

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Empty the Trash?"
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        alert.informativeText = count == 1
            ? "1 item (\(size)) will be deleted immediately. You can't undo this."
            : "\(count) items (\(size)) will be deleted immediately. You can't undo this."
        alert.addButton(withTitle: "Empty Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task.detached(priority: .userInitiated) {
            let failures = Self.emptyTrash(url)
            await MainActor.run {
                guard failures > 0 else { return }
                let problem = NSAlert()
                problem.alertStyle = .warning
                problem.messageText = "Some items couldn't be deleted"
                problem.informativeText =
                    "\(failures) item(s) were left in the Trash. They may be locked, in use, or need Full Disk Access."
                problem.runModal()
            }
        }
    }

    nonisolated private static func trashSize(_ url: URL) -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey],
            options: []) else { return (0, 0) }
        var bytes: Int64 = 0
        for item in items {
            let values = try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
            bytes += Int64(values?.totalFileAllocatedSize ?? 0)
        }
        return (items.count, bytes)
    }

    /// Deletes each item, returning how many could not be removed. Deleting
    /// the contents rather than the directory itself keeps ~/.Trash in place,
    /// which macOS expects to exist.
    nonisolated private static func emptyTrash(_ url: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: []) else { return 0 }
        var failures = 0
        for item in items {
            do { try fm.removeItem(at: item) } catch { failures += 1 }
        }
        return failures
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
    let isTrash: Bool
    let onEmptyTrash: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 104), spacing: 10)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: isTrash ? "trash" : "folder.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                if isTrash, state == .listing {
                    Button("Empty", action: onEmptyTrash)
                        .controlSize(.small)
                        .help("Delete everything in the Trash")
                }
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
                message(isTrash ? "Trash is empty" : "Empty", tone: .tertiary)
            case .unreadable:
                message("Can't read this folder", tone: .secondary)
            case .needsFullDiskAccess:
                VStack(spacing: 8) {
                    Text(isTrash
                         ? "Docky needs Full Disk Access to read the Trash"
                         : "Docky needs Full Disk Access to read this")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open System Settings", action: onGrantAccess)
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            case .listing:
                LazyVGrid(columns: columns, spacing: 12) {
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
        .padding(12)
        .frame(width: 372)
        .panelSurface(radius: Preferences.shared.cornerRadius, opacity: Preferences.shared.panelOpacity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func message(_ text: String, tone: HierarchicalShapeStyle) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(tone)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
    }
}

/// One file: a real content preview when QuickLook can make one, the
/// file-type icon until then.
private struct FileCell: View {
    let entry: FolderPanel.Entry
    let onOpen: (URL) -> Void
    @State private var hovering = false
    @State private var thumbnail: NSImage?

    private let side: CGFloat = 72

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if let image = thumbnail ?? FileThumbnails.shared.cached(for: entry.url) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: side, maxHeight: side)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                } else {
                    Image(nsImage: entry.icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: side * 0.78, height: side * 0.78)
                }
            }
            .frame(width: side, height: side)

            Text(entry.name)
                .font(.system(size: 10))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
                .frame(width: 96)
                .foregroundStyle(.secondary)
        }
        .padding(5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(hovering ? Color.primary.opacity(0.10) : .clear))
        .contentShape(Rectangle())
        .onHover { value in
            hovering = value
            if value { Feedback.shared.glide() }
        }
        .onTapGesture { onOpen(entry.url) }
        .task {
            // Generate off the hover path; the icon shows until it lands.
            FileThumbnails.shared.generate(for: entry.url, size: side * 2) {
                thumbnail = FileThumbnails.shared.cached(for: entry.url)
            }
        }
    }
}
