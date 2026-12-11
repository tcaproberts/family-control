import Foundation

/// Shared by the app and its extensions through the App Group container.
enum AppGroup {
    static let id = "group.net.sugarwatch.familycontrol"
    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }
}

/// Why the device is locked. Precedence: bedtime > paused > routine gate > chores due > time up.
/// A Day Pass removes routine gates, "chores due", and "time up", and also bedtime when the parent
/// chose "skip bedtime tonight".
enum LockReason: String, Codable {
    case bedtime, paused, routine, choresDue
    /// Today's standard screen time is used up (DailyTime).
    case timeUp
}

/// One scheduled routine gate (Morning, After school, Evening): screens lock from start to end
/// unless its chores are done. The server sends the coming week's gates, so this works offline.
struct GateWindow: Codable, Equatable, Hashable {
    var key: String        // "YYYY-MM-DD|slot"
    var slot: String       // morning | after_school | evening
    var start: Date
    var end: Date

    var title: String {
        switch slot {
        case "morning": return "Morning"
        case "after_school": return "After school"
        case "evening": return "Evening"
        default: return "Routine"
        }
    }
}

/// One gate in the weekly pattern the device repeats when it can't reach the server (feature 3).
/// The server sends the next 7 days worked out as plain school days and weekends; once the cached
/// gate windows run out, the device repeats that week, so routines keep locking during a long outage.
struct FallbackGate: Codable, Equatable, Hashable {
    var weekday: Int       // Calendar weekday: 1 = Sunday
    var slot: String
    var startMinute: Int   // minutes after local midnight
    var minutes: Int       // how long the gate stays open

    /// Turn one of the server's windows into a weekly gate, in the device's own calendar.
    init?(slot: String, start: Date, end: Date, calendar: Calendar = .current) {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: start)
        guard let wd = c.weekday, end > start else { return nil }
        weekday = wd
        self.slot = slot
        startMinute = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        minutes = Int(end.timeIntervalSince(start) / 60)
    }
}

/// What the kid's device knows. The server is the source of truth for approval and pause;
/// the Monitor extension sets bedtime on schedule, even with no network.
struct FamilyState: Codable, Equatable {
    var approved = false
    var pausedUntil: Date?
    var pausedIndefinitely = false
    var inBedtime = false
    var bedtimeStart = DateComponents(hour: 20, minute: 30)
    var bedtimeEnd = DateComponents(hour: 6, minute: 30)
    var lastReset = Date.distantPast
    var reminders: [String] = []   // shown at the bedtime warning and again at lights out

    // Added later; optional so state saved by older builds still loads.
    var pauseFrom: Date?                       // Lock In: the pause starts here (nil = already started)
    var weekendBedtimeStart: DateComponents?   // Friday and Saturday nights; nil = same as school nights
    var weekendBedtimeEnd: DateComponents?
    var dayPassDate: String?                   // YYYY-MM-DD the Day Pass is for
    var dayPassSkipsBedtime: Bool?
    var routinesOn: Bool?                      // this kid uses scheduled routines instead of the daily gate
    var gateWindows: [GateWindow]?             // gates still to clear, today and the coming week
    var gateHorizon: String?                   // YYYY-MM-DD: the last day gateWindows covers
    var fallbackWeek: [FallbackGate]?          // repeated past gateHorizon when the server can't be reached
    // Standard screen time (DailyTime).
    var dailyMinutes: Int?                     // a day's minutes once chores are done; nil or 0 = no limit
    var timeAllowance: Int?                    // today's minutes from the server, with bonuses and penalties
    var timeDate: String?                      // YYYY-MM-DD timeAllowance is for
    var usedMinutes: Int?                      // minutes of the apps that lock used on usedDate
    var usedDate: String?

    // The kid's checklist for today (local until sent).
    var date = ""
    var doneIds: [String] = []
    var photoKeys: [String: String] = [:]

