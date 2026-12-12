import Foundation
import InstallCore
import os
import UserNotifications

/// Posts notifications through the User Notifications framework from the app bundle, so
/// macOS shows the KillSwitch icon. A bare executable has no bundle identifier, which the
/// framework requires, so it falls back to `osascript` (shown with the Script Editor icon).
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotifications()

    private static let logger = Logger(subsystem: "com.killswitch.app", category: "notifications")
    private static let deliveryTimeout: DispatchTimeInterval = .seconds(10)

    private let usesNotificationCenter: Bool

    private override init() {
        usesNotificationCenter = AppDistribution(bundleURL: Bundle.main.bundleURL) == .appBundle
            && Bundle.main.bundleIdentifier != nil
        super.init()
    }

    /// Called at launch so the permission prompt appears once, outside any alert path.
    func prepare() {
        guard usesNotificationCenter else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                Self.logger.error("Notification permission request failed: \(error.localizedDescription)")
            } else if !granted {
                Self.logger.notice("Notifications are turned off for KillSwitch in System Settings.")
            }
        }
    }

    /// Blocks until macOS accepts or rejects the request, so call it off the main thread.
    func post(title: String, subtitle: String, body: String) -> Bool {
        guard usesNotificationCenter else {
            return Self.postWithAppleScript(title: title, subtitle: subtitle, body: body)
        }
        switch authorize() {
        case .authorized:
            return add(title: title, subtitle: subtitle, body: body)
        case .denied:
            Self.logger.notice("Notification not shown: notifications are turned off for KillSwitch in System Settings.")
            return false
        case .unavailable:
            return Self.postWithAppleScript(title: title, subtitle: subtitle, body: body)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    private enum Authorization { case authorized, denied, unavailable }

    private func authorize() -> Authorization {
        let center = UNUserNotificationCenter.current()
        let done = DispatchSemaphore(value: 0)
        var status = UNAuthorizationStatus.notDetermined
        center.getNotificationSettings { settings in
            status = settings.authorizationStatus
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.deliveryTimeout) == .success else {
            Self.logger.error("Notification settings did not respond; falling back to osascript.")
            return .unavailable
        }
        switch status {
        case .authorized, .provisional, .ephemeral:
            return .authorized
        case .denied:
            return .denied
        case .notDetermined:
            var result = Authorization.unavailable
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error {
                    Self.logger.error("Notification permission request failed: \(error.localizedDescription)")
                } else {
                    result = granted ? .authorized : .denied
                }
                done.signal()
            }
            // The user may leave the prompt open; the alert is not lost, it falls back below.
            guard done.wait(timeout: .now() + Self.deliveryTimeout) == .success else { return .unavailable }
            return result
        @unknown default:
            return .unavailable
        }
    }

    private func add(title: String, subtitle: String, body: String) -> Bool {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        UNUserNotificationCenter.current().add(request) { error in
            failure = error
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.deliveryTimeout) == .success else {
            Self.logger.error("Notification delivery did not respond in time.")
            return false
        }
        if let failure {
            Self.logger.error("Notification delivery failed: \(failure.localizedDescription)")
            return false
        }
        return true
    }

    /// Values use shared AppleScript literal escaping so process names cannot alter the script.
    private static func postWithAppleScript(title: String, subtitle: String, body: String) -> Bool {
        let script = [
            "display notification \(CommandRunner.appleScriptLiteral(body))",
            "with title \(CommandRunner.appleScriptLiteral(title))",
            "subtitle \(CommandRunner.appleScriptLiteral(subtitle))"
        ].joined(separator: " ")
        do {
            let result = try CommandRunner.run("/usr/bin/osascript", arguments: ["-e", script])
            if !result.succeeded {
                logger.error("osascript notification failed: \(result.standardError)")
            }
            return result.succeeded
        } catch {
            logger.error("osascript notification could not start: \(error.localizedDescription)")
            return false
        }
    }
}
