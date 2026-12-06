import FamilyControls
import Foundation
import ManagedSettings

/// How the device is locked: block only the chosen apps, or block everything except the chosen apps.
enum LockMode: String, Codable, CaseIterable {
    case blockChosen, allowOnlyChosen
}

/// Turns Screen Time shields on or off to match FamilyState.
enum Shields {
    static let store = ManagedSettingsStore()
    private static let blockKey = "blockedSelection"
    private static let allowKey = "allowedSelection"
    private static let modeKey = "lockMode"

    static var mode: LockMode {
        get { AppGroup.defaults.string(forKey: modeKey).flatMap(LockMode.init) ?? .blockChosen }
        set { AppGroup.defaults.set(newValue.rawValue, forKey: modeKey) }
    }

    static func loadSelection(_ mode: LockMode = mode) -> FamilyActivitySelection {
        guard let data = AppGroup.defaults.data(forKey: mode == .blockChosen ? blockKey : allowKey),
              let sel = try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
        else { return FamilyActivitySelection() }
        return sel
    }

    static func saveSelection(_ selection: FamilyActivitySelection, _ mode: LockMode = mode) {
        if let data = try? JSONEncoder().encode(selection) {
            AppGroup.defaults.set(data, forKey: mode == .blockChosen ? blockKey : allowKey)
        }
    }

    static func apply(_ state: FamilyState) {
        guard state.lockReason() != nil else {
            store.clearAllSettings()
            return
        }
        let sel = loadSelection()
        switch mode {
        case .blockChosen:
            store.shield.applications = sel.applicationTokens.isEmpty ? nil : sel.applicationTokens
            store.shield.applicationCategories = sel.categoryTokens.isEmpty ? nil : .specific(sel.categoryTokens)
            store.shield.webDomains = sel.webDomainTokens.isEmpty ? nil : sel.webDomainTokens
            store.shield.webDomainCategories = sel.categoryTokens.isEmpty ? nil : .specific(sel.categoryTokens)
        case .allowOnlyChosen:
            // Everything is shielded except the chosen apps and websites. Phone and Settings are never blocked by iOS.
            store.shield.applications = nil
            store.shield.webDomains = nil
            store.shield.applicationCategories = .all(except: sel.applicationTokens)
            store.shield.webDomainCategories = .all(except: sel.webDomainTokens)
        }
    }
}
