import Foundation

/// Shared by the app and its 3 extensions through the App Group container.
enum AppGroup {
    static let id = "group.net.sugarwatch.familycontrol"
    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }
}

/// Why the device is locked. Precedence: bedtime > paused > chores due.
enum LockReason: String, Codable {
    case bedtime, paused, choresDue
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

    // The kid's checklist for today (local until sent).
    var date = ""
    var doneIds: [String] = []
    var photoKeys: [String: String] = [:]

    /// nil means unlocked.
    func lockReason(now: Date = .now) -> LockReason? {
        if inBedtime { return .bedtime }
        if pausedIndefinitely { return .paused }
        if let until = pausedUntil, until > now { return .paused }
        if !approved { return .choresDue }
        return nil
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
