import Foundation

/// Shared by the app and its 3 extensions through the App Group container.
enum AppGroup {
    static let id = "group.net.sugarwatch.familycontrol"
    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }
}

/// Why the device is locked. Precedence: bedtime > paused > routine gate > chores due.
/// A Day Pass removes routine gates and "chores due", and also bedtime when the parent chose "skip bedtime tonight".
enum LockReason: String, Codable {
    case bedtime, paused, routine, choresDue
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
            return !pass && currentGate(now: now) != nil ? .routine : nil
        }
        if !approved && !pass { return .choresDue }
        return nil
    }

    /// The routine gate open right now, if its chores aren't done yet.
    func currentGate(now: Date = .now) -> GateWindow? {
        guard routinesOn == true else { return nil }
        return (gateWindows ?? []).first { $0.start <= now && now < $0.end }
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

    static func dateString(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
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
