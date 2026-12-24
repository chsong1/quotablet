import UserNotifications

// Sends alerts to Notification Center. They make no sound, because none of them is urgent.
final class NotificationCenterDelivery: NSObject, AlertDelivery, UNUserNotificationCenterDelegate {
    func authorize() async -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return (try? await center.requestAuthorization(options: [.alert])) ?? false
    }

    func deliver(_ alerts: [UsageAlert]) async {
        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.threadIdentifier = alert.kind.rawValue
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil))
        }
    }

    // macOS holds back the alerts of an app in front, which Quotablet is while its panel is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
