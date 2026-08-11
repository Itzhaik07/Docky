import AppKit
import SwiftUI

/// The Option+Tab switcher: state machine and panel.
///
/// Windows are ordered by app recency (MRU first), then window order within
/// each app. Selection starts at index 1 — the classic "previous window"
/// preselect that makes a bare Option+Tab tap toggle between your two most
/// recent windows.
@MainActor
final class Switcher {

    private struct Entry: Identifiable {
        let snapshot: WindowSnapshot
        let app: NSRunningApplication
        var id: CGWindowID { snapshot.id }
    }

    private var entries: [Entry] = []
    private var selection = 0
    private var panel: NSPanel?
    private var hosting: NSHostingView<SwitcherStrip>?
    private var engaged = false

    /// Set by the app so a main-side close (no windows, commit) can reset the
    /// tap's thread-local engaged flag.
    var tap: SwitcherTap?

    func handle(_ command: SwitcherTap.Command) {
        switch command {
        case .engage: engage()
        case .next: advance(1)
        case .previous: advance(-1)
        case .commit: commit()
        case .cancel: close()
        }
    }

    // MARK: - Lifecycle

    private func engage() {
        let apps = Recency.shared.orderedApps()

        // Serve from cache instantly; kick refreshes for every app so the
        // list corrects itself while the user is still cycling.
        Task { @MainActor in
            var collected: [Entry] = []
            for app in apps {
                let pid = app.processIdentifier
                let cached = await WindowStore.shared.cached(for: pid)
                for snapshot in cached {
                    collected.append(Entry(snapshot: snapshot, app: app))
                }
            }
            guard self.engaged else { return }
            self.entries = collected
            self.selection = collected.count > 1 ? 1 : 0
            if collected.isEmpty {
                // Nothing cached yet (fresh launch). Do one blocking round
                // over the two most recent apps so the panel isn't empty.
                for app in apps.prefix(2) {
                    let fresh = await WindowStore.shared.refresh(pid: app.processIdentifier)
                    for snapshot in fresh {
                        collected.append(Entry(snapshot: snapshot, app: app))
                    }
                }
                guard self.engaged else { return }
                self.entries = collected
                self.selection = collected.count > 1 ? 1 : 0
            }
            guard !self.entries.isEmpty else {
                self.engaged = false
                self.tap?.disengage()
                return
            }
            self.present()

            // Background: refresh everything else, update in place.
            for app in apps {
                let pid = app.processIdentifier
                _ = await WindowStore.shared.refresh(pid: pid)
            }
            guard self.engaged else { return }
            var refreshed: [Entry] = []
            for app in apps {
                let cached = await WindowStore.shared.cached(for: app.processIdentifier)
                for snapshot in cached {
                    refreshed.append(Entry(snapshot: snapshot, app: app))
                }
            }
            guard self.engaged, !refreshed.isEmpty else { return }
            let selectedID = self.entries.indices.contains(self.selection)
                ? self.entries[self.selection].id : nil
            self.entries = refreshed
            if let selectedID,
               let index = refreshed.firstIndex(where: { $0.id == selectedID }) {
                self.selection = index
            } else {
                self.selection = min(self.selection, refreshed.count - 1)
            }
            self.present()
        }
        engaged = true
    }

    private func advance(_ delta: Int) {
        guard engaged, !entries.isEmpty else { return }
        selection = ((selection + delta) % entries.count + entries.count) % entries.count
        present()
    }

    private func commit() {
        guard engaged else { return }
        if entries.indices.contains(selection) {
            let entry = entries[selection]
            WindowActions.focus(entry.snapshot.id, app: entry.app)
        }
        close()
    }

    private func close() {
        engaged = false
        panel?.orderOut(nil)
        tap?.disengage()
    }

    // MARK: - Presentation

    private func present() {
        let content = SwitcherStrip(
            entries: entries.map { entry in
                SwitcherStrip.Item(
                    id: entry.snapshot.id,
                    title: entry.snapshot.title,
                    appName: entry.app.localizedName ?? "",
                    appIcon: entry.app.icon,
                    isMinimized: entry.snapshot.isMinimized,
                    image: HandleTable.shared.image(for: entry.snapshot.id))
            },
            selection: selection)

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

        // Center on the screen holding the pointer — that's where attention is.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return }
        let size = hosting?.fittingSize ?? .zero
        let visible = screen.visibleFrame
        let clamped = CGSize(width: min(size.width, visible.width - 40),
                             height: min(size.height, visible.height - 40))
        let origin = CGPoint(
            x: visible.midX - clamped.width / 2,
            y: visible.midY - clamped.height / 2)
        panel.setFrame(CGRect(origin: origin, size: clamped), display: true)
        panel.orderFrontRegardless()
    }
}

// MARK: - SwiftUI content

struct SwitcherStrip: View {
    struct Item: Identifiable {
        let id: CGWindowID
        let title: String
        let appName: String
        let appIcon: NSImage?
        let isMinimized: Bool
        let image: CGImage?
    }

    let items: [Item]
    let selection: Int

    init(entries: [Item], selection: Int) {
        self.items = entries
        self.selection = selection
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        card(item, selected: index == selection)
                            .id(item.id)
                    }
                }
                .padding(16)
            }
            .onChange(of: selection) { _, newValue in
                if items.indices.contains(newValue) {
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(items[newValue].id, anchor: .center)
                    }
                }
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .frame(maxWidth: 1200)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func card(_ item: Item, selected: Bool) -> some View {
        VStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let image = item.image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.quaternary)
                            .frame(width: 180, height: 112)
                            .overlay(Image(systemName: "macwindow").foregroundStyle(.tertiary))
                    }
                }
                .frame(maxWidth: 200, maxHeight: 125)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .opacity(item.isMinimized ? 0.55 : 1.0)

                if let appIcon = item.appIcon {
                    Image(nsImage: appIcon)
                        .resizable()
                        .frame(width: 26, height: 26)
                        .offset(x: 4, y: 4)
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(selected ? Color.accentColor.opacity(0.25) : .clear))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))

            Text(item.title.isEmpty ? item.appName : item.title)
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: 200)
                .foregroundStyle(selected ? .primary : .secondary)
        }
    }
}
