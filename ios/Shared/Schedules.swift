import DeviceActivity
import Foundation

extension DeviceActivityName {
    static let bedtime = Self("bedtime")     // daily (same bedtime every night)
    static let windDown = Self("windDown")
    static let pause = Self("pause")
    /// Only for a pause shorter than Apple's 15-minute minimum: its end warning fires when the pause really ends.
    static let pauseEnd = Self("pauseEnd")
    static let dayPass = Self("dayPass")
    /// The next few routine gates, one schedule each. The Monitor rolls them forward as each ends.
    static func gate(_ i: Int) -> Self { Self("gate.\(i)") }

    /// Weekly versions, one per night, used when weekends differ. Calendar weekday: 1 = Sunday.
    static func bedtime(weekday: Int) -> Self { Self("bedtime.\(weekday)") }
    static func windDown(weekday: Int) -> Self { Self("windDown.\(weekday)") }

    var isBedtime: Bool { rawValue == "bedtime" || rawValue.hasPrefix("bedtime.") }
    var isWindDown: Bool { rawValue == "windDown" || rawValue.hasPrefix("windDown.") }
    var isGate: Bool { rawValue.hasPrefix("gate.") }
}

/// System-run schedules. The Monitor extension reacts when each one starts or ends,
/// even when the app is closed. Apple requires each interval to be at least 15 minutes,
/// and allows 20 schedules per app: bedtime uses up to 14, pause 2, Day Pass 1, routine gates 2,
/// and standard screen time 1 (DailyTime).
enum Schedules {
    static let center = DeviceActivityCenter()
    static let windDownMinutes = 15
    static let weekendNights: Set<Int> = [6, 7]   // Friday and Saturday nights

    private static let allBedtime: [DeviceActivityName] =
        [.bedtime, .windDown] + (1...7).flatMap { [DeviceActivityName.bedtime(weekday: $0), .windDown(weekday: $0)] }

    static func startBedtime(_ state: FamilyState) throws {
        center.stopMonitoring(allBedtime)
        guard state.hasWeekendBedtime else {
            try center.startMonitoring(.bedtime, during: DeviceActivitySchedule(
                intervalStart: state.bedtimeStart, intervalEnd: state.bedtimeEnd, repeats: true))
            try center.startMonitoring(.windDown, during: DeviceActivitySchedule(
                intervalStart: minutesBefore(state.bedtimeStart, windDownMinutes),
                intervalEnd: state.bedtimeStart, repeats: true))
            return
        }
        for night in 1...7 {
            let weekend = weekendNights.contains(night)
            let start = weekend ? (state.weekendBedtimeStart ?? state.bedtimeStart) : state.bedtimeStart
            let end = weekend ? (state.weekendBedtimeEnd ?? state.bedtimeEnd) : state.bedtimeEnd
            let endDay = minutes(end) <= minutes(start) ? night % 7 + 1 : night
            try center.startMonitoring(.bedtime(weekday: night), during: DeviceActivitySchedule(
                intervalStart: on(night, start), intervalEnd: on(endDay, end), repeats: true))
            let warn = minutesBefore(start, windDownMinutes)
            let warnDay = minutes(warn) > minutes(start) ? (night + 5) % 7 + 1 : night   // crossed midnight: day before
            try center.startMonitoring(.windDown(weekday: night), during: DeviceActivitySchedule(
                intervalStart: on(warnDay, warn), intervalEnd: on(night, start), repeats: true))
        }
    }

