import Foundation
import SharedCore
import UserNotifications

/// Tells the Mac's owner when a device gains the right to control it without anyone at the Mac saying so: through
/// the same Apple ID, the same Tailscale account, or a pairing code read off the screen. The notification can
/// take that right back.
@MainActor
final class DeviceNotifier: NSObject, UNUserNotificationCenterDelegate {
    var onRemove: ((String) -> Void)?

    private static let category = "neosei.newDevice"
    private nonisolated static let removeAction = "remove"
    private nonisolated static let clientIDKey = "clientID"

    override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.category,
                actions: [UNNotificationAction(identifier: Self.removeAction, title: "Remove", options: [.destructive])],
                intentIdentifiers: []
            )
        ])
    }

    func announce(_ client: TrustedClient) {
        let content = UNMutableNotificationContent()
        content.title = "\(client.name) can now control this Mac"
        content.body = switch client.grant {
        case .appleID: "Signed in to your Apple ID."
        case .tailscale: "On your Tailscale account."
        case .pairingCode: "Paired with this Mac's code."
        case .approvedOnMac, nil: ""
        }
        content.categoryIdentifier = Self.category
        content.userInfo = [Self.clientIDKey: client.id]
        let request = UNNotificationRequest(identifier: "newDevice.\(client.id)", content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == Self.removeAction,
              let clientID = response.notification.request.content.userInfo[Self.clientIDKey] as? String else { return }
        await MainActor.run { onRemove?(clientID) }
    }
}