    /// nil means unlocked.
    func lockReason(now: Date = .now) -> LockReason? {
        let pass = dayPassActive(now: now)
        if inBedtime && !(pass && dayPassSkipsBedtime == true) { return .bedtime }
        if pauseStarted(now: now) { return .paused }
        if routinesOn == true {
            if !pass && currentGate(now: now) != nil { return .routine }
        } else if !approved && !pass {
            return .choresDue
        }
        if !pass && timeUp(now: now) { return .timeUp }
        return nil
    }

    // MARK: Standard screen time

    /// Today's screen time in minutes, or nil when there's no daily limit. Before the server is heard
    /// from on a new day, the plain daily minutes. "Allow only chosen" mode can't be counted, so it
    /// has no limit.
    func allowanceToday(now: Date = .now) -> Int? {
        guard let daily = dailyMinutes, daily > 0, Shields.mode == .blockChosen else { return nil }
        if timeDate == Self.dateString(now), let a = timeAllowance { return max(0, a) }
        return daily
    }

    func usedToday(now: Date = .now) -> Int { usedDate == Self.dateString(now) ? (usedMinutes ?? 0) : 0 }

    /// Minutes left today, or nil when there's no daily limit.
    func minutesLeft(now: Date = .now) -> Int? { allowanceToday(now: now).map { max(0, $0 - usedToday(now: now)) } }

    func timeUp(now: Date = .now) -> Bool { minutesLeft(now: now) == 0 }

    /// The Monitor heard that `minutes` of the apps that lock have been used today.
    mutating func noteUsed(_ minutes: Int, now: Date = .now) {
        let today = Self.dateString(now)
        usedMinutes = max(usedDate == today ? (usedMinutes ?? 0) : 0, minutes)
        usedDate = today
    }

    /// The routine gate open right now, if its chores aren't done yet.
    func currentGate(now: Date = .now) -> GateWindow? {
        guard routinesOn == true else { return nil }
        return effectiveGateWindows(now: now).first { $0.start <= now && now < $0.end }
    }

