import SwiftUI
import ServiceManagement

/// Docky's settings. Stock SwiftUI grouped Form so it looks like a macOS
/// settings window rather than an approximation of one, and inherits each
/// OS release's design language for free. Everything is live.
struct SettingsView: View {
    @Bindable var prefs: Preferences

    var body: some View {
        TabView {
            PreviewsTab(prefs: prefs)
                .tabItem { Label("Previews", systemImage: "dock.rectangle") }
            SwitcherTab(prefs: prefs)
                .tabItem { Label("Switcher", systemImage: "arrow.left.arrow.right") }
            GeneralTab(prefs: prefs)
                .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 440, height: 420)
    }
}

private struct PreviewsTab: View {
    @Bindable var prefs: Preferences

    var body: some View {
        Form {
            Section {
                Toggle("Show previews when hovering the Dock", isOn: $prefs.previewsEnabled)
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
    }
}

private struct SwitcherTab: View {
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
            } footer: {
                Text("\(modifierSymbol)` cycles only the frontmost app's windows — different scope, different keys, no mode to remember.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct GeneralTab: View {
    @Bindable var prefs: Preferences
    @State private var axGranted = AXIsProcessTrusted()
    @State private var screenGranted = CGPreflightScreenCaptureAccess()

    var body: some View {
        Form {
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
