import SwiftUI
import ServiceManagement

// Docky's settings tabs. Stock SwiftUI grouped Forms, hosted in an
// NSTabViewController with toolbar-style tabs (see App.openSettings) — the
// same construction real macOS settings windows use. A SwiftUI TabView in a
// plain window renders a segmented control floating under the title bar with
// a visible seam; the toolbar tab style is the genuine article.
struct PreviewsTab: View {
    @Bindable var prefs: Preferences

    var body: some View {
        Form {
            Section {
                Toggle("Show previews when hovering the Dock", isOn: $prefs.previewsEnabled)
            }

            Section {
                Picker("Layout", selection: $prefs.previewLayout) {
                    Text("Match the Dock").tag("auto")
                    Text("Side by side").tag("horizontal")
                    Text("Stacked").tag("vertical")
                }
            } footer: {
                Text("Match the Dock stacks previews vertically when the Dock is on the left or right, and lays them in a row when it's at the bottom.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Thumbnail size") {
                    VStack(alignment: .leading, spacing: 2) {
                        Slider(value: $prefs.thumbnailSize, in: 80...280)
                        HStack {
                            Text("Compact").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Text("Large").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Toggle("Peek on hover", isOn: $prefs.peekEnabled)
                if prefs.peekEnabled {
                    LabeledContent("Peek after") {
                        VStack(alignment: .leading, spacing: 2) {
                            Slider(value: $prefs.peekDelay, in: 0.2...1.5)
                            Text(String(format: "%.1f seconds hovering a thumbnail", prefs.peekDelay))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                LabeledContent("Hide delay") {
                    VStack(alignment: .leading, spacing: 2) {
                        Slider(value: $prefs.hideDelay, in: 0.15...1.5)
                        Text(String(format: "%.1f seconds after the pointer leaves", prefs.hideDelay))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!prefs.previewsEnabled)
        }
        .formStyle(.grouped)
        .frame(width: 440)
    }
}

struct SwitcherTab: View {
    @Bindable var prefs: Preferences

    private var modifierSymbol: String {
        prefs.switcherModifier == "control" ? "⌃" : "⌥"
    }

    var body: some View {
        Form {
            Section {
                Toggle("Window switcher", isOn: $prefs.switcherEnabled)
                Picker("Modifier", selection: $prefs.switcherModifier) {
                    Text("Option ⌥").tag("option")
                    Text("Control ⌃").tag("control")
                }
                .disabled(!prefs.switcherEnabled)
            } footer: {
                Text("\(modifierSymbol)Tab cycles all windows. Command-Tab stays Apple's.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Switch within the current app", isOn: $prefs.appCycleEnabled)
                    .disabled(!prefs.switcherEnabled)
                Toggle("Type to filter", isOn: $prefs.typeToFilter)
                    .disabled(!prefs.switcherEnabled)
                Toggle("Stay open after releasing the modifier", isOn: $prefs.stickySwitcher)
                    .disabled(!prefs.switcherEnabled)
            } footer: {
                Text("\(modifierSymbol)` cycles only the frontmost app's windows — different scope, different keys, no mode to remember.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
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
                Toggle("Animate previews", isOn: $prefs.animatePanel)
            } header: {
                Text("Feel")
            } footer: {
                Text(Feedback.shared.hapticsAvailable
                     ? "Each step taps the trackpad — felt through a finger resting on it. Scrolling over a preview panel is where it shines; during keyboard switching, rest a fingertip on the pad (or enable the click sound instead)."
                     : "This Mac has no haptic trackpad, so haptics are unavailable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                BlurList(prefs: prefs)
            } header: {
                Text("Blur these apps")
            } footer: {
                Text("Blurred apps stay unreadable in previews, in the switcher, and in anything that screenshots them. Good for password managers and banking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                permissionRow("Accessibility", granted: axGranted,
                              anchor: "Privacy_Accessibility")
                permissionRow("Screen Recording", granted: screenGranted,
                              anchor: "Privacy_ScreenCapture")
            } header: {
                Text("Permissions")
            } footer: {
                Text("Accessibility reads which Dock icon you hover and lists windows. Screen Recording captures the thumbnails. Nothing leaves your Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Open at login", isOn: $prefs.launchAtLogin)
            }

            Section {
                LabeledContent("Docky", value: version)
                Button("Reset to defaults") { prefs.resetToDefaults() }
            } footer: {
                Text("Free and open source. Inspired by DockDoor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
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
                    let url = URL(string:
                        "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        return "Version \(v)"
    }
}


/// Pick which running apps get their thumbnails blurred.
private struct BlurList: View {
    @Bindable var prefs: Preferences
    @State private var candidates: [NSRunningApplication] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if candidates.isEmpty {
                Text("No running apps found").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(candidates, id: \.processIdentifier) { app in
                if let id = app.bundleIdentifier {
                    Toggle(isOn: Binding(
                        get: { prefs.blurredBundleIDs.contains(id) },
                        set: { _ in prefs.toggleBlur(id) })) {
                        HStack(spacing: 6) {
                            if let icon = app.icon {
                                Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                            }
                            Text(app.localizedName ?? id)
                        }
                    }
                }
            }
        }
        .onAppear {
            candidates = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
                .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        }
    }
}
