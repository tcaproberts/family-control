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
}

struct ChoreDTO: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    var needsPhoto: Bool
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

    enum CodingKeys: String, CodingKey { case id, kidId, date, items, status, note, decidedBy, createdAt, ai }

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
    }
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
    var apps: AppsDTO?
    var id: String { kid.id }
}

struct Settings: Codable, Hashable {
    var photoProof: Bool
    var aiMode: String          // off | backup | always
    var aiWaitMinutes: Int
    var standardChores: [String]? = nil   // the family's own chores, added to the built-in list (nil from older servers)
    var hiddenChores: [String]? = nil     // built-in or own chores left out of the "Add chore" menu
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
    var apps: AppsDTO?
    let settings: Settings
}

struct FamilyResponse: Codable {
    let kids: [KidView]
    let settings: Settings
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
            throw APIError(message: msg ?? "Server error (\(code)).")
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
