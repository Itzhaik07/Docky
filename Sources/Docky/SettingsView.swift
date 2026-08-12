import SwiftUI
import ServiceManagement

// Docky's settings tabs. Stock SwiftUI grouped Forms, hosted in an
// NSTabViewController with toolbar-style tabs (see App.openSettings) — the
// same construction real macOS settings windows use.
//
// Everything here is live: no apply button, no restart, no "changes take
// effect next launch". Every value lands on the very next hover or keystroke.

struct PreviewsTab: View {
    @Bindable var prefs: Preferences

    var body: some View {
        Form {
            Section {
                Toggle("Show previews when hovering the Dock", isOn: $prefs.previewsEnabled)
            }
            // NOTE: the .disabled() below must never wrap this toggle, or
            // turning previews off disables the control that turns them
            // back on. It is applied per-section, not to the whole Form.

            Section {
                Picker("Layout", selection: $prefs.previewLayout) {
                    Text("Match the Dock").tag("auto")
                    Text("Side by side").tag("horizontal")
                    Text("Stacked").tag("vertical")
                }
                Picker("Order windows by", selection: $prefs.windowSort) {
                    Text("Most recently used").tag("recency")
                    Text("App's own order").tag("app")
                    Text("Title").tag("title")
                }
                Toggle("Include minimized windows", isOn: $prefs.includeMinimized)
                Toggle("Show window titles", isOn: $prefs.showTitles)
                Toggle("Number windows", isOn: $prefs.showNumbers)
            } header: {
                Text("Contents")
            } footer: {
                Text("Match the Dock stacks previews vertically beside a side Dock and lays them in a row under a bottom one. Numbers match the switcher's ⌥1–9 shortcuts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(!prefs.previewsEnabled)

            Section {
                slider("Thumbnail size", value: $prefs.thumbnailSize,
                       range: 80...280, left: "Compact", right: "Large")
                slider("Show after", value: $prefs.hoverDelay, range: 0...0.8,
                       caption: prefs.hoverDelay < 0.02
                           ? "Instantly — panels flash by as you sweep the Dock"
                           : String(format: "%.2fs of resting on an icon", prefs.hoverDelay))
                slider("Hide after", value: $prefs.hideDelay, range: 0.15...1.5,
                       caption: String(format: "%.1fs after the pointer leaves", prefs.hideDelay))
            } header: {
                Text("Timing")
            }
            .disabled(!prefs.previewsEnabled)

            Section {
                Toggle("Peek on hover", isOn: $prefs.peekEnabled)
                if prefs.peekEnabled {
                    slider("Peek after", value: $prefs.peekDelay, range: 0.2...1.5,
                           caption: String(format: "%.1fs hovering one thumbnail", prefs.peekDelay))
                }
            } footer: {
                Text("Peek blooms a large, readable preview of the window you linger on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(!prefs.previewsEnabled)

            Section {
                Toggle("Clicking a window also raises its app",
                       isOn: $prefs.clickRaisesApp)
            } footer: {
                Text("Off: only that window comes forward. On: the app's other windows come with it. **Option-click** always opens a new window instead.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(!prefs.previewsEnabled)

            Section {
                Toggle("Clicking the active app's Dock icon hides it",
                       isOn: $prefs.clickDockIconToHide)
            } footer: {
                Text("Only when that app was already frontmost and has a visible window — the one case where clicking its icon otherwise does nothing. The click itself is never intercepted. Off by default: this gesture has to infer intent from the Dock's own timing, and can misfire.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Window count badges on Dock icons", isOn: $prefs.showDockBadges)
            } footer: {
                Text("Draws a small count on any Dock icon whose app has more than one window. This is the only feature that paints over another app's interface, so it's off by default.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(!prefs.previewsEnabled)
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }

    @ViewBuilder
    private func slider(_ title: String, value: Binding<Double>,
                        range: ClosedRange<Double>,
                        left: String? = nil, right: String? = nil,
                        caption: String? = nil) -> some View {
        LabeledContent(title) {
            VStack(alignment: .leading, spacing: 2) {
                Slider(value: value, in: range)
                if let left, let right {
                    HStack {
                        Text(left).font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text(right).font(.caption2).foregroundStyle(.secondary)
                    }
                } else if let caption {
                    Text(caption).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct SwitcherTab: View {
    @Bindable var prefs: Preferences

    private var symbol: String { prefs.switcherModifier == "control" ? "⌃" : "⌥" }

    var body: some View {
        Form {
            Section {
                Toggle("Window switcher", isOn: $prefs.switcherEnabled)
                Picker("Modifier", selection: $prefs.switcherModifier) {
                    Text("Option ⌥").tag("option")
                    Text("Control ⌃").tag("control")
                }
            } footer: {
                Text("\(symbol)Tab cycles all windows. ⌘Tab stays Apple's.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Switch within the current app", isOn: $prefs.appCycleEnabled)
                Toggle("Type to filter", isOn: $prefs.typeToFilter)
                Toggle("Stay open after releasing the modifier", isOn: $prefs.stickySwitcher)
                Toggle("\(symbol)P previews the frontmost app", isOn: $prefs.previewHotkeyEnabled)
            } header: {
                Text("Behaviour")
            } footer: {
                Text("\(symbol)` cycles only the frontmost app's windows. While the switcher is open: \(symbol)1–9 jumps to a window, \(symbol)W closes, \(symbol)M minimizes, \(symbol)H hides the app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }
}

struct AppearanceTab: View {
    @Bindable var prefs: Preferences

    var body: some View {
        Form {
            Section {
                LabeledContent("Background") {
                    VStack(alignment: .leading, spacing: 2) {
                        Slider(value: $prefs.panelOpacity, in: 0.3...1.0)
                        Text(prefs.panelOpacity > 0.98 ? "Opaque"
                             : String(format: "%.0f%% — more of what's behind shows through",
                                      prefs.panelOpacity * 100))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Corner radius") {
                    VStack(alignment: .leading, spacing: 2) {
                        Slider(value: $prefs.cornerRadius, in: 0...28)
                        Text(prefs.cornerRadius < 2 ? "Square"
                             : String(format: "%.0f pt", prefs.cornerRadius))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Panels")
            }

            Section {
                Picker("Highlight colour", selection: $prefs.accentSource) {
                    Text("From each app's icon").tag("app")
                    Text("System accent").tag("accent")
                    Text("Custom").tag("custom")
                }
                if prefs.accentSource == "custom" {
                    LabeledContent("Hue") {
                        Slider(value: $prefs.customAccentHue, in: 0...1)
                            .tint(Color(hue: prefs.customAccentHue,
                                        saturation: 0.75, brightness: 0.9))
                    }
                }
            } footer: {
                Text("From each app's icon tints the selection to match what you're looking at — Chrome glows Chrome.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Animate panels", isOn: $prefs.animatePanel)
                Toggle("Show menu bar icon", isOn: $prefs.showMenuBarIcon)
            } footer: {
                if !prefs.showMenuBarIcon {
                    Text("With the icon hidden, open Docky again from Applications to reach Settings.")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Text("Animations follow the system's Reduce Motion setting regardless.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }
}

struct AppsTab: View {
    @Bindable var prefs: Preferences
    @State private var apps: [NSRunningApplication] = []

    var body: some View {
        Form {
            Section {
                if apps.isEmpty {
                    Text("No running apps found").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(apps, id: \.processIdentifier) { app in
                    if let id = app.bundleIdentifier {
                        HStack(spacing: 8) {
                            if let icon = app.icon {
                                Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                            }
                            Text(app.localizedName ?? id)
                            Spacer()
                            Toggle("Blur", isOn: Binding(
                                get: { prefs.blurredBundleIDs.contains(id) },
                                set: { _ in prefs.toggleBlur(id) }))
                                .toggleStyle(.checkbox)
                            Toggle("Off", isOn: Binding(
                                get: { prefs.excludedBundleIDs.contains(id) },
                                set: { _ in prefs.toggleExcluded(id) }))
                                .toggleStyle(.checkbox)
                            Picker("", selection: Binding(
                                get: { prefs.appLayouts[id] ?? "default" },
                                set: { prefs.setLayout($0, for: id) })) {
                                Text("Default").tag("default")
                                Text("Row").tag("horizontal")
                                Text("Stack").tag("vertical")
                            }
                            .labelsHidden()
                            .frame(width: 92)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Per-app")
                    Spacer()
                    Text("Blur   Off   Layout").font(.caption2).foregroundStyle(.secondary)
                }
            } footer: {
                Text("**Blur** keeps an app's thumbnails unreadable everywhere — good for password managers and banking, including in screenshots and screen shares. **Off** disables previews for that app entirely. **Layout** overrides the global arrangement for just that app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .onAppear {
            apps = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
                .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        }
    }
}

struct GeneralTab: View {
    @Bindable var prefs: Preferences
    @State private var axGranted = AXIsProcessTrusted()
    @State private var screenGranted = CGPreflightScreenCaptureAccess()

    var body: some View {
        Form {
            Section {
                Toggle("Haptic feedback", isOn: $prefs.hapticFeedback)
                    .disabled(!Feedback.shared.hapticsAvailable)
                Toggle("Click sound", isOn: $prefs.soundFeedback)
            } header: {
                Text("Feel")
            } footer: {
                Text(Feedback.shared.hapticsAvailable
                     ? "Taps the trackpad as you glide across Dock icons and preview cards — felt through the finger that's moving the pointer. During keyboard switching, rest a fingertip on the pad or use the click sound."
                     : "This Mac has no haptic trackpad, so haptics are unavailable.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                permissionRow("Accessibility", granted: axGranted,
                              anchor: "Privacy_Accessibility")
                permissionRow("Screen Recording", granted: screenGranted,
                              anchor: "Privacy_ScreenCapture")
            } header: {
                Text("Permissions")
            } footer: {
                Text("Accessibility reads which Dock icon you hover and lists windows. Screen Recording captures thumbnails. Nothing leaves your Mac — there is no network code in this app.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Open at login", isOn: $prefs.launchAtLogin)
            }

            Section {
                LabeledContent("Docky", value: version)
                Button("Reset all settings") { prefs.resetToDefaults() }
            } footer: {
                Text("Free and open source, GPL-3. Inspired by DockDoor.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .onAppear {
            axGranted = AXIsProcessTrusted()
            screenGranted = CGPreflightScreenCaptureAccess()
        }
    }

    @ViewBuilder
    private func permissionRow(_ name: String, granted: Bool, anchor: String) -> some View {
        LabeledContent(name) {
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(string:
                        "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
                }
            }
        }
    }

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        return "Version \(v)"
    }
}
