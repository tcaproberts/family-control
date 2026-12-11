import SwiftUI
import UIKit
import UserNotifications

@main
struct FamilyControlApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await model.refresh() } }
                    if phase == .background { model.faceIDUnlocked = false }
                }
        }
    }
}

/// Push notifications: register, refresh on arrival, and lock-screen Approve / Send back.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let approve = UNNotificationAction(identifier: "APPROVE", title: "Approve", options: [.authenticationRequired])
        let bonus = UNNotificationAction(identifier: "APPROVE_BONUS", title: "Approve +\(AppModel.bonusMinutes) min",
                                         options: [.authenticationRequired])
        let sendBack = UNNotificationAction(identifier: "SEND_BACK", title: "Send back", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "APPROVAL", actions: [approve, bonus, sendBack], intentIdentifiers: []),
            UNNotificationCategory(identifier: "ANYTIME", actions: [approve, sendBack], intentIdentifiers: []),
        ])
        Task { @MainActor in
            if AppModel.shared.role != nil { AppModel.shared.registerForPush() }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in await AppModel.shared.savePushToken(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("Push registration failed: \(error)")
    }

    /// Silent part of a push (content-available): the kid's locks change with the app in the background.
    /// The payload carries the lock state, so the shields are set right away, before (and even
    /// without) the network refresh, which then brings the rest (chores and the parent's app lists).
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        LockSync.applyPush(userInfo)
        Task { @MainActor in
            await AppModel.shared.refresh()
            completionHandler(.newData)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        LockSync.applyPush(notification.request.content.userInfo)
        await AppModel.shared.refresh()
        return [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let model = await AppModel.shared
        await model.refresh()
        let action = response.actionIdentifier
        // An anytime chore: Approve adds its minutes (Send back opens the app).
        if let id = info["anytimeId"] as? String {
            if action == "APPROVE" { await model.decideAnytime(id: id, approve: true) }
            return
        }
        // Works for the daily list and for routine requests (the server knows which).
        guard action == "APPROVE" || action == "APPROVE_BONUS", let id = info["submissionId"] as? String else { return }
        await model.decide(id: id, approve: true, bonus: action == "APPROVE_BONUS" ? AppModel.bonusMinutes : 0)
    }
}
