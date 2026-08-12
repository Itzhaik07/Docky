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
    /// The filtered subset actually shown and navigated.
    private var visible: [Entry] = []
    private var selection = 0
    private var panel: NSPanel?
    private var hosting: NSHostingView<SwitcherStrip>?
    private var engaged = false

    /// Session identity. Every await in the engage Task re-checks this — a
    /// shared bool is not enough, because a *previous* session's Task resuming
    /// during the next session passes a bool guard and can clobber its entries
    /// or, worse, disengage the tap under a live session (review finding,
    /// confirmed certain).
    private var session = 0

    /// Set when Option was released before the window list populated — the
    /// classic lightning-quick two-window toggle. The engage Task honors it
    /// the moment entries exist, so the gesture lands instead of racing.
    private var pendingCommit = false

    /// Set by the app so a main-side close (no windows, commit) can reset the
    /// tap's thread-local engaged flag.
    var tap: SwitcherTap?

    /// Watches for a click anywhere outside our panel while the switcher is
    /// up without a modifier held (sticky mode, or an active filter). Without
    /// it, such a session had exactly two exits — Escape and Return — and a
    /// user who clicked away was left with a panel on screen and a tap
    /// swallowing their keyboard.
    private var outsideClickMonitor: Any?

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func handle(_ command: SwitcherTap.Command) {
        switch command {
        case .engage: engage(scope: .allApps)
        case .engageApp: engage(scope: .currentApp)
        case .next: advance(1)
        case .previous: advance(-1)
        case .commit: commit()
        case .cancel: close()
        case .closeWindow: actOnSelection { WindowActions.close($0.snapshot.id) }
        case .minimizeWindow: actOnSelection { WindowActions.minimize($0.snapshot.id) }
        case .hideApp: actOnSelection { $0.app.hide() }
        case .filter(let text): appendFilter(text)
        case .backspace: backspaceFilter()
        case .clearFilter: filter = ""; refilter()
        case .pick(let index): pick(index)
        case .previewFront: break   // handled by AppDelegate, not the switcher
        }
    }

    // MARK: - Filtering

    private(set) var filter = ""

    private func appendFilter(_ text: String) {
        filter += text
        refilter()
    }

    private func backspaceFilter() {
        guard !filter.isEmpty else { return }
        filter.removeLast()
        refilter()
    }

    /// Recompute the visible set, keeping the selection on the same window
    /// where possible so typing doesn't yank the highlight around.
    private func refilter() {
        let selectedID = visible.indices.contains(selection) ? visible[selection].id : nil
        visible = Self.match(entries, filter: filter)
        if let selectedID, let index = visible.firstIndex(where: { $0.id == selectedID }) {
            selection = index
        } else {
            selection = 0
        }
        present()
        Feedback.shared.step()
    }

    /// Subsequence match on window title and app name — "chr" finds Chrome,
    /// "gml" finds a Gmail tab. Ranked so app-name matches sort first.
    private static func match(_ entries: [Entry], filter: String) -> [Entry] {
        guard !filter.isEmpty else { return entries }
        let needle = filter.lowercased()
        return entries.filter { entry in
            let title = entry.snapshot.title.lowercased()
            let app = (entry.app.localizedName ?? "").lowercased()
            return title.contains(needle) || app.contains(needle)
                || isSubsequence(needle, of: app) || isSubsequence(needle, of: title)
        }
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var iterator = haystack.makeIterator()
        for character in needle {
            var found = false
            while let next = iterator.next() {
                if next == character { found = true; break }
            }
            if !found { return false }
        }
        return true
    }

    /// Run an action on the selected window, then refresh in place so the
    /// switcher stays usable — you can close five windows without leaving it.
    private func actOnSelection(_ action: @escaping (Entry) -> Void) {
        guard engaged, visible.indices.contains(selection) else { return }
        let entry = visible[selection]
        action(entry)
        Feedback.shared.commit()
        let token = session
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            guard self.isCurrent(token) else { return }
            let apps = Set(self.entries.map(\.app.processIdentifier))
            for pid in apps { _ = await WindowStore.shared.refresh(pid: pid) }
            guard self.isCurrent(token) else { return }
            let refreshed = await self.collectEntries(
                for: self.entries.map(\.app).reduce(into: [NSRunningApplication]()) { acc, app in
                    if !acc.contains(where: { $0.processIdentifier == app.processIdentifier }) {
                        acc.append(app)
                    }
                })
            guard self.isCurrent(token) else { return }
            if refreshed.isEmpty { self.close(); return }
            self.entries = refreshed
            self.visible = Self.match(refreshed, filter: self.filter)
            self.selection = min(self.selection, max(0, self.visible.count - 1))
            self.present()
        }
    }

    enum Scope {
        /// Every regular app's windows, MRU order — modifier+Tab.
        case allApps
        /// The frontmost app's windows only — modifier+backtick.
        case currentApp
    }

    // MARK: - Lifecycle

    /// Collect entries for `apps` from the store's cache, in order.
    ///
    /// Apps come in MRU order; within each app, windows are ordered by their
    /// own recency, so the toggle returns to the exact window you left rather
    /// than whichever one the accessibility API happened to list first.
    private func collectEntries(for apps: [NSRunningApplication]) async -> [Entry] {
        var collected: [Entry] = []
        let sort = Preferences.shared.windowSort
        let includeMinimized = Preferences.shared.includeMinimized
        let recency = Recency.shared.windowIDs
        for app in apps {
            // The display path, so sort order and the minimized preference
            // mean the same thing in the switcher as in the hover panel.
            let ordered = await WindowStore.shared.presentable(
                for: app.processIdentifier, sort: sort,
                includeMinimized: includeMinimized, recency: recency)
            for snapshot in ordered {
                collected.append(Entry(snapshot: snapshot, app: app))
            }
        }
        return collected
    }

    /// True while `token` is still the live session.
    private func isCurrent(_ token: Int) -> Bool { engaged && token == session }

    /// If Option was already released, land the gesture now. Returns true if
    /// the session was consumed.
    private func consumePendingCommit() -> Bool {
        guard pendingCommit else { return false }
        pendingCommit = false
        commit()
        return true
    }

    private func engage(scope: Scope) {
        engaged = true
        session += 1
        pendingCommit = false
        filter = ""
        let token = session
        let apps: [NSRunningApplication]
        switch scope {
        case .allApps:
            apps = Recency.shared.orderedApps()
        case .currentApp:
            apps = NSWorkspace.shared.frontmostApplication.map { [$0] } ?? []
        }

        // Serve from cache instantly; kick refreshes for every app so the
        // list corrects itself while the user is still cycling.
        Task { @MainActor in
            var collected = await self.collectEntries(for: apps)
            guard self.isCurrent(token) else { return }
            self.entries = collected
            // Respect any filter typed while we were awaiting — assigning
            // `visible = collected` unconditionally threw it away, so the
            // strip showed the filter while the selection ignored it and the
            // wrong window got focused.
            self.visible = Self.match(collected, filter: self.filter)
            self.selection = self.visible.count > 1 ? 1 : 0
            if collected.isEmpty {
                // Nothing cached yet (fresh launch). Do one blocking round
                // over the two most recent apps so the panel isn't empty.
                for app in apps.prefix(2) {
                    _ = await WindowStore.shared.refresh(pid: app.processIdentifier)
                }
                collected = await self.collectEntries(for: Array(apps.prefix(2)))
                guard self.isCurrent(token) else { return }
                self.entries = collected
                self.visible = Self.match(collected, filter: self.filter)
                self.selection = self.visible.count > 1 ? 1 : 0
            }
            guard !self.visible.isEmpty else {
                // Nothing to show. close() rather than disengaging inline:
                // a filter typed during the awaits may already have presented
                // a "No windows match" panel, and an inline disengage left it
                // on screen with Escape and Return both dead.
                if self.isCurrent(token) { self.close() }
                return
            }
            if self.consumePendingCommit() { return }
            self.present()

            // Background: refresh everything else, update in place. Checked
            // per-iteration so a closed session stops sweeping instead of
            // starving the next session's cache reads.
            for app in apps {
                guard self.isCurrent(token) else { return }
                _ = await WindowStore.shared.refresh(pid: app.processIdentifier)
            }
            guard self.isCurrent(token) else { return }
            let refreshed = await self.collectEntries(for: apps)
            guard self.isCurrent(token), !refreshed.isEmpty else { return }
            let selectedID = self.visible.indices.contains(self.selection)
                ? self.visible[self.selection].id : nil
            self.entries = refreshed
            self.visible = Self.match(refreshed, filter: self.filter)
            if let selectedID,
               let index = self.visible.firstIndex(where: { $0.id == selectedID }) {
                self.selection = index
            } else {
                self.selection = min(self.selection, max(0, self.visible.count - 1))
            }
            self.present()
        }
    }

    /// Jump straight to the nth visible window and commit.
    private func pick(_ number: Int) {
        let index = number - 1
        guard engaged, visible.indices.contains(index) else { return }
        selection = index
        commit()
    }

    private func advance(_ delta: Int) {
        guard engaged, !visible.isEmpty else { return }
        selection = ((selection + delta) % visible.count + visible.count) % visible.count
        present()
        Feedback.shared.step()
    }

    private func commit() {
        guard engaged else { return }
        // Option released before the list populated: defer the landing to the
        // engage Task rather than committing against a stale (or empty) list.
        // But only while the list could still arrive — if a filter has simply
        // matched nothing, there is nothing to wait for and deferring would
        // strand the panel on screen with no way to dismiss it.
        guard !visible.isEmpty else {
            if entries.isEmpty && filter.isEmpty {
                pendingCommit = true
            } else {
                close()
            }
            return
        }
        if visible.indices.contains(selection) {
            let entry = visible[selection]
            DockKeeper.shared.restoreBeforeActivating()
            WindowActions.focus(entry.snapshot.id, app: entry.app)
            Feedback.shared.commit()
        }
        close()
    }

    private func close() {
        engaged = false
        pendingCommit = false
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        // Clear session state: a premature commit against leftovers must be
        // a lost gesture, never a focus on last session's window.
        entries.removeAll()
        visible.removeAll()
        filter = ""
        selection = 0
        panel?.orderOut(nil)
        // Release the session's thumbnails: SwiftUI retains every CGImage in
        // the strip's Items for as long as it is the root view, which kept a
        // whole session's captures alive past the cache's own budget.
        hosting?.rootView = SwitcherStrip(filter: "", onPick: { _ in },
                                          items: [], selection: 0)
        tap?.disengage()
    }

    // MARK: - Presentation

    private func present() {
        // A late command (a filter character racing a close) must not
        // resurrect an orphan panel that nothing can dismiss.
        guard engaged else { return }
        // A modifier-free session (sticky, or filtering) needs mouse exits.
        if Preferences.shared.stickySwitcher || !filter.isEmpty {
            installOutsideClickMonitor()
        }

        let content = SwitcherStrip(
            filter: filter,
            onPick: { [weak self] id in
                guard let self, let index = self.visible.firstIndex(where: { $0.id == id })
                else { return }
                self.selection = index
                self.commit()
            },
            items: visible.enumerated().map { index, entry in
                SwitcherStrip.Item(
                    id: entry.snapshot.id,
                    title: entry.snapshot.title,
                    appName: entry.app.localizedName ?? "",
                    appIcon: entry.app.icon,
                    isMinimized: entry.snapshot.isMinimized,
                    image: HandleTable.shared.image(for: entry.snapshot.id),
                    blurred: Preferences.shared.isBlurred(entry.app),
                    tint: AppTint.color(for: entry.app),
                    number: (Preferences.shared.showNumbers && index < 9) ? index + 1 : nil)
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
        let blurred: Bool
        let tint: Color
        /// 1-9 shortcut label, when within reach of a digit key.
        let number: Int?
    }

    let filter: String
    let onPick: (CGWindowID) -> Void
    let items: [Item]
    let selection: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !filter.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(filter)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                    Text(items.isEmpty ? "no matches" : "\(items.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
            }
            strip
            HStack(spacing: 14) {
                // Window actions require the modifier held AND no active
                // filter — the same gate the tap enforces. Advertising them
                // unconditionally told users to press keys that would type
                // into whatever is behind the panel.
                if filter.isEmpty {
                    hint("⌥W", "close")
                    hint("⌥M", "minimize")
                    hint("⌥H", "hide app")
                    hint("type", "filter")
                } else {
                    hint("⏎", "switch")
                    hint("⌫", "clear")
                    hint("esc", "cancel")
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .frame(maxWidth: 1200)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var strip: some View {
        if items.isEmpty {
            Text("No windows match")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else {
            stripContent
        }
    }

    private var stripContent: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        card(item, selected: index == selection)
                            .id(item.id)
                            .contentShape(Rectangle())
                            .onTapGesture { onPick(item.id) }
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
                            .blur(radius: item.blurred ? 18 : 0)
                            .overlay {
                                if item.blurred {
                                    Image(systemName: "eye.slash.fill")
                                        .foregroundStyle(.white.opacity(0.8))
                                }
                            }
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
                if let number = item.number {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(.black.opacity(0.55)))
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: .topLeading)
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
