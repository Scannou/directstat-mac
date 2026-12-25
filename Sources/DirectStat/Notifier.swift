import AppKit
import SwiftUI
import UserNotifications

/// Tells the user that a scan is done while they are in another app.
@MainActor
final class Notifier: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// The user's choice, on by default.
    nonisolated static let key = "notifyWhenDone"

    /// Turned off for DirectStat in System Settings.
    @Published private(set) var isBlocked = false

    /// Nil for a bare binary (swift run): macOS allows notifications only from
    /// an app bundle, and asking for the center would crash.
    private let center: UNUserNotificationCenter? =
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil

    private var isOn: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: Notifier.key) == nil || defaults.bool(forKey: Notifier.key)
    }

    func start() {
        center?.delegate = self
        refresh()
    }

    func refresh() {
        guard let center else { return }
        // Nothing left to tell once the user is back.
        if NSApp.isActive { center.removeAllDeliveredNotifications() }
        Task { isBlocked = await center.notificationSettings().authorizationStatus == .denied }
    }

    /// macOS asks the user the first time, and remembers the answer.
    func askIfNeeded() {
        guard isOn, let center else { return }
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            refresh()
        }
    }

    func scanFinished(_ title: String, _ text: String) {
        guard isOn, !NSApp.isActive, let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        // One ID, so a newer notification replaces the last one.
        center.add(UNNotificationRequest(identifier: "scan-finished", content: content, trigger: nil))
    }

    func openSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let url = "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)"
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    /// A click on the notification.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        await MainActor.run {
            NSApp.activate()
            MainWindow.show()
        }
    }
}

/// The switch on the progress screen.
struct NotifyToggle: View {
    @ObservedObject private var notifier = Notifier.shared
    @AppStorage(Notifier.key) private var isOn = true

    var body: some View {
        HStack(spacing: 10) {
            Toggle("Notify me when it's done", isOn: $isOn)
                .toggleStyle(.checkbox)
                .help("Only if you are in another app by then")
            if isOn, notifier.isBlocked {
                Text("Turned off in System Settings.").foregroundStyle(.secondary)
                Button("Open…") { notifier.openSettings() }.buttonStyle(.link)
            }
        }
        .font(.callout)
        .onChange(of: isOn) { notifier.askIfNeeded() }
        .task {
            // Not for quick scans, which are over before anyone leaves.
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notifier.askIfNeeded() }
        }
    }
}
