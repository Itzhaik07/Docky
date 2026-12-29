<p align="center">
  <img src="Assets/icon.png" width="128" alt="Docky icon">
</p>

<h1 align="center">Docky</h1>

<p align="center">
  Window previews for the macOS Dock, and a window switcher that respects your muscle memory.<br>
  Free, open source, native Swift.
</p>

---

Hover a Dock icon and Docky shows you that app's windows — live thumbnails, including minimized ones — with close and minimize a click away. Hold <kbd>⌥</kbd> and tap <kbd>Tab</kbd> and you get a window switcher across every app, most recent first. Hold <kbd>⌥</kbd> and tap <kbd>`</kbd> and you cycle through just the frontmost app's windows.

## Features

- **Dock previews** — hover an icon, see its windows. Click a thumbnail to jump to it. Traffic lights on each card close or minimize the window without a focus switch — and they stay available on minimized windows.
- **Every desktop** — windows in full screen or on another desktop are included, marked with a small badge.
- **Live** — thumbnails keep updating while the panel is open, and slow down by themselves when the Mac is busy.
- **Peek** — linger on a card to see the window at its real place and size without switching to it.
- **Card shortcuts** — middle-click closes a window; right-click fills the screen, snaps left or right, goes full screen, or closes the others.
- **Window switcher** — <kbd>⌥Tab</kbd>, held-modifier cycling with previews, ordered by actual recency. A bare quick tap toggles your two most recent windows, reliably. <kbd>⌘Tab</kbd> remains Apple's.
- **In-app switcher** — <kbd>⌥`</kbd> cycles only the current app's windows. Different scope, different keys, no mode to remember.
- **Everything is live** — every setting applies instantly. Nothing ever asks you to restart the app, and nothing accumulates staleness that only a relaunch clears.
- **Bounded and honest** — thumbnails live in a cost-capped cache that evicts under memory pressure. When the pointer leaves, the panel goes away. When an app has no windows, there is no panel.

## Updates

Docky asks GitHub once a day whether there is a new version. If there is, its menu bar icon gets a dot and the menu offers the update. Nothing is installed until you say so, unless you turn on **Install updates automatically** in Settings ▸ General. You can turn the daily check off there too, or use **Check for Updates…** in the menu at any time.

Only updates signed with the same certificate as the copy you have are installed, so a build you signed yourself can't install the official ones.

## Requirements

- macOS 14 (Sonoma) or later, Apple Silicon or Intel
- **Accessibility** permission — how Docky knows which Dock icon you're hovering and what windows exist
- **Screen Recording** permission — for the window thumbnails; without it you get placeholders

Your windows never leave your Mac. The only time Docky goes online is to check GitHub for a new version.

## Install

1. Download the zip from the [latest release](https://github.com/Itzhaik07/Docky/releases/latest), unzip it, and drag **Docky** to your Applications folder.
2. The first time you open it, macOS says it can't check the app, because it isn't notarized. Open **System Settings ▸ Privacy & Security**, scroll down, and click **Open Anyway**. You only do this once.
3. Grant the two permissions Docky asks for, then hover something in your Dock.

Or build it from source:

```bash
git clone https://github.com/Itzhaik07/Docky.git
cd Docky
./Scripts/build.sh --install
```

That builds `Docky.app`, signs it with whatever identity `DOCKY_SIGN_IDENTITY` (or the default) resolves to (falling back to ad-hoc), installs it to `/Applications`, and launches it. Grant the two permissions when prompted, then hover something in your Dock.

## How it works, briefly

The interesting part of an app like this is not showing thumbnails — it's staying correct and fast while macOS changes underneath you. The load-bearing decisions:

- **The Dock does the hit-testing.** Docky never computes icon geometry. It subscribes to the Dock's own accessibility notification for which icon is selected, so magnification, auto-hide, position, and multi-display work because the Dock itself is doing the math.
- **Pure snapshots, separate handles.** Window data (`WindowSnapshot`) is immutable and `Sendable`; live `AXUIElement` handles and thumbnails live in a separate main-actor table. The cache is an actor. This makes "blocking call inside a lock the UI needs" — the classic failure mode of this app category — unrepresentable rather than merely avoided.
- **Nothing with a deadline blocks.** Every cross-process accessibility call carries a per-element timeout (they do *not* inherit — a fact that costs you a beachball to learn). The keyboard tap classifies and forwards, nothing else. A wedged app costs a missed preview, never a frozen Mac.
- **Capture is `CGSHWCaptureWindowList`**, a private WindowServer call, because it can capture minimized and other-Space windows, which ScreenCaptureKit cannot see. Private API is used sparingly, loaded dynamically, and trimmed to exactly the symbols called.

Swift 6, strict concurrency, no third-party dependencies.

## Credits

Docky is a fresh implementation, but it stands on the shoulders of
[DockDoor](https://github.com/ejbills/DockDoor) (© 2024 ejbills, GPL-3.0),
whose years of accumulated macOS edge-case knowledge — and whose private-API
bindings, vendored with attribution in
[`PrivateApis.swift`](Sources/Docky/Vendored/PrivateApis.swift) — made this
tractable. Those bindings in turn draw on
[alt-tab-macos](https://github.com/lwouis/alt-tab-macos) (© lwouis, GPL-3.0).
If Docky isn't your thing, both are excellent.

## License

[GPL-3.0-or-later](LICENSE). Free as in both senses.
