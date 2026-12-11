import ManagedSettings
import ManagedSettingsUI
import UIKit

/// The screen a kid sees when opening a blocked app.
class ShieldConfig: ShieldConfigurationDataSource {
    override func configuration(shielding application: Application) -> ShieldConfiguration { make() }

    override func configuration(shielding application: Application, in category: ActivityCategory) -> ShieldConfiguration { make() }

    override func configuration(shielding webDomain: WebDomain) -> ShieldConfiguration { make() }

    override func configuration(shielding webDomain: WebDomain, in category: ActivityCategory) -> ShieldConfiguration { make() }

    private func text(for reason: LockReason?) -> (String, String, String) {
        switch reason {
        case .bedtime: return ("Bedtime", "Screens are off for the night. See you in the morning.", "moon.stars.fill")
        case .paused: return ("Screens paused", "A parent paused screens for family time.", "pause.circle.fill")
        case .routine:
            let gate = StateStore.load().currentGate()?.title ?? "Routine"
            return ("\(gate) chores first", "Open Family Control, finish this routine's chores, and send them.", "checklist")
        case .timeUp: return (DailyTime.isTablet ? "PC and iPad time is up" : "Screen time is up", "That's your \(DailyTime.poolName) for today. Your apps unlock again tomorrow.", "hourglass")
        default: return ("Chores first", "Finish your chores in Family Control, then ask a parent to approve.", "checklist")
        }
    }

    private func make() -> ShieldConfiguration {
        let (title, body, symbol) = text(for: StateStore.load().lockReason())
        return ShieldConfiguration(
            backgroundBlurStyle: .systemMaterial,
            backgroundColor: nil,
            icon: UIImage(systemName: symbol),
            title: ShieldConfiguration.Label(text: title, color: .label),
            subtitle: ShieldConfiguration.Label(text: body, color: .secondaryLabel),
            primaryButtonLabel: ShieldConfiguration.Label(text: "OK", color: .white),
            primaryButtonBackgroundColor: .systemBlue,
            secondaryButtonLabel: nil)
    }
}
