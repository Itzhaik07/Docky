import AppKit
import SwiftUI

/// First-run welcome and permission walkthrough.
///
/// This is the whole first impression. Docky is a menu bar app with no window
/// and no Dock icon — without this, a new user launches it, sees nothing
/// happen, and concludes it's broken. Two permissions stand between install
/// and delight, and neither is self-evident.
///
/// It reappears whenever a required permission is missing, because a revoked
/// permission produces exactly the same "nothing happens" symptom.
@MainActor
final class WelcomeWindow {

    private var window: NSWindow?
    private var pollTimer: Timer?

    var onFinished: (() -> Void)?

    func show() {
        if window == nil {
            let view = WelcomeView(
                onOpenAccessibility: {
                    NSWorkspace.shared.open(URL(string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                },
                onOpenScreenRecording: {
                    // Trigger the system prompt first; if it's already been
                    // answered macOS stays silent, so open Settings too.
                    if !CGPreflightScreenCaptureAccess() {
                        CGRequestScreenCaptureAccess()
                    }
                    NSWorkspace.shared.open(URL(string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                },
                onDone: { [weak self] dontShowAgain in
                    Preferences.shared.hasSeenWelcome = dontShowAgain
                    self?.close()
                })

            let hosting = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hosting)
            window.title = "Welcome to Docky"
            // No fullSizeContentView: the title bar must own its own strip,
            // or it overlays the header and eats into the content's room.
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            // Size to what the view actually measured.
            let fitted = hosting.view.fittingSize
            window.setContentSize(NSSize(width: 440,
                                         height: max(fitted.height, 360)))
            window.center()
            self.window = window
        }

        // Closing with the red button is the natural gesture and must count
        // as dismissal — otherwise the window reopens every launch and the
        // poll timer runs for the life of the process.
        if let window {
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    if AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() {
                        Preferences.shared.hasSeenWelcome = true
                    }
                    self.close()
                }
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        // Permissions are granted in another process; there's no notification,
        // so poll while the window is up to reflect them live.
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let window = self?.window, window.isVisible else { return }
                // Re-assigning the root view re-reads permission state.
                if let hosting = window.contentViewController as? NSHostingController<WelcomeView> {
                    hosting.rootView.refreshToken = UUID()
                }
            }
        }
    }

    func close() {
        pollTimer?.invalidate()
        pollTimer = nil
        window?.orderOut(nil)
        onFinished?()
    }
}

// MARK: - View

struct WelcomeView: View {
    let onOpenAccessibility: () -> Void
    let onOpenScreenRecording: () -> Void
    let onDone: (Bool) -> Void

    /// Bumped by the poll timer to force a re-read of permission state.
    var refreshToken = UUID()

    /// Defaults to on once both permissions are granted: at that point there
    /// is nothing left for this window to tell you.
    @State private var dontShowAgain = true

    private var accessibility: Bool { AXIsProcessTrusted() }
    private var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    private var ready: Bool { accessibility && screenRecording }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                PermissionRow(
                    title: "Accessibility",
                    detail: "Lets Docky see which Dock icon you're hovering and list each app's windows.",
                    granted: accessibility,
                    action: onOpenAccessibility)

                PermissionRow(
                    title: "Screen Recording",
                    detail: "Captures the window thumbnails. Without it you'll see placeholders instead of previews.",
                    granted: screenRecording,
                    action: onOpenScreenRecording)

                Label("Your windows never leave your Mac. Docky only goes online to check for updates.",
                      systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            .padding(20)

            Divider()
            footer
        }
        // Width is fixed; height is whatever the content needs. A greedy
        // Spacer here made the ideal height unbounded (window filled the
        // screen); hardcoding a height instead clipped the footer. Let it
        // measure itself and size the window to the result.
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        VStack(spacing: 10) {
            if let icon = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 64, height: 64)
            }
            Text("Docky")
                .font(.system(size: 20, weight: .semibold))
            Text("Hover a Dock icon to see that app's windows.\nHold ⌥ and press Tab to switch between them.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 18)
        .padding(.horizontal, 24)
    }

    private var footer: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                if ready {
                    Label("All set", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout)
                } else {
                    Text("Grant both to get started")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Toggle("Don't show this again", isOn: $dontShowAgain)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }
            Spacer()
            Button(ready ? "Start using Docky" : "Continue anyway") {
                onDone(dontShowAgain)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 18))
                .foregroundStyle(granted ? .green : .secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if !granted {
                Button("Open…", action: action)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(granted ? 0.25 : 0.5),
                    in: RoundedRectangle(cornerRadius: 10))
    }
}
