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

struct Chore: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var done = false
}

struct FamilyState: Codable, Equatable {
    var chores: [Chore] = FamilyState.defaultChores
    var approved = false          // a parent approved today's chores
    var requestPending = false    // the kid asked for approval
    var pausedUntil: Date?        // "pause all screens" for a set time
    var pausedIndefinitely = false
    var inBedtime = false         // set by the Monitor extension
    var bedtimeStart = DateComponents(hour: 20, minute: 30)
    var bedtimeEnd = DateComponents(hour: 6, minute: 30)
    var lastReset = Date.distantPast

    static let defaultChores = [
        Chore(title: "Make bed"),
        Chore(title: "Tidy room"),
        Chore(title: "Homework done"),
    ]

    /// nil means unlocked.
    func lockReason(now: Date = .now) -> LockReason? {
        if inBedtime { return .bedtime }
        if pausedIndefinitely { return .paused }
        if let until = pausedUntil, until > now { return .paused }
        if !approved { return .choresDue }
        return nil
    }

    var allChoresDone: Bool { !chores.isEmpty && chores.allSatisfy(\.done) }

    /// Each morning the device starts locked until chores are approved.
    mutating func startNewDay(now: Date = .now) {
        for i in chores.indices { chores[i].done = false }
        approved = false
        requestPending = false
        lastReset = now
    }

    /// Safety net if the Monitor extension did not run overnight.
    mutating func resetIfNewDay(now: Date = .now) {
        if !Calendar.current.isDate(lastReset, inSameDayAs: now) { startNewDay(now: now) }
    }
}

enum StateStore {
    private static let key = "familyState"

    static func load() -> FamilyState {
        guard let data = AppGroup.defaults.data(forKey: key),
              let state = try? JSONDecoder().decode(FamilyState.self, from: data)
        else { return FamilyState() }
        return state
    }

    static func save(_ state: FamilyState) {
        if let data = try? JSONEncoder().encode(state) {
            AppGroup.defaults.set(data, forKey: key)
        }
    }
}
