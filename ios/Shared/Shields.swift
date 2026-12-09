import FamilyControls
import Foundation
import ManagedSettings

/// How the device is locked: block only the chosen apps, or block everything except the chosen apps.
enum LockMode: String, Codable, CaseIterable {
    case blockChosen, allowOnlyChosen
}

/// Turns Screen Time shields on or off to match FamilyState.
///
/// A kid's device has two app lists per mode, and locks with both together:
/// - picked on the kid's device itself (parent PIN screen), kept only on the device;
/// - picked on a parent phone, synced from the server.
enum Shields {
    static let store = ManagedSettingsStore()
    private static let blockKey = "blockedSelection"
    private static let allowKey = "allowedSelection"
    private static let remoteBlockKey = "parentBlockedSelection"
    private static let remoteAllowKey = "parentAllowedSelection"
    private static let modeKey = "lockMode"

    static var mode: LockMode {
        get { AppGroup.defaults.string(forKey: modeKey).flatMap(LockMode.init) ?? .blockChosen }
        set { AppGroup.defaults.set(newValue.rawValue, forKey: modeKey) }
    }

    // MARK: Encoding

    /// includeEntireCategory: when a whole category is ticked in the picker, its apps are also listed
    /// in applicationTokens. Without it, "Allow only chosen" ignored ticked categories
    /// (.all(except:) takes only app tokens), and the app count read 0 for category picks.
    static func withCategories(_ saved: FamilyActivitySelection?) -> FamilyActivitySelection {
        var sel = FamilyActivitySelection(includeEntireCategory: true)
        guard let saved else { return sel }
        sel.applicationTokens = saved.applicationTokens
        sel.categoryTokens = saved.categoryTokens
        sel.webDomainTokens = saved.webDomainTokens
        return sel
    }

    /// The server stores a selection as base64 JSON. Apple's tokens are opaque to everyone but iOS.
    static func encode(_ selection: FamilyActivitySelection) -> String? {
        try? JSONEncoder().encode(selection).base64EncodedString()
    }

    static func decode(_ base64: String?) -> FamilyActivitySelection? {
        guard let base64, let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
    }

    private static func read(_ key: String) -> FamilyActivitySelection? {
        guard let data = AppGroup.defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
    }

    private static func write(_ selection: FamilyActivitySelection?, _ key: String) {
        if let selection, let data = try? JSONEncoder().encode(selection) {
            AppGroup.defaults.set(data, forKey: key)
        } else {
            AppGroup.defaults.removeObject(forKey: key)
        }
    }

    // MARK: This device's own picks

    static func loadSelection(_ mode: LockMode = mode) -> FamilyActivitySelection {
        withCategories(read(mode == .blockChosen ? blockKey : allowKey))
    }

    static func saveSelection(_ selection: FamilyActivitySelection, _ mode: LockMode = mode) {
        write(selection, mode == .blockChosen ? blockKey : allowKey)
    }

    // MARK: Picks from a parent phone

    static func loadParentSelection(_ mode: LockMode = mode) -> FamilyActivitySelection {
        withCategories(read(mode == .blockChosen ? remoteBlockKey : remoteAllowKey))
    }

    static func saveParentSelection(_ selection: FamilyActivitySelection?, _ mode: LockMode) {
        write(selection, mode == .blockChosen ? remoteBlockKey : remoteAllowKey)
    }

    // MARK: Apply

    /// Only a paired kid device is ever shielded. A parent phone may have Screen Time permission
    /// (to show the app picker), and must never lock itself.
    static var isKidDevice: Bool { AppGroup.defaults.string(forKey: "role") == "kid" }

    /// `now` lets the Monitor look a few seconds ahead: the system can wake it a moment before a gate opens or closes.
    static func apply(_ state: FamilyState, now: Date = .now) {
        guard isKidDevice, state.lockReason(now: now) != nil else {
            store.clearAllSettings()
            return
        }
        let own = loadSelection(), parent = loadParentSelection()
        let apps = own.applicationTokens.union(parent.applicationTokens)
        let categories = own.categoryTokens.union(parent.categoryTokens)
        let sites = own.webDomainTokens.union(parent.webDomainTokens)
        switch mode {
        case .blockChosen:
            store.shield.applications = apps.isEmpty ? nil : apps
            store.shield.applicationCategories = categories.isEmpty ? nil : .specific(categories)
            store.shield.webDomains = sites.isEmpty ? nil : sites
            store.shield.webDomainCategories = categories.isEmpty ? nil : .specific(categories)
        case .allowOnlyChosen:
            // Everything is shielded except the chosen apps and websites. Phone and Settings are never blocked by iOS.
            store.shield.applications = nil
            store.shield.webDomains = nil
            store.shield.applicationCategories = .all(except: apps)
            store.shield.webDomainCategories = .all(except: sites)
        }
    }
}
