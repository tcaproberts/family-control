import CryptoKit
import FamilyControls
import Foundation
import StoreKit
import UIKit
import UserNotifications

enum DeviceRole: String { case parent, kid }

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // Who this device is.
    @Published private(set) var role: DeviceRole? = AppGroup.defaults.string(forKey: "role").flatMap(DeviceRole.init)
    @Published private(set) var deviceName: String = AppGroup.defaults.string(forKey: "deviceName") ?? ""

    // Parent phone.
    @Published var family: FamilyResponse?

    // Kid device.
    @Published var kidState: KidStateResponse?
    @Published var state: FamilyState {
        didSet {
            guard state != oldValue else { return }
            StateStore.save(state)
            if role == .kid { Shields.apply(state) }
        }
    }
    /// Apps picked on this kid device itself (behind the parent PIN). Locked together with the
    /// apps a parent picks on their phone.
    @Published var selection: FamilyActivitySelection {
        didSet {
            Shields.saveSelection(selection, lockMode)
            if role == .kid {
                Shields.apply(state)
                DailyTime.sync(state)
                reportDeviceApps()
            }
        }
    }
    /// Health and safety apps that never lock on this kid device (picked here, behind the parent PIN).
    @Published var alwaysAllowed: FamilyActivitySelection = Shields.loadAlways() {
        didSet {
            Shields.saveAlways(alwaysAllowed)
            if role == .kid {
                Shields.apply(state)
                DailyTime.sync(state)
                reportDeviceApps()
                Task { await reportHealth() }
            }
        }
    }
    /// Block the chosen apps, or allow only the chosen apps. Each mode keeps its own list.
    /// The server holds the mode for each kid, so a parent phone can change it too.
    @Published var lockMode: LockMode = Shields.mode {
        didSet {
            guard lockMode != oldValue else { return }
            Shields.mode = lockMode
            selection = Shields.loadSelection(lockMode)
            if role == .kid && !applyingServer { reportDeviceApps(mode: lockMode) }
        }
    }
    private var applyingServer = false

    // Parent phone: Face ID before opening the dashboard (optional).
    @Published var requireFaceID: Bool = AppGroup.defaults.bool(forKey: "requireFaceID") {
        didSet { AppGroup.defaults.set(requireFaceID, forKey: "requireFaceID") }
    }
    @Published var faceIDUnlocked = false
    @Published var authStatus: AuthorizationStatus = AuthorizationCenter.shared.authorizationStatus
    @Published var uploading: Set<String> = []

    @Published var lastError: String?
    @Published var busy = false

    private init() {
        var s = StateStore.load()
        s.resetIfNewDay()
        state = s
        selection = Shields.loadSelection()
        StateStore.save(s)
        if role == .kid { Shields.apply(s) }
    }

    // MARK: Pairing

    func pair(code: String, as wanted: DeviceRole) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            API.shared.token = nil
            let r: PairResponse = try await API.shared.send("POST", "/api/pair",
                ["code": code, "deviceName": UIDevice.current.name])
            guard r.role == wanted.rawValue else {
                lastError = wanted == .kid ? "That's a parent code. Make a kid code in the parent app." : "That's a kid code. Use a parent code here."
                return false
            }
            API.shared.token = r.token
            role = wanted
            deviceName = r.kid?.name ?? r.name
            AppGroup.defaults.set(wanted.rawValue, forKey: "role")
            AppGroup.defaults.set(deviceName, forKey: "deviceName")
            lastError = nil
            registerForPush()
            await refresh()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func unpair() async {
        _ = try? await API.shared.send("DELETE", "/api/device", as: OK.self)
        API.shared.token = nil
        AppGroup.defaults.removeObject(forKey: "role")
        role = nil
        family = nil
        kidState = nil
        if authStatus == .approved {
            Shields.store.clearAllSettings()
        }
    }

    // MARK: Refresh

    func refresh() async {
        authStatus = AuthorizationCenter.shared.authorizationStatus
        switch role {
        case .parent:
            do {
                family = try await API.shared.send("GET", "/api/family")
                lastError = nil
            } catch { lastError = error.localizedDescription }
        case .kid:
            var s = StateStore.load()   // the Monitor extension may have changed it
            s.resetIfNewDay()
            do {
                let k: KidStateResponse = try await API.shared.send("GET", "/api/kid/state")
                kidState = k
                apply(k, to: &s)
                lastError = nil
            } catch { lastError = error.localizedDescription }
            state = s
            // Apply the locks even when nothing changed in memory: the Monitor extension or a
            // background wake may have left the shields out of step with the saved state, and
            // the parent's app lists may have changed.
            if authStatus == .approved {
                Shields.apply(s)
                DailyTime.sync(s)   // the apps that lock, or the limit, may have changed
            }
            await reportHealth()
            await reportUsage()
        case nil:
            break
        }
    }

    private func apply(_ k: KidStateResponse, to s: inout FamilyState) {
        // Approval, pause, Day Pass, bedtime, and routine gates: the same code the push handlers
        // and the NotificationService extension use (Shared/LockSync.swift).
        let on = k.routine?.on == true
        let lock = ServerLock(
            date: k.date,
            approved: k.approved,
            pauseIndefinite: k.pause.indefinite,
            pauseUntil: k.pause.untilDate,
            pauseFrom: k.pause.fromDate,
            dayPassActive: k.dayPass?.active == true,
            dayPassSkipsBedtime: k.dayPass?.skipBedtime == true,
            bedtime: ServerLock.Bedtime(
                start: k.kid.bedtimeStart.flatMap(FamilyState.components),
                end: k.kid.bedtimeEnd.flatMap(FamilyState.components),
                weekendStart: k.kid.weekendBedtimeStart.flatMap(FamilyState.components),
                weekendEnd: k.kid.weekendBedtimeEnd.flatMap(FamilyState.components)),
            reminders: k.kid.reminders,
            routine: ServerLock.Routine(on: on, windows: on ? (k.routine?.windows ?? []) : [],
                                        fallback: on ? k.routine?.fallbackWeek : nil),
            time: k.screenTime.map { t in
                ServerLock.Time(daily: t.dailyMinutes, allowance: t.allowance,
                                tablet: t.screens.map { ServerLock.Time.Pool(daily: $0.dailyMinutes, allowance: $0.ipadAllowance) })
            })
        LockSync.merge(lock, into: &s, authorized: authStatus == .approved)
        LockSync.noteServerTime(k.serverTime.flatMap(ISO.parse))
        if let apps = k.apps { applyApps(apps) }
        // A sent-back request clears the photos that need retaking.
        if let sub = k.submission, sub.status == "sent_back" {
            for item in sub.items where item.duplicate == true { s.photoKeys[item.choreId] = nil }
        }
    }

    // MARK: Kid device

    /// `.child` needs a child account in Family Sharing; a parent approves on the kid's device.
    /// `.individual` is for testing on an adult's own device.
    func authorize(child: Bool) async {
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: child ? .child : .individual)
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            try Schedules.startBedtime(state)
            Schedules.startGates(state)
            DailyTime.sync(state)
            lastError = nil
        } catch {
            let ns = error as NSError
            lastError = "\(error.localizedDescription) (\(ns.domain) \(ns.code))"
        }
        authStatus = AuthorizationCenter.shared.authorizationStatus
        if role == .kid { Shields.apply(state) }
    }

    /// Take the lock mode and the parent-picked app lists from the server.
    private func applyApps(_ apps: AppsDTO) {
        for m in LockMode.allCases {
            Shields.saveParentSelection(Shields.decode(apps.list(m)), m)
        }
        // A parent cleared the apps picked on this device.
        let seq = apps.clearSeq ?? 0
        let seen = AppGroup.defaults.integer(forKey: "deviceClearSeq")
        if seq > seen {
            AppGroup.defaults.set(seq, forKey: "deviceClearSeq")
            for m in LockMode.allCases { Shields.saveSelection(FamilyActivitySelection(), m) }
            selection = Shields.loadSelection(lockMode)
        } else if seq < seen {
            AppGroup.defaults.set(seq, forKey: "deviceClearSeq")   // the kid was re-created on the server
        }
        if apps.updatedAt == nil {
            // Nobody has set this kid's apps on the server yet: keep this device's mode and send it up.
            reportDeviceApps(mode: lockMode)
        } else {
            applyingServer = true
            lockMode = apps.lockMode
            applyingServer = false
            if apps.onDevice == nil && !Self.counts(selection).isEmpty { reportDeviceApps() }
        }
        // Keep the parent's view of the always-allowed list current (a remote clear resets the counts).
        if (apps.onDevice?["always"] ?? AppCounts()) != Self.counts(Shields.loadAlways()) {
            reportDeviceApps()
        }
    }

    /// Tell the server how much standard screen time this device has used today, for the parent app.
    /// Sent when the count has changed since the last report.
    func reportUsage() async {
        guard role == .kid, DailyTime.counting(state) else { return }
        let date = FamilyState.dateString(.now), used = state.usedToday()
        let key = "\(date)|\(used)"
        guard AppGroup.defaults.string(forKey: "usageReported") != key else { return }
        do {
            let _: OK = try await API.shared.send("POST", "/api/kid/usage",
                                                  ["date": date, "minutes": used, "device": DailyTime.deviceKind])
            AppGroup.defaults.set(key, forKey: "usageReported")
        } catch {}
    }

    // MARK: Health check (kid device)

    /// What the server's health check can't see for itself: Screen Time permission, how many apps
    /// are on the never-lock list, and which build this is (TestFlight builds stop opening 90 days
    /// after upload). Sent when something changes, and otherwise every few hours.
    func reportHealth() async {
        guard role == .kid else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let screenTime: String
        switch AuthorizationCenter.shared.authorizationStatus {
        case .approved: screenTime = "approved"
        case .denied: screenTime = "denied"
        case .notDetermined: screenTime = "notDetermined"
        @unknown default: screenTime = "unknown"
        }
        let a = Self.counts(Shields.loadAlways())
        var body: [String: Any] = [
            "platform": "ios",
            "model": UIDevice.current.model,
            "appVersion": info["CFBundleShortVersionString"] as? String ?? "",
            "build": info["CFBundleVersion"] as? String ?? "",
            "testFlight": await Self.isTestFlight(),
            "screenTime": screenTime,
            "always": ["apps": a.apps, "categories": a.categories, "sites": a.sites],
        ]
        if let date = info["FCBuildDate"] as? String, !date.isEmpty { body["buildDate"] = date }
        // Where the last lock push got to on this phone (see PushTrace). Changes with every push, so
        // the next app open after a test sends a fresh report.
        if let p = PushTrace.last() { body["lastPush"] = p }

        let d = AppGroup.defaults
        let fingerprint = (try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        let sentAt = d.object(forKey: "healthSentAt") as? Date ?? .distantPast
        guard fingerprint != d.string(forKey: "healthSent") || Date().timeIntervalSince(sentAt) > 6 * 3600 else { return }
        do {
            let _: OK = try await API.shared.send("POST", "/api/kid/health", body)
            d.set(fingerprint, forKey: "healthSent")
            d.set(Date(), forKey: "healthSentAt")
        } catch {
            // The next refresh tries again. Not shown to the kid.
        }
    }

    /// TestFlight installs run in the App Store's sandbox environment.
    private static func isTestFlight() async -> Bool {
        guard let result = try? await AppTransaction.shared else { return false }
        switch result {
        case .verified(let t), .unverified(let t, _): return t.environment == .sandbox
        }
    }

    static func counts(_ s: FamilyActivitySelection) -> AppCounts {
        AppCounts(apps: s.applicationTokens.count, categories: s.categoryTokens.count, sites: s.webDomainTokens.count)
    }

    /// Tell the server how many apps were picked on this device (so parents see them), and the
    /// lock mode when it was changed here.
    private func reportDeviceApps(mode: LockMode? = nil) {
        var counts: [String: Any] = [:]
        for m in LockMode.allCases {
            let c = Self.counts(Shields.loadSelection(m))
            counts[m == .blockChosen ? "block" : "allow"] = ["apps": c.apps, "categories": c.categories, "sites": c.sites]
        }
        let a = Self.counts(Shields.loadAlways())
        counts["always"] = ["apps": a.apps, "categories": a.categories, "sites": a.sites]
        var body: [String: Any] = ["counts": counts]
        if let mode { body["mode"] = mode.rawValue }
        Task {
            do {
                let _: KidStateResponse = try await API.shared.send("PUT", "/api/kid/apps", body)
            } catch { lastError = error.localizedDescription }
        }
    }

    func isDone(_ chore: ChoreDTO) -> Bool { state.doneIds.contains(chore.id) }

    func toggle(_ chore: ChoreDTO) { toggle(id: chore.id) }

    func toggle(id: String) {
        if let i = state.doneIds.firstIndex(of: id) {
            state.doneIds.remove(at: i)
        } else {
            state.doneIds.append(id)
        }
    }

    // MARK: Routine gates (kid device)

    var routine: RoutineViewDTO? { kidState?.routine?.on == true ? kidState?.routine : nil }

    func isDone(_ c: GateChoreDTO) -> Bool { c.done || state.doneIds.contains(c.id) }

    func gateReady(_ gate: GateDTO) -> Bool {
        let left = gate.chores.filter { !$0.done }
        return !left.isEmpty && left.allSatisfy { isDone($0) && ($0.approval != "photo" || state.photoKeys[$0.id] != nil) }
    }

    func attachPhoto(_ image: UIImage, toGateChore id: String) async {
        guard let jpeg = image.resizedJPEG(maxSide: 1280, quality: 0.6) else { return }
        uploading.insert(id)
        defer { uploading.remove(id) }
        do {
            state.photoKeys[id] = try await API.shared.uploadPhoto(jpeg)
            if !state.doneIds.contains(id) { state.doneIds.append(id) }
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    /// Send a routine's chores. Self-check and photo chores unlock right away; parent-approve ones wait.
    func submit(gate: GateDTO) async {
        busy = true
        defer { busy = false }
        let items: [[String: Any]] = gate.chores.filter { !$0.done }.map { c in
            var d: [String: Any] = ["choreId": c.id]
            if let k = state.photoKeys[c.id] { d["photoKey"] = k }
            return d
        }
        do {
            let _: OK = try await API.shared.send("POST", "/api/kid/submit", ["slot": gate.slot, "items": items])
            lastError = nil
        } catch { lastError = error.localizedDescription }
        await refresh()
    }

    func photoNeeded(_ chore: ChoreDTO) -> Bool { (kidState?.settings.photoProof ?? false) && chore.needsPhoto }

    func attachPhoto(_ image: UIImage, to chore: ChoreDTO) async {
        guard let jpeg = image.resizedJPEG(maxSide: 1280, quality: 0.6) else { return }
        uploading.insert(chore.id)
        defer { uploading.remove(chore.id) }
        do {
            let key = try await API.shared.uploadPhoto(jpeg)
            state.photoKeys[chore.id] = key
            if !state.doneIds.contains(chore.id) { state.doneIds.append(chore.id) }
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    var readyToSend: Bool {
        guard let chores = kidState?.chores, !chores.isEmpty else { return false }
        return chores.allSatisfy { isDone($0) && (!photoNeeded($0) || state.photoKeys[$0.id] != nil) }
    }

    func submit() async {
        guard let chores = kidState?.chores else { return }
        busy = true
        defer { busy = false }
        let items: [[String: Any]] = chores.map { c in
            var d: [String: Any] = ["choreId": c.id]
            if let k = state.photoKeys[c.id] { d["photoKey"] = k }
            return d
        }
        do {
            let _: OK = try await API.shared.send("POST", "/api/kid/submit", ["items": items])
            lastError = nil
        } catch { lastError = error.localizedDescription }
        await refresh()
    }

    // MARK: Parent phone

    private func parentCall(_ method: String, _ path: String, _ body: [String: Any]? = nil) async {
        busy = true
        defer { busy = false }
        do {
            let _: OK = try await API.shared.send(method, path, body)
            lastError = nil
        } catch { lastError = error.localizedDescription }
        await refresh()
    }

    nonisolated static let bonusMinutes = 5

    /// bonus: extra minutes for a good attitude ("Approve +5 min").
    func decide(_ sub: Submission, approve: Bool, note: String? = nil, bonus: Int = 0) async {
        await decide(id: sub.id, approve: approve, note: note, bonus: bonus)
    }

    func decide(id: String, approve: Bool, note: String? = nil, bonus: Int = 0) async {
        var b: [String: Any] = ["decision": approve ? "approve" : "send_back"]
        if let note, !note.isEmpty { b["note"] = note }
        if approve && bonus > 0 { b["bonusMinutes"] = bonus }
        await parentCall("POST", "/api/submissions/\(id)/decide", b)
    }

    func overrule(_ sub: Submission, approve: Bool, note: String? = nil) async {
        await overrule(id: sub.id, approve: approve, note: note)
    }

    func overrule(id: String, approve: Bool, note: String? = nil) async {
        var b: [String: Any] = ["decision": approve ? "approve" : "send_back"]
        if let note, !note.isEmpty { b["note"] = note }
        await parentCall("POST", "/api/submissions/\(id)/overrule", b)
    }

    // MARK: Routines (parent phone)

    /// Replaces all of a kid's routine times (every slot and day type).
    func setRoutines(kidId: String, _ routines: [RoutineConfigDTO]) async {
        await parentCall("PUT", "/api/kids/\(kidId)/routines", ["routines": routines.map(\.json)])
    }

    func addRoutineChore(kidId: String, title: String, slot: String, approval: String, carry: Bool, dayTypes: [String]) async {
        await parentCall("POST", "/api/kids/\(kidId)/chores",
                         ["title": title, "slot": slot, "approval": approval, "carry": carry, "dayTypes": dayTypes])
    }

    func updateRoutineChore(_ chore: ChoreDTO, approval: String? = nil, carry: Bool? = nil, dayTypes: [String]? = nil) async {
        var b: [String: Any] = [:]
        if let approval { b["approval"] = approval }
        if let carry { b["carry"] = carry }
        if let dayTypes { b["dayTypes"] = dayTypes }
        await parentCall("PATCH", "/api/chores/\(chore.id)", b)
    }

    func saveShared(_ c: SharedChoreDTO, isNew: Bool) async {
        let b: [String: Any] = ["title": c.title, "slot": c.slot, "dayTypes": c.dayTypes, "approval": c.approval,
                                "carry": c.carry, "kidIds": c.kidIds, "weekdays": c.weekdays ?? NSNull()]
        await parentCall(isNew ? "POST" : "PATCH", isNew ? "/api/shared-chores" : "/api/shared-chores/\(c.id)", b)
    }

    func deleteShared(_ c: SharedChoreDTO) async { await parentCall("DELETE", "/api/shared-chores/\(c.id)") }

    /// kidId nil = back to the weekly rotation.
    func swapShared(_ c: SharedChoreDTO, to kidId: String?) async {
        await parentCall("POST", "/api/shared-chores/\(c.id)/swap", ["kidId": kidId ?? NSNull()])
    }

    /// The chore chart's Save: every change in one call, so each kid gets one "Chores updated" push.
    /// add: kidId, title, slot ("daily" = the daily list), approval, carry, dayTypes. update: id plus the
    /// fields that change. remove: chore ids. reminders: each changed kid's whole bedtime reminder list.
    /// Returns true when everything saved. A server without the chart endpoint gets the same changes one
    /// call at a time; the chart's rows then aren't kept.
    func saveChoreChart(add: [[String: Any]], update: [[String: Any]], remove: [String], shared: [SharedRotation],
                        reminders: [(kidId: String, list: [String])], rows: [ChoreRowDTO]) async -> Bool {
        busy = true
        defer { busy = false }
        let body: [String: Any] = [
            "add": add, "update": update, "remove": remove,
            "shared": shared.map { ["id": $0.id, "kidIds": $0.kidIds] },
            "reminders": reminders.map { ["kidId": $0.kidId, "list": $0.list] },
            "rows": rows.map { ["title": $0.title, "slot": $0.slot] },
        ]
        var ok = true
        do {
            let _: OK = try await API.shared.send("POST", "/api/chore-chart", body)
            lastError = nil
        } catch let e as APIError where e.status == 404 {
            do {
                for id in remove { let _: OK = try await API.shared.send("DELETE", "/api/chores/\(id)") }
                for u in update {
                    guard let id = u["id"] as? String else { continue }
                    var b = u
                    b["id"] = nil
                    let _: OK = try await API.shared.send("PATCH", "/api/chores/\(id)", b)
                }
                for a in add {
                    guard let kidId = a["kidId"] as? String else { continue }
                    var b = a
                    b["kidId"] = nil
                    if b["slot"] as? String == "daily" {
                        b["slot"] = nil
                        b["needsPhoto"] = (b["approval"] as? String) == "photo"
                    }
                    let _: OK = try await API.shared.send("POST", "/api/kids/\(kidId)/chores", b)
                }
                for r in shared {
                    let _: OK = try await API.shared.send("PATCH", "/api/shared-chores/\(r.id)", ["kidIds": r.kidIds])
                }
                for r in reminders {
                    let _: OK = try await API.shared.send("PATCH", "/api/kids/\(r.kidId)", ["reminders": r.list])
                }
                lastError = nil
            } catch {
                lastError = error.localizedDescription
                ok = false
            }
        } catch {
            lastError = error.localizedDescription
            ok = false
        }
        await refresh()
        return ok
    }

    /// Keeps the chore chart's rows on the server, quietly (no pushes, no error shown; older servers ignore it).
    func keepChoreRows(_ rows: [ChoreRowDTO]) async {
        let _: OK? = try? await API.shared.send("POST", "/api/chore-chart", ["rows": rows.map { ["title": $0.title, "slot": $0.slot] }])
    }

    /// dayType nil = automatic (calendar, weekend, or school day).
    func setDayType(_ dayType: String?) async {
        await parentCall("PUT", "/api/day-type", ["dayType": dayType ?? NSNull()])
    }

    /// Health check: warn the parents when one of this kid's iPhones or iPads has nothing on its
    /// never-lock list (for medical apps like Loop and Dexcom).
    func setNeverLockCheck(kidId: String, on: Bool) async {
        await parentCall("PATCH", "/api/kids/\(kidId)", ["neverLockCheck": on])
    }

    /// Phone screen time a day once chores are done (0 = no daily limit).
    func setDailyMinutes(kidId: String, _ minutes: Int) async {
        await parentCall("PATCH", "/api/kids/\(kidId)", ["dailyMinutes": minutes])
    }

    /// PC and iPad screen time a day, shared between them (0 = no daily limit).
    func setScreensMinutes(kidId: String, _ minutes: Int) async {
        await parentCall("PATCH", "/api/kids/\(kidId)", ["screensMinutes": minutes])
    }

    /// Add minutes to a kid's screen time today: pool "phone" or "screens" (the PC and iPad).
    func addScreenTime(kidId: String, minutes: Int, pool: String) async {
        await parentCall("POST", "/api/kids/\(kidId)/time", ["minutes": minutes, "pool": pool])
    }

    // MARK: Anytime chores (optional; each earns its own minutes once a parent approves)

    func addAnytime(kidId: String, title: String, minutes: Int) async {
        await parentCall("POST", "/api/kids/\(kidId)/anytime", ["title": title, "minutes": minutes])
    }

    func setAnytimeMinutes(_ chore: AnytimeChoreDTO, _ minutes: Int) async {
        await parentCall("PATCH", "/api/anytime/\(chore.id)", ["minutes": minutes])
    }

    func deleteAnytime(_ chore: AnytimeChoreDTO) async {
        await parentCall("DELETE", "/api/anytime/\(chore.id)")
    }

    func decideAnytime(id: String, approve: Bool, note: String? = nil) async {
        var b: [String: Any] = ["decision": approve ? "approve" : "send_back"]
        if let note, !note.isEmpty { b["note"] = note }
        await parentCall("POST", "/api/anytime-done/\(id)/decide", b)
    }

    /// Anytime chores waiting for a parent.
    var pendingAnytime: [(KidView, AnytimeDoneDTO)] {
        (family?.kids ?? []).flatMap { k in
            (k.anytime?.requests ?? []).filter { $0.status == "pending" }.map { (k, $0) }
        }
    }

    /// The kid's "I did it" on an anytime chore. It never affects unlocking.
    func doAnytime(_ chore: AnytimeChoreDTO) async {
        busy = true
        defer { busy = false }
        do {
            let _: OK = try await API.shared.send("POST", "/api/kid/anytime", ["choreId": chore.id])
            lastError = nil
        } catch { lastError = error.localizedDescription }
        await refresh()
    }

    func setPenalties(kidId: String, late: Int?, missed: Int?) async {
        await parentCall("PATCH", "/api/kids/\(kidId)", ["penaltyLate": late ?? NSNull(), "penaltyMissed": missed ?? NSNull()])
    }

    /// Routine requests waiting for a parent (a parent-approve chore, like homework).
    var pendingRoutineRequests: [(KidView, GateDTO)] {
        (family?.kids ?? []).flatMap { k in
            (k.routine?.gates ?? []).filter { $0.submission?.status == "pending" }.map { (k, $0) }
        }
    }

    func setLocked(_ kid: KidInfo, locked: Bool) async {
        await parentCall("POST", "/api/kids/\(kid.id)/\(locked ? "lock" : "unlock")")
    }

    /// Lock Now (inMinutes = nil) or Lock In a countdown. minutes = nil pauses until resumed.
    /// kidId = nil means everyone.
    func pause(minutes: Int?, inMinutes: Int? = nil, kidId: String? = nil) async {
        var b: [String: Any] = [:]
        if let minutes { b["minutes"] = minutes }
        if let inMinutes { b["inMinutes"] = inMinutes }
        if let kidId { b["kidId"] = kidId }
        await parentCall("POST", "/api/pause", b)
    }

    /// Adds 5 minutes to a running Lock In countdown.
    func extendCountdown(kidId: String? = nil) async {
        await parentCall("POST", "/api/pause/extend", kidId.map { ["kidId": $0] } ?? [:])
    }

    /// Day Pass: no chores today. skipBedtime also skips tonight's bedtime lock (until midnight).
    func dayPass(kidId: String? = nil, skipBedtime: Bool) async {
        var b: [String: Any] = ["skipBedtime": skipBedtime]
        if let kidId { b["kidId"] = kidId }
        await parentCall("POST", "/api/day-pass", b)
    }

    func endDayPass(kidId: String? = nil) async {
        var b: [String: Any] = ["cancel": true]
        if let kidId { b["kidId"] = kidId }
        await parentCall("POST", "/api/day-pass", b)
    }

    func resume(kidId: String? = nil) async {
        await parentCall("POST", "/api/resume", kidId.map { ["kidId": $0] } ?? [:])
    }

    /// Which apps lock on a kid's devices. Pass only what changes; a list of nil leaves it as is.
    func setApps(kidId: String, mode: LockMode? = nil, list: FamilyActivitySelection? = nil, for listMode: LockMode? = nil,
                 clearDevice: Bool = false) async {
        var b: [String: Any] = [:]
        if let mode { b["mode"] = mode.rawValue }
        if let list, let listMode {
            let empty = list.applicationTokens.isEmpty && list.categoryTokens.isEmpty && list.webDomainTokens.isEmpty
            b[listMode == .blockChosen ? "block" : "allow"] = empty ? NSNull() : (Shields.encode(list) ?? NSNull())
        }
        if clearDevice { b["clearDevice"] = true }
        guard !b.isEmpty else { return }
        await parentCall("PUT", "/api/kids/\(kidId)/apps", b)
    }

    /// Apple's app picker needs Screen Time permission on the phone that shows it. On a parent phone
    /// this only allows the picker: Shields.apply never locks a device that isn't paired as a kid,
    /// and no bedtime schedule is started here.
    func allowPickerOnParentPhone() async -> Bool {
        if authStatus == .approved { return true }
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
            lastError = nil
        } catch {
            let ns = error as NSError
            lastError = "Screen Time permission is needed to choose apps. \(error.localizedDescription) (\(ns.domain) \(ns.code))"
        }
        authStatus = AuthorizationCenter.shared.authorizationStatus
        return authStatus == .approved
    }

    var anyPaused: Bool { family?.kids.contains { $0.pause.isActive } ?? false }
    /// The soonest Lock In countdown end, if one is running.
    var countdownEnd: Date? {
        family?.kids.filter { $0.pause.isCountingDown }.compactMap { $0.pause.fromDate }.min()
    }
    var anyDayPass: Bool { family?.kids.contains { $0.dayPass?.active == true } ?? false }

    func addKid(_ name: String) async { await parentCall("POST", "/api/kids", ["name": name]) }

    /// lockUntilDone: the kid was already unlocked today, so lock again until the new chore is approved.
    func addChore(kidId: String, title: String, needsPhoto: Bool, lockUntilDone: Bool = false) async {
        await parentCall("POST", "/api/kids/\(kidId)/chores", ["title": title, "needsPhoto": needsPhoto])
        if lockUntilDone { await parentCall("POST", "/api/kids/\(kidId)/lock") }
    }

    func setNeedsPhoto(_ chore: ChoreDTO, _ on: Bool) async {
        await parentCall("PATCH", "/api/chores/\(chore.id)", ["needsPhoto": on])
    }

    func deleteChore(_ chore: ChoreDTO) async { await parentCall("DELETE", "/api/chores/\(chore.id)") }

    /// weekend = nil means Friday and Saturday nights use the school-night times.
    /// Bedtime reminders are saved from the chore chart, so this leaves them alone.
    func setBedtime(kidId: String, start: String, end: String, weekend: (String, String)?) async {
        await parentCall("PATCH", "/api/kids/\(kidId)", [
            "bedtimeStart": start, "bedtimeEnd": end,
            "weekendBedtimeStart": weekend?.0 ?? NSNull(), "weekendBedtimeEnd": weekend?.1 ?? NSNull(),
        ])
    }

    func saveSettings(_ s: Settings) async {
        var b: [String: Any] = ["photoProof": s.photoProof, "aiMode": s.aiMode, "aiWaitMinutes": s.aiWaitMinutes,
                                "standardChores": s.standardChores ?? [], "hiddenChores": s.hiddenChores ?? []]
        if let u = s.noSchoolIcsUrl { b["noSchoolIcsUrl"] = u }
        if let m = s.penaltyLateMinutes { b["penaltyLateMinutes"] = m }
        if let m = s.penaltyMissedMinutes { b["penaltyMissedMinutes"] = m }
        await parentCall("PUT", "/api/settings", b)
    }

    func makeCode(kidId: String?, parentName: String? = nil) async -> CodeResponse? {
        do {
            let body: [String: Any] = kidId.map { ["role": "kid", "kidId": $0] } ?? ["role": "parent", "name": parentName ?? "Parent"]
            return try await API.shared.send("POST", "/api/pair-codes", body)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    var pendingRequests: [(KidView, Submission)] {
        (family?.kids ?? []).compactMap { k in
            guard let s = k.submission, s.status == "pending" else { return nil }
            return (k, s)
        }
    }

    // MARK: Push

    func registerForPush() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            // Register even if notifications were declined: silent pushes still wake the app,
            // which is how a kid's phone hears about Lock Now, approvals, and bedtime changes.
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func savePushToken(_ token: Data) async {
        guard role != nil else { return }
        let hex = token.map { String(format: "%02x", $0) }.joined()
        _ = try? await API.shared.send("PUT", "/api/device/push", ["apnsToken": hex, "env": Self.apnsEnvironment], as: OK.self)
    }

    /// Development builds carry a provisioning profile with aps-environment "development";
    /// TestFlight and App Store builds have no embedded profile.
    static var apnsEnvironment: String {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .isoLatin1)
        else { return "production" }
        if let r = text.range(of: "<key>aps-environment</key>"),
           text[r.upperBound...].prefix(80).contains("production") { return "production" }
        return "sandbox"
    }

    // MARK: Kid-device settings PIN (local)

    private let pinKey = "parentPinHash"
    var hasPin: Bool { AppGroup.defaults.string(forKey: pinKey) != nil }

    private func hash(_ pin: String) -> String {
        SHA256.hash(data: Data(("familycontrol:" + pin).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func setPin(_ pin: String) { AppGroup.defaults.set(hash(pin), forKey: pinKey) }
    func checkPin(_ pin: String) -> Bool { AppGroup.defaults.string(forKey: pinKey) == hash(pin) }
}

extension UIImage {
    func resizedJPEG(maxSide: CGFloat, quality: CGFloat) -> Data? {
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let img = UIGraphicsImageRenderer(size: target, format: format).image { _ in draw(in: CGRect(origin: .zero, size: target)) }
        return img.jpegData(compressionQuality: quality)
    }
}
