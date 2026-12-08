import DeviceActivity
import Foundation

extension DeviceActivityName {
    static let bedtime = Self("bedtime")
    static let windDown = Self("windDown")
    static let pause = Self("pause")
}

/// System-run schedules. The Monitor extension reacts when each one starts or ends,
/// even when the app is closed. Apple requires each interval to be at least 15 minutes.
enum Schedules {
    static let center = DeviceActivityCenter()
    static let windDownMinutes = 15

    static func startBedtime(_ state: FamilyState) throws {
        center.stopMonitoring([.bedtime, .windDown])
        try center.startMonitoring(.bedtime, during: DeviceActivitySchedule(
            intervalStart: state.bedtimeStart, intervalEnd: state.bedtimeEnd, repeats: true))
        try center.startMonitoring(.windDown, during: DeviceActivitySchedule(
            intervalStart: minutesBefore(state.bedtimeStart, windDownMinutes),
            intervalEnd: state.bedtimeStart, repeats: true))
    }

    /// Ends a timed pause on the device even if the app is closed. Apple's minimum is 15 minutes.
    static func startPause(until end: Date, now: Date = .now) throws {
        center.stopMonitoring([.pause])
        let cal = Calendar.current
        let safeEnd = max(end, now.addingTimeInterval(15 * 60))
        try center.startMonitoring(.pause, during: DeviceActivitySchedule(
            intervalStart: cal.dateComponents([.hour, .minute, .second], from: now),
            intervalEnd: cal.dateComponents([.hour, .minute, .second], from: safeEnd),
            repeats: false))
    }

    static func stopPause() { center.stopMonitoring([.pause]) }

    static func minutesBefore(_ time: DateComponents, _ minutes: Int) -> DateComponents {
        let total = ((time.hour ?? 0) * 60 + (time.minute ?? 0) - minutes + 1440) % 1440
        return DateComponents(hour: total / 60, minute: total % 60)
    }
}
