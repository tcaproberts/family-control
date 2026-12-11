import Foundation
import Security

enum Config {
    static let baseURL = URL(string: "https://family.sugarwatch.net")!
}

// MARK: - Server models (JSON is camelCase)

struct KidInfo: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    var bedtimeStart: String?
    var bedtimeEnd: String?
    var weekendBedtimeStart: String?   // nil = same as school nights
    var weekendBedtimeEnd: String?
    var reminders: [String]?
    var neverLockCheck: Bool?          // health check: warn if a device's never-lock list is empty
}

struct ChoreDTO: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    var needsPhoto: Bool
    // Routine chores only (nil on the daily list).
    var slot: String?
    var dayTypes: [String]?
    var approval: String?      // self | photo | parent
    var carry: Bool?
    var weekdays: [Int]?       // 0 = Sunday; nil = every day
    var refPhoto: String?      // the "done right" photo (the kid's copy has it only when showRef is on)
    var showRef: Bool?         // the kid can see the done-right photo
}

// MARK: Scheduled routines

enum Routine {
    static let slots = ["morning", "after_school", "evening"]
    static let dayTypes = ["school", "weekend", "holiday"]
    static let approvals = ["self", "photo", "parent"]

    static func slotTitle(_ s: String) -> String {
        switch s {
        case "morning": return "Morning"
        case "after_school": return "After school"
        case "evening": return "Evening"
        default: return s
        }
    }

    static func dayTypeTitle(_ d: String) -> String {
        switch d {
        case "school": return "School day"
        case "weekend": return "Weekend"
        case "holiday": return "Holiday"
        default: return d
        }
    }

    static func approvalTitle(_ a: String) -> String {
        switch a {
        case "self": return "Self-check"
        case "photo": return "Photo"
        case "parent": return "Parent approves"
        default: return a
        }
    }

    static func approvalHelp(_ a: String) -> String {
        switch a {
        case "self": return "Tapping done unlocks right away."
        case "photo": return "A photo unlocks right away. You can send it back later."
        default: return "Stays locked until a parent approves."
        }
    }
}

/// One routine's times for one day type.
struct RoutineConfigDTO: Codable, Hashable {
    var slot: String
    var dayType: String
    var start: String?          // HH:MM; nil when anchored to bedtime
    var beforeBedtime: Int?     // minutes before bedtime
    var deadline: String?       // HH:MM; nil = until the next routine or bedtime
    var enabled: Bool

    var json: [String: Any] {
        var d: [String: Any] = ["slot": slot, "dayType": dayType, "enabled": enabled]
        if let start { d["start"] = start } else if let beforeBedtime { d["beforeBedtime"] = beforeBedtime }
        if let deadline { d["deadline"] = deadline }
        return d
    }
}

struct GateChoreDTO: Codable, Hashable, Identifiable {
    let id: String             // chore id, or s:<shared chore id>
    let title: String
    let approval: String
    let carry: Bool
    let shared: Bool
    let carried: Bool          // moved here from an earlier routine today
    let late: Bool             // costs the late penalty once done
    let done: Bool
    var refPhoto: String?      // the "done right" photo, when a parent lets the kid see it
}

struct GateSubmissionDTO: Codable, Hashable {
    let id: String
    let status: String         // pending | approved | sent_back
    let note: String?
    let decidedBy: String?
    var items: [SubmissionItem]?
}

struct GateDTO: Codable, Hashable, Identifiable {
    let slot: String
    let title: String
    let start: String
    let end: String
    let status: String         // upcoming | open | pending | cleared | missed | skipped | closing
    let chores: [GateChoreDTO]
    let submission: GateSubmissionDTO?
    var id: String { slot }
    var startDate: Date? { ISO.parse(start) }
    var endDate: Date? { ISO.parse(end) }
    var timeRange: String {
        guard let a = startDate, let b = endDate else { return "" }
        return "\(a.formatted(date: .omitted, time: .shortened))–\(b.formatted(date: .omitted, time: .shortened))"
    }
    var isActionable: Bool { ["upcoming", "open"].contains(status) && (endDate.map { $0 > .now } ?? false) }
}

struct PlanWindowDTO: Codable, Hashable {
    let key: String
    let slot: String
    let start: String
    let end: String
}

struct RoutineLogDTO: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let slot: String
    let status: String         // done | missed
    let late: Bool
    let penalty: Int
}

