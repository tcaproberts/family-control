import UserNotifications

/// Runs when an alert push with `mutable-content: 1` arrives, before the banner shows, even when
/// the app is closed or was swiped away (a silent content-available push does not wake a
/// force-quit app, and iOS throttles those).
///
/// The server puts the kid's lock state in the payload (`fc`). This extension saves it to the App
/// Group, restarts the schedules that changed, and sets the Screen Time shields to match.
///
/// NOT DOCUMENTED BY APPLE: writing to ManagedSettingsStore (and calling DeviceActivityCenter) from
/// a Notification Service Extension. Apple documents ManagedSettings for the app and the Screen
/// Time extensions only. It relies on this target having the Family Controls entitlement and the
/// App Group. It MUST be verified on a real kid device (see the test checklist in the pull request).
/// If iOS ignores the write, nothing breaks: the state is still saved to the App Group, and the
/// app's background push handler, the Monitor's schedules, and the shield's OK button apply it.
///
/// It does not run when the kid has turned notifications off for the app; the silent push covers that.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        content = request.content
        LockSync.applyPush(request.content.userInfo, source: "nse")
        deliver()
    }

    override func serviceExtensionTimeWillExpire() { deliver() }

    /// Show the notification unchanged, once.
    private func deliver() {
        guard let handler, let content else { return }
        self.handler = nil
        handler(content)
    }
}
