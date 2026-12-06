import FamilyControls
import Foundation
import ManagedSettings

/// Turns Screen Time shields on or off to match FamilyState.
enum Shields {
    static let store = ManagedSettingsStore()
    private static let selectionKey = "blockedSelection"

    /// The apps, categories, and websites a parent chose to block when locked.
    static func loadSelection() -> FamilyActivitySelection {
        guard let data = AppGroup.defaults.data(forKey: selectionKey),
              let sel = try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
        else { return FamilyActivitySelection() }
        return sel
    }

    static func saveSelection(_ selection: FamilyActivitySelection) {
        if let data = try? JSONEncoder().encode(selection) {
            AppGroup.defaults.set(data, forKey: selectionKey)
        }
    }

    static func apply(_ state: FamilyState) {
        guard state.lockReason() != nil else {
            store.clearAllSettings()
            return
        }
        let sel = loadSelection()
        store.shield.applications = sel.applicationTokens.isEmpty ? nil : sel.applicationTokens
        store.shield.applicationCategories = sel.categoryTokens.isEmpty ? nil : .specific(sel.categoryTokens)
        store.shield.webDomains = sel.webDomainTokens.isEmpty ? nil : sel.webDomainTokens
        store.shield.webDomainCategories = sel.categoryTokens.isEmpty ? nil : .specific(sel.categoryTokens)
    }
}