    /// The gates to follow: the server's cached windows, then, for days past what the server last
    /// sent (no contact for over a week), the saved weekly pattern. A gate from the pattern can't be
    /// cleared without the server, so it locks until it ends. Bedtime still wins, and the
    /// always-allowed apps (Loop, Dexcom) stay open through every lock (Shields.apply).
    func effectiveGateWindows(now: Date = .now, calendar: Calendar = .current) -> [GateWindow] {
        let cached = gateWindows ?? []
        guard let week = fallbackWeek, !week.isEmpty, let horizon = gateHorizon,
              let last = Self.date(from: horizon, calendar: calendar),
              let firstDay = calendar.date(byAdding: .day, value: 1, to: last) else { return cached.sorted { $0.start < $1.start } }
        let today = calendar.startOfDay(for: now)
        // Start yesterday at the earliest (a gate can run past midnight), and look 8 days ahead so the
        // Monitor always finds the next gate to schedule.
        var day = max(firstDay, calendar.date(byAdding: .day, value: -1, to: today) ?? today)
        guard let stop = calendar.date(byAdding: .day, value: 8, to: today) else { return cached.sorted { $0.start < $1.start } }
        var out = cached
        while day <= stop {
            let wd = calendar.component(.weekday, from: day)
            let date = Self.dateString(day)
            for g in week where g.weekday == wd {
                guard let start = calendar.date(bySettingHour: g.startMinute / 60, minute: g.startMinute % 60,
                                                second: 0, of: day) else { continue }
                let key = "\(date)|\(g.slot)"
                if out.contains(where: { $0.key == key }) { continue }
                out.append(GateWindow(key: key, slot: g.slot, start: start,
                                      end: start.addingTimeInterval(TimeInterval(g.minutes * 60))))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return out.sorted { $0.start < $1.start }
    }

    /// True when a gate from the saved weekly pattern (not from the server) is open now.
    func inFallbackGate(now: Date = .now) -> Bool {
        guard let g = currentGate(now: now) else { return false }
        return !(gateWindows ?? []).contains(g)
    }

    var hasWeekendBedtime: Bool { weekendBedtimeStart != nil || weekendBedtimeEnd != nil }

    func pauseStarted(now: Date = .now) -> Bool {
        if let from = pauseFrom, from > now { return false }
        if pausedIndefinitely { return true }
        if let until = pausedUntil, until > now { return true }
        return false
    }

    /// When a Lock In countdown will lock the screens, if one is running.
    func countdownEnd(now: Date = .now) -> Date? {
        guard let from = pauseFrom, from > now else { return nil }
        guard pausedIndefinitely || (pausedUntil.map { $0 > from } ?? false) else { return nil }
        return from
    }

    func dayPassActive(now: Date = .now) -> Bool { dayPassDate != nil && dayPassDate == Self.dateString(now) }

    /// The Day Pass also covers tonight's bedtime (no warning, no lights-out lock until midnight).
    func dayPassSkipsBedtime(now: Date = .now) -> Bool { dayPassActive(now: now) && dayPassSkipsBedtime == true }

    /// Whether `now` falls inside a bedtime window, using the same nights as `Schedules.startBedtime`
    /// (a window may cross midnight, and Friday and Saturday nights may differ).
    func isBedtime(now: Date = .now, calendar: Calendar = .current) -> Bool {
        func minutes(_ c: DateComponents) -> Int { (c.hour ?? 0) * 60 + (c.minute ?? 0) }
        func window(night: Int) -> (start: Int, end: Int) {
            let weekend = hasWeekendBedtime && Schedules.weekendNights.contains(night)
            return (minutes(weekend ? (weekendBedtimeStart ?? bedtimeStart) : bedtimeStart),
                    minutes(weekend ? (weekendBedtimeEnd ?? bedtimeEnd) : bedtimeEnd))
        }
        let c = calendar.dateComponents([.hour, .minute, .weekday], from: now)
        let m = minutes(c), today = c.weekday ?? 1, yesterday = (today + 5) % 7 + 1
        let tonight = window(night: today)
        if tonight.start != tonight.end {
            if tonight.start < tonight.end ? (m >= tonight.start && m < tonight.end) : m >= tonight.start { return true }
        }
        let lastNight = window(night: yesterday)
        return lastNight.end < lastNight.start && m < lastNight.end   // last night's window, after midnight
    }

    private static func dayFormatter(_ calendar: Calendar = .current) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    static func dateString(_ d: Date) -> String { dayFormatter().string(from: d) }

    /// Local midnight of a YYYY-MM-DD date.
    static func date(from s: String, calendar: Calendar = .current) -> Date? {
        dayFormatter(calendar).date(from: s).map { calendar.startOfDay(for: $0) }
    }

    static func addDays(_ s: String, _ n: Int, calendar: Calendar = .current) -> String? {
        date(from: s, calendar: calendar).flatMap { calendar.date(byAdding: .day, value: n, to: $0) }.map(dateString)
    }

    /// Each morning the device starts locked until chores are approved.
    mutating func startNewDay(now: Date = .now) {
        approved = false
        doneIds = []
        photoKeys = [:]
        lastReset = now
    }

    /// Safety net if the Monitor extension did not run overnight.
    mutating func resetIfNewDay(now: Date = .now) {
        if !Calendar.current.isDate(lastReset, inSameDayAs: now) { startNewDay(now: now) }
    }

    static func components(_ hhmm: String) -> DateComponents? {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2 else { return nil }
        return DateComponents(hour: p[0], minute: p[1])
    }
}

enum StateStore {
    private static let key = "familyState"

    static func load() -> FamilyState {
        guard let data = AppGroup.defaults.data(forKey: key) else { return FamilyState() }
        if let state = try? JSONDecoder().decode(FamilyState.self, from: data) { return state }
        // Older saved state without newer fields: start fresh rather than crash.
        return FamilyState()
    }

    static func save(_ state: FamilyState) {
        if let data = try? JSONEncoder().encode(state) {
            AppGroup.defaults.set(data, forKey: key)
        }
    }
}
