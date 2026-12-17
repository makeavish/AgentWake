import AgentWakeCore
import AppKit
import UserNotifications

/// Never ask for permission during launch or setup. Notifications contain an
/// agent name only, and open the same current activity as the menu item.
@MainActor
final class InputNotifications: NSObject, UNUserNotificationCenterDelegate {
    private let model: WakeModel
    private var active = [UUID: Date]()
    private let center: UNUserNotificationCenter?

    init(model: WakeModel) {
        self.model = model
        center = !model.isolated && Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
        super.init()
        center?.delegate = self
    }

    func setEnabled(_ enabled: Bool) {
        guard let center else {
            model.showError("Notifications unavailable", "Open AgentWake from Applications to enable alerts.")
            return
        }
        if !enabled {
            save(false)
            return
        }
        Task {
            do {
                let allowed = try await center.requestAuthorization(options: [.alert])
                if allowed {
                    save(true)
                } else {
                    save(false)
                    model.notificationStatus = "Allow AgentWake in System Settings → Notifications."
                }
            } catch {
                model.showError("Couldn’t enable notifications", error.localizedDescription)
            }
        }
    }

    func refreshPermission() {
        guard let center, model.snapshot.settings.notifyWhenWaiting else { return }
        Task {
            let settings = await center.notificationSettings()
            model.notificationStatus = settings.authorizationStatus == .denied
                ? "Alerts are off in System Settings → Notifications." : nil
        }
    }

    private func save(_ enabled: Bool) {
        model.notificationStatus = nil
        model.save { try model.services.settingsStore.update { $0.notifyWhenWaiting = enabled } }
    }

    func update(_ state: MenuBarModel) {
        guard let center else { return }
        var current = [UUID: Date]()
        if state.settings.notifyWhenWaiting && !state.paused {
            for session in state.sessions {
                guard let since = session.row.waitingSince, let id = session.row.localID,
                      let end = session.row.waitingUntil, state.now < end else { continue }
                current[id] = since
                guard active[id] != since else { continue }
                let content = UNMutableNotificationContent()
                content.title = "\(session.row.agent.displayName) needs input"
                content.body = "Return to the session to continue. Open AgentWake for timing details."
                let request = UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
                center.add(request) { _ in }
            }
        }
        let cleared = active.keys.filter { current[$0] == nil }.map(\.uuidString)
        if !cleared.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: cleared)
            center.removeDeliveredNotifications(withIdentifiers: cleared)
        }
        active = current
    }

    func stop() {
        center?.delegate = nil
        let ids = active.keys.map(\.uuidString)
        if !ids.isEmpty {
            center?.removePendingNotificationRequests(withIdentifiers: ids)
            center?.removeDeliveredNotifications(withIdentifiers: ids)
        }
        active = [:]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           didReceive response: UNNotificationResponse) async {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            await MainActor.run { model.route(.activity) }
        }
    }
}