struct RoutineViewDTO: Codable, Hashable {
    let on: Bool
    let date: String
    let dayType: String
    var dayTypeSource: String?
    var dayTypeNote: String?
    let gates: [GateDTO]
    let plan: [PlanWindowDTO]
    var fallback: [FallbackWindowDTO]?   // newer servers: the weekly pattern for offline use
    var current: String?
    let locked: Bool
    let penaltyMinutes: Int
    let log: [RoutineLogDTO]

    var windows: [GateWindow] {
        plan.compactMap { p in
            guard let a = ISO.parse(p.start), let b = ISO.parse(p.end) else { return nil }
            return GateWindow(key: p.key, slot: p.slot, start: a, end: b)
        }
    }

    /// nil when the server is too old to send a pattern (the device keeps what it has).
    var fallbackWeek: [FallbackGate]? {
        guard let fallback else { return nil }
        var seen = Set<String>()
        return fallback.compactMap { f -> FallbackGate? in
            guard let a = ISO.parse(f.start), let b = ISO.parse(f.end),
                  let g = FallbackGate(slot: f.slot, start: a, end: b),
                  seen.insert("\(g.weekday)|\(g.slot)").inserted else { return nil }
            return g
        }
    }
}

struct FallbackWindowDTO: Codable, Hashable {
    let slot: String
    let start: String
    let end: String
}

struct PenaltiesDTO: Codable, Hashable {
    var late: Int?
    var missed: Int?
}

struct SharedChoreDTO: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    var slot: String
    var dayTypes: [String]
    var approval: String
    var carry: Bool
    var weekdays: [Int]?       // 0 = Sunday; nil = every day
    var kidIds: [String]
    var today: String?         // kid id with it today
    var swapped: Bool
}

struct FamilyRoutinesDTO: Codable, Hashable {
    let date: String
    let dayType: String
    let dayTypeSource: String  // override | calendar | weekend | default
    var dayTypeNote: String?
    let week: Int
    let shared: [SharedChoreDTO]
}

struct SubmissionItem: Codable, Hashable {
    let choreId: String
    let title: String
    var photoKey: String?
    var duplicate: Bool?
}

struct AIItem: Codable, Hashable {
    var choreId: String?
    var title: String?
    var verdict: String?
    var reason: String?
}

struct Submission: Codable, Hashable, Identifiable {
    let id: String
    let kidId: String
    let date: String
    let items: [SubmissionItem]
    let status: String          // pending | approved | sent_back
    let note: String?
    let decidedBy: String?
    let createdAt: String
    let ai: [AIItem]?
    let slot: String?           // the routine gate it was for (nil = the daily list)

    enum CodingKeys: String, CodingKey { case id, kidId, date, items, status, note, decidedBy, createdAt, ai, slot }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kidId = try c.decode(String.self, forKey: .kidId)
        date = try c.decode(String.self, forKey: .date)
        items = try c.decode([SubmissionItem].self, forKey: .items)
        status = try c.decode(String.self, forKey: .status)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        decidedBy = try c.decodeIfPresent(String.self, forKey: .decidedBy)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        ai = try? c.decodeIfPresent([AIItem].self, forKey: .ai)   // can also be {"skipped": ...}
        slot = try c.decodeIfPresent(String.self, forKey: .slot)
    }
}

// MARK: Anytime chores (optional extras that earn screen time)

/// A kid's "I did it" on an anytime chore.
struct AnytimeDoneDTO: Codable, Hashable, Identifiable {
    let id: String
    let kidId: String
    let choreId: String
    let date: String
    let title: String
    let minutes: Int
    let status: String          // pending | approved | sent_back
    var note: String?
    var decidedBy: String?
}

struct AnytimeChoreDTO: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    var minutes: Int            // screen time earned once a parent approves
    var today: AnytimeDoneDTO?  // the latest "I did it" today (nil = not done yet)
}

/// Optional chores that never count toward unlocking (nil from older servers).
struct AnytimeDTO: Codable, Hashable {
    var chores: [AnytimeChoreDTO]
    var requests: [AnytimeDoneDTO]
    var earnedMinutes: Int
}

struct PauseDTO: Codable, Hashable {
    let indefinite: Bool
    let until: String?
    var from: String?          // a Lock In countdown: screens lock at this time