    /// A pause on the device, even if the app is closed. `from` = Lock In countdown end (nil = now).
    /// With no `until` (until resumed) the schedule only marks the start. Apple's minimum is 15 minutes.
    /// A countdown also warns the kid 1 minute before the lock.
    static func startPause(from: Date?, until: Date?, now: Date = .now) throws {
        center.stopMonitoring([.pause, .pauseEnd])
        let cal = Calendar.current
        let start = max(from ?? now, now)
        let end = max(until ?? start, start.addingTimeInterval(15 * 60))
        let parts: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        try center.startMonitoring(.pause, during: DeviceActivitySchedule(
            intervalStart: cal.dateComponents(parts, from: start),
            intervalEnd: cal.dateComponents(parts, from: end),
            repeats: false,
            warningTime: start.timeIntervalSince(now) > 90 ? DateComponents(minute: 1) : nil))
        // A pause shorter than 15 minutes: the schedule above ends late, so the screens would stay
        // locked until the app was opened. A second schedule over the same padded interval warns the
        // Monitor (intervalWillEndWarning) at the real end, and the Monitor unlocks then.
        if let until, until > start, let early = warning(before: end, at: until) {
            try? center.startMonitoring(.pauseEnd, during: DeviceActivitySchedule(
                intervalStart: cal.dateComponents(parts, from: start),
                intervalEnd: cal.dateComponents(parts, from: end),
                repeats: false,
                warningTime: early))
        }
    }

    static func stopPause() { center.stopMonitoring([.pause, .pauseEnd]) }

    /// How long before the padded `end` the real end `at` falls, as a warning time (nil = not padded).
    private static func warning(before end: Date, at: Date) -> DateComponents? {
        let early = Int(end.timeIntervalSince(at).rounded())
        guard early > 0 else { return nil }
        return DateComponents(minute: early / 60, second: early % 60)
    }

    /// Ends a Day Pass at midnight, so a skipped bedtime locks again even if the app stays closed.
    static func startDayPass() throws {
        center.stopMonitoring([.dayPass])
        try center.startMonitoring(.dayPass, during: DeviceActivitySchedule(
            intervalStart: DateComponents(hour: 0, minute: 0),
            intervalEnd: DateComponents(hour: 23, minute: 59, second: 59), repeats: false))
    }

    static func stopDayPass() { center.stopMonitoring([.dayPass]) }

    /// Two gates ahead is enough: the Monitor schedules the next one as each gate ends.
    /// (Builds before standard screen time used 3; the third is stopped below to stay within Apple's 20.)
    static let gateSlots = 2
    private static let oldGateSlots = 3

    /// Schedule the next few routine gates so the Monitor re-applies the locks when each one opens
    /// and closes, even with the app closed. Past the server's cached week this uses the saved weekly
    /// pattern (FamilyState.effectiveGateWindows), so the chain keeps going with no server. Whether a gate locks is worked out from the saved
    /// windows (FamilyState.currentGate), so these schedules only wake the Monitor at the right times.
    static func startGates(_ state: FamilyState, now: Date = .now) {
        center.stopMonitoring((0..<max(gateSlots, oldGateSlots)).map { DeviceActivityName.gate($0) })
        guard state.routinesOn == true else { return }
        let upcoming = state.effectiveGateWindows(now: now).filter { $0.end > now }.prefix(gateSlots)
        let cal = Calendar.current
        let parts: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        for (i, w) in upcoming.enumerated() {
            let start = max(w.start, now)
            let end = max(w.end, start.addingTimeInterval(15 * 60))   // Apple's minimum
            // When the interval is padded, warn the Monitor at the gate's real end so it unlocks on time.
            try? center.startMonitoring(.gate(i), during: DeviceActivitySchedule(
                intervalStart: cal.dateComponents(parts, from: start),
                intervalEnd: cal.dateComponents(parts, from: end),
                repeats: false,
                warningTime: warning(before: end, at: w.end)))
        }
    }

    static func minutesBefore(_ time: DateComponents, _ minutes: Int) -> DateComponents {
        let total = ((time.hour ?? 0) * 60 + (time.minute ?? 0) - minutes + 1440) % 1440
        return DateComponents(hour: total / 60, minute: total % 60)
    }

    private static func minutes(_ t: DateComponents) -> Int { (t.hour ?? 0) * 60 + (t.minute ?? 0) }

    private static func on(_ weekday: Int, _ t: DateComponents) -> DateComponents {
        DateComponents(hour: t.hour, minute: t.minute, weekday: weekday)
    }
}
