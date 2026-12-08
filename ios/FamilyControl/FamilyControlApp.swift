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

    /// Silent part of a push: refresh so the kid's locks change even if the app is in the background.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            await AppModel.shared.refresh()
            completionHandler(.newData)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        await AppModel.shared.refresh()
        return [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let model = await AppModel.shared
        await model.refresh()
        let action = response.actionIdentifier
        guard action == "APPROVE" || action == "APPROVE_BONUS",
              let id = info["submissionId"] as? String,
              let sub = await model.pendingRequests.first(where: { $0.1.id == id })?.1
        else { return }
        await model.decide(sub, approve: true, bonus: action == "APPROVE_BONUS" ? AppModel.bonusMinutes : 0)
    }
}