    var untilDate: Date? { until.flatMap(ISO.parse) }
    var fromDate: Date? { from.flatMap(ISO.parse) }
    private var on: Bool { indefinite || (untilDate.map { $0 > .now } ?? false) }
    /// Locked right now.
    var isActive: Bool { on && !isCountingDown }
    /// A Lock In countdown is running.
    var isCountingDown: Bool { on && (fromDate.map { $0 > .now } ?? false) }
}

struct DayPassDTO: Codable, Hashable {
    let active: Bool
    let skipBedtime: Bool
}

/// How many apps, categories, and websites a list holds.
struct AppCounts: Codable, Hashable {
    var apps = 0
    var categories = 0
    var sites = 0

    var isEmpty: Bool { apps == 0 && categories == 0 && sites == 0 }
    var summary: String { "\(apps) apps, \(categories) categories, \(sites) websites" }
}

/// Which apps lock on a kid's devices. block and allow are FamilyActivitySelections as base64 JSON,
/// picked on a parent phone. onDevice counts what was picked on the kid's device itself.
struct AppsDTO: Codable, Hashable {
    var mode: String                    // blockChosen | allowOnlyChosen
    var block: String?
    var allow: String?
    var updatedBy: String?
    var updatedAt: String?
    var onDevice: [String: AppCounts]?  // "block" / "allow"
    var clearSeq: Int?

    var lockMode: LockMode { LockMode(rawValue: mode) ?? .blockChosen }
    func list(_ m: LockMode) -> String? { m == .blockChosen ? block : allow }
    func onDevice(_ m: LockMode) -> AppCounts? { onDevice?[m == .blockChosen ? "block" : "allow"] }
}

struct KidView: Codable, Hashable, Identifiable {
    let kid: KidInfo
    let date: String
    let chores: [ChoreDTO]
    let approved: Bool
    let approvedBy: String?
    let submission: Submission?
    let pause: PauseDTO
    var dayPass: DayPassDTO?
    var bonusMinutes: Int?
    var screenTime: ScreenTimeDTO?
    var apps: AppsDTO?
    var routineChores: [ChoreDTO]?
    var dailyChores: [ChoreDTO]?      // the whole daily list (chores is today's), for the chore chart
    var routines: [RoutineConfigDTO]?
    var routine: RoutineViewDTO?
    var penalties: PenaltiesDTO?
    var anytime: AnytimeDTO?
    var id: String { kid.id }

    /// Whether the kid's device is in its bedtime lock now, worked out the way the device does it
    /// (FamilyState.isBedtime), so the parent list doesn't say "Unlocked" while the phone is locked.
    func inBedtime(now: Date = .now) -> Bool {
        if dayPass?.active == true && dayPass?.skipBedtime == true { return false }
        var s = FamilyState()
        if let a = kid.bedtimeStart.flatMap(FamilyState.components) { s.bedtimeStart = a }
        if let b = kid.bedtimeEnd.flatMap(FamilyState.components) { s.bedtimeEnd = b }
        s.weekendBedtimeStart = kid.weekendBedtimeStart.flatMap(FamilyState.components)
        s.weekendBedtimeEnd = kid.weekendBedtimeEnd.flatMap(FamilyState.components)
        return s.isBedtime(now: now)
    }
}

/// Standard screen time for one kid today (server/src/pools.ts). The top-level numbers are the
/// phone's; `screens` is the iPad and PC pool (nil from an older server).
struct ScreenTimeDTO: Codable, Hashable {
    var dailyMinutes: Int       // 0 = no daily limit
    var bonusMinutes: Int       // approval bonuses (and time added by older apps) today, both pools
    var earnedMinutes: Int?     // approved anytime chores today, both pools (nil from older servers)
    var penaltyMinutes: Int     // late or missed chores today, both pools
    var allowance: Int?         // today's minutes; nil = no limit
    var usedMinutes: Int?       // as the kid's iPhone last reported
    var usedAt: String?
    var phone: PhonePool?
    var screens: ScreensPool?

    var minutesLeft: Int? { allowance.map { max(0, $0 - (usedMinutes ?? 0)) } }

    struct PhonePool: Codable, Hashable {
        var dailyMinutes: Int
        var extraMinutes: Int   // added to the phone only today
        var allowance: Int?
        var usedMinutes: Int?
        var usedAt: String?
    }

    /// The iPad and Windows PC together, one shared count.
    struct ScreensPool: Codable, Hashable {
        var dailyMinutes: Int
        var extraMinutes: Int   // added to the PC and iPad only today
        var allowance: Int?
        var usedMinutes: Int?
        var usedAt: String?
        var ipadMinutes: Int
        var pcMinutes: Int
        var ipadAllowance: Int? // what an iPad enforces: the allowance less the PC's minutes
        var minutesLeft: Int?
    }
}

