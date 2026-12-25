import Foundation
import UserNotifications

@MainActor
public enum SyncNotificationService {
    private static var hasRequestedAuthorization = false

    private static var canUseUserNotifications: Bool {
        Bundle.main.bundlePath.hasSuffix(".app")
            && Bundle.main.bundleIdentifier != nil
    }

    public static func notifyFailure(taskName: String, errorMessage: String) {
        guard canUseUserNotifications else { return }

        let center = UNUserNotificationCenter.current()
        if !hasRequestedAuthorization {
            hasRequestedAuthorization = true
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                Task { @MainActor in
                    postNotification(taskName: taskName, errorMessage: errorMessage)
                }
            }
            return
        }

        center.getNotificationSettings { settings in
            let status = settings.authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            Task { @MainActor in
                postNotification(taskName: taskName, errorMessage: errorMessage)
            }
        }
    }

    private static func postNotification(
        taskName: String,
        errorMessage: String
    ) {
        let content = UNMutableNotificationContent()
        content.title = "文件夹同步失败：\(taskName)"
        content.body = errorMessage
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "channelhelper.sync.failure.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
