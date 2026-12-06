import DeviceActivity
import Foundation
import UserNotifications

/// Runs in the background when a schedule starts or ends.
class Monitor: DeviceActivityMonitor {
    override func intervalDidStart(for activity: DeviceActivityName) {
        super.intervalDidStart(for: activity)
        var state = StateStore.load()
        switch activity {
        case .bedtime:
            state.inBedtime = true
        case .windDown:
            notify(title: "\(Schedules.windDownMinutes) minutes to bedtime",
                   body: "Save your game and start wrapping up.")
        default:
            break
        }
        StateStore.save(state)
        Shields.apply(state)
    }

    override func intervalDidEnd(for activity: DeviceActivityName) {
        super.intervalDidEnd(for: activity)
        var state = StateStore.load()
        switch activity {
        case .bedtime:
            state.inBedtime = false
            state.startNewDay()   // morning: locked until today's chores are approved
        case .pause:
            state.pausedUntil = nil
        default:
            break
        }
        StateStore.save(state)
        Shields.apply(state)
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