struct Settings: Codable, Hashable {
    var photoProof: Bool
    var aiMode: String          // off | backup | always
    var aiWaitMinutes: Int
    var standardChores: [String]? = nil   // the family's own chores, added to the built-in list (nil from older servers)
    var hiddenChores: [String]? = nil     // built-in or own chores left out of the "Add chore" menu
    var noSchoolIcsUrl: String? = nil     // calendar of no-school days for routines
    var penaltyLateMinutes: Int? = nil
    var penaltyMissedMinutes: Int? = nil
    var choreRows: [ChoreRowDTO]? = nil   // chore chart rows kept even when no kid has them (nil from older servers)
}

/// One row the parent keeps on the chore chart.
struct ChoreRowDTO: Codable, Hashable {
    var title: String
    var slot: String
}

struct KidStateResponse: Codable {
    let kid: KidInfo
    let date: String
    let chores: [ChoreDTO]
    let approved: Bool
    let approvedBy: String?
    let submission: Submission?
    let pause: PauseDTO
    var dayPass: DayPassDTO?
    var bonusMinutes: Int?
    var screenTime: ScreenTimeDTO?
    var apps: AppsDTO?
    var routine: RoutineViewDTO?
    var anytime: AnytimeDTO?
    let settings: Settings
    var serverTime: String?    // newer than any push built before it (LockSync.noteServerTime)
}

struct FamilyResponse: Codable {
    let kids: [KidView]
    let settings: Settings
    var routines: FamilyRoutinesDTO?
    var health: HealthDTO?
}

/// The server's health check: red items only (an empty list means all green).
struct HealthDTO: Codable, Hashable {
    var red: [HealthItem]
    var line: String?
}

struct HealthItem: Codable, Hashable, Identifiable {
    let key: String
    let title: String
    let detail: String
    var safety: Bool?
    var id: String { key }
}

struct PairResponse: Codable {
    let token: String
    let role: String
    let name: String
    let kid: KidInfo?
}

struct CodeResponse: Codable, Identifiable {
    let code: String
    let expiresAt: String
    var id: String { code }
}

struct PhotoUpload: Codable { let key: String }
struct OK: Codable { var ok: Bool? }

enum ISO {
    private static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain = ISO8601DateFormatter()
    static func parse(_ s: String) -> Date? { frac.date(from: s) ?? plain.date(from: s) }
}

// MARK: - Client

struct APIError: LocalizedError {
    let message: String
    var status = 0             // HTTP status; 0 when the server wasn't reached
    var errorDescription: String? { message }
}

final class API {
    static let shared = API()
    private let session = URLSession(configuration: .ephemeral)

    var token: String? {
        get { Keychain.get("deviceToken") }
        set { Keychain.set("deviceToken", newValue) }
    }

    func send<T: Decodable>(_ method: String, _ path: String, _ body: [String: Any]? = nil, as: T.Type = T.self) async throws -> T {
        var req = URLRequest(url: Config.baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 20
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await run(req)
    }

    func uploadPhoto(_ jpeg: Data) async throws -> String {
        var req = URLRequest(url: Config.baseURL.appendingPathComponent("/api/kid/photo"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = jpeg
        let r: PhotoUpload = try await run(req)
        return r.key
    }

    /// A chore's "done right" photo, from a parent. Returns its key for the chart's Save.
    func uploadReferencePhoto(_ jpeg: Data) async throws -> String {
        var req = URLRequest(url: Config.baseURL.appendingPathComponent("/api/reference-photo"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = jpeg
        let r: PhotoUpload = try await run(req)
        return r.key
    }

    func photo(_ key: String) async throws -> Data {
        var req = URLRequest(url: Config.baseURL.appendingPathComponent("/api/photos/\(key)"))
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw APIError(message: "Photo not available.") }
        return data
    }

    private func run<T: Decodable>(_ req: URLRequest) async throws -> T {
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw APIError(message: "Can't reach the Family Control server. Check the internet connection.")
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw APIError(message: msg ?? "Server error (\(code)).", status: code)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError(message: "Unexpected reply from the server.")
        }
    }
}

// MARK: - Keychain (device token)

enum Keychain {
    private static let service = "net.sugarwatch.familycontrol"

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ account: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard let value else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}
