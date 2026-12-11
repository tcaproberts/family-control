import DeviceActivity
import Foundation
import UserNotifications

/// Runs in the background when a schedule starts or ends.
class Monitor: DeviceActivityMonitor {
    override func intervalDidStart(for activity: DeviceActivityName) {
        super.intervalDidStart(for: activity)
        var state = StateStore.load()
        let quiet = state.dayPassSkipsBedtime()   // Day Pass: no bedtime tonight
        if activity.isBedtime {
            state.inBedtime = true
            if !quiet {
                notify(title: "Lights out. Screens are off.",
                       body: state.reminders.isEmpty ? "Good night!" : "Before bed: " + list(state.reminders))
            }
        } else if activity.isWindDown, !quiet {
            notify(title: "\(Schedules.windDownMinutes) minutes to bedtime",
                   body: state.reminders.isEmpty ? "Save your game and start wrapping up."
                                                 : "Time to: " + list(state.reminders))
        } else if activity == .pause {
            // The pause (or the end of a Lock In countdown) starts now. The schedule is rounded to the
            // second and the system can call this a moment early, so don't let pauseFrom keep it unlocked.
            state.pauseFrom = nil
        }
        StateStore.save(state)
        Shields.apply(state, now: activity.isGate ? .now.addingTimeInterval(30) : .now)
    }

    override func intervalDidEnd(for activity: DeviceActivityName) {
        super.intervalDidEnd(for: activity)
        var state = StateStore.load()
        if activity.isBedtime {
            state.inBedtime = false
            state.startNewDay()   // morning: locked until today's chores are approved
        } else if activity == .pause {
            state.pausedUntil = nil
        } else if activity == .dayPass {
            state.dayPassDate = nil   // midnight: a skipped bedtime locks again
        } else if activity.isGate {
            // A routine gate closed: drop past windows and schedule the next ones.
            state.gateWindows = state.gateWindows?.filter { $0.end > .now }
            StateStore.save(state)
            Schedules.startGates(state)
        }
        StateStore.save(state)
        Shields.apply(state, now: activity.isGate ? .now.addingTimeInterval(30) : .now)
    }

    /// A short pause or a short routine gate really ends here: its schedule was padded to Apple's
    /// 15-minute minimum (see Schedules), so unlock now rather than when the padded interval ends.
    override func intervalWillEndWarning(for activity: DeviceActivityName) {
        super.intervalWillEndWarning(for: activity)
        guard activity == .pauseEnd || activity.isGate else { return }
        // Look a little ahead: the system can call this a moment early.
        Shields.apply(StateStore.load(), now: .now.addingTimeInterval(30))
    }

    /// Standard screen time: another few minutes of the apps that lock have been used today.
    override func eventDidReachThreshold(_ event: DeviceActivityEvent.Name, activity: DeviceActivityName) {
        super.eventDidReachThreshold(event, activity: activity)
        guard activity == .dailyTime, let m = DailyTime.minutes(of: event) else { return }
        var state = StateStore.load()
        let before = state.minutesLeft()
        state.noteUsed(DailyTime.base() + m)
        StateStore.save(state)
        if let before, let left = state.minutesLeft(), !state.dayPassActive(), state.lockReason() != .bedtime {
            if left == 0 && before > 0 {
                notify(title: DailyTime.isTablet ? "PC and iPad time is up" : "Screen time is up",
                       body: "That's your \(DailyTime.poolName) for today. Your apps lock until tomorrow.")
            } else if left > 0 && left <= DailyTime.step && before > DailyTime.step {
                notify(title: "\(left) minutes of \(DailyTime.poolName) left", body: "Save your game and start wrapping up.")
            }
        }
        Shields.apply(state)
    }

    /// 1 minute before a Lock In countdown ends.
    override func intervalWillStartWarning(for activity: DeviceActivityName) {
        super.intervalWillStartWarning(for: activity)
        if activity == .pause {
            notify(title: "1 minute left", body: "Screens lock in 1 minute. Save your game now.")
        }
    }

    private func list(_ items: [String]) -> String {
        items.count <= 1 ? items.joined() : items.dropLast().joined(separator: ", ") + ", and " + items.last!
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
