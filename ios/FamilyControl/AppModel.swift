import CryptoKit
import FamilyControls
import Foundation
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    @Published var state: FamilyState {
        didSet {
            guard state != oldValue else { return }
            StateStore.save(state)
            Shields.apply(state)
        }
    }
    @Published var selection: FamilyActivitySelection {
        didSet {
            Shields.saveSelection(selection)
            Shields.apply(state)
        }
    }
    @Published var authStatus: AuthorizationStatus = AuthorizationCenter.shared.authorizationStatus
    @Published var lastError: String?

    init() {
        var s = StateStore.load()
        s.resetIfNewDay()
        state = s
        selection = Shields.loadSelection()
        StateStore.save(s)
        Shields.apply(s)
    }

    /// Re-read state the Monitor extension may have changed while the app was closed.
    func refresh() {
        var s = StateStore.load()
        s.resetIfNewDay()
        state = s
        authStatus = AuthorizationCenter.shared.authorizationStatus
    }

    // MARK: Setup

    /// `.child` needs a child account in Family Sharing; a parent approves on the kid's device.
    /// `.individual` is for testing on an adult's own device.
    func authorize(child: Bool) async {
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: child ? .child : .individual)
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            try Schedules.startBedtime(state)
            lastError = nil
        } catch {
            let ns = error as NSError
            lastError = "\(error.localizedDescription) (\(ns.domain) \(ns.code))"
        }
        authStatus = AuthorizationCenter.shared.authorizationStatus
    }

    // MARK: Kid actions

    func toggle(_ chore: Chore) {
        guard let i = state.chores.firstIndex(where: { $0.id == chore.id }) else { return }
        state.chores[i].done.toggle()
        if !state.allChoresDone { state.requestPending = false }
    }

    func askForApproval() { state.requestPending = true }

    // MARK: Parent actions

    func approve() {
        state.approved = true
        state.requestPending = false
    }

    func sendBack() {
        state.approved = false
        state.requestPending = false
    }

    func pause(minutes: Int?) {
        do {
            if let minutes {
                try Schedules.startPause(minutes: minutes)
                state.pausedUntil = Date.now.addingTimeInterval(TimeInterval(max(minutes, 15) * 60))
                state.pausedIndefinitely = false
            } else {
                Schedules.stopPause()
                state.pausedUntil = nil
                state.pausedIndefinitely = true
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func resume() {
        Schedules.stopPause()
        state.pausedUntil = nil
        state.pausedIndefinitely = false
    }

    func lockNow() { state.startNewDay() }

    func addChore(_ title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        state.chores.append(Chore(title: t))
    }

    func deleteChores(at offsets: IndexSet) { state.chores.remove(atOffsets: offsets) }

    func saveBedtime(start: DateComponents, end: DateComponents) {
        state.bedtimeStart = start
        state.bedtimeEnd = end
        do {
            try Schedules.startBedtime(state)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Parent PIN (local only; the server-side parent approval comes later)

    private let pinKey = "parentPinHash"
    var hasPin: Bool { AppGroup.defaults.string(forKey: pinKey) != nil }

    private func hash(_ pin: String) -> String {
        SHA256.hash(data: Data(("familycontrol:" + pin).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func setPin(_ pin: String) { AppGroup.defaults.set(hash(pin), forKey: pinKey) }
    func checkPin(_ pin: String) -> Bool { AppGroup.defaults.string(forKey: pinKey) == hash(pin) }
}
