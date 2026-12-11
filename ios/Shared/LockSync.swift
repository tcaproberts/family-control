import Foundation

/// The server's view of one kid's locks, in the shape the device needs.
///
/// This is the one place that turns "what the server says" into FamilyState, DeviceActivity
/// schedules, and Screen Time shields. It is used by:
/// - the app, after `GET /api/kid/state` (AppModel.refresh);
/// - the app's background push handler (content-available push);
/// - the NotificationService extension (mutable-content alert push);
/// - the ShieldAction extension (the button on a locked app re-reads the saved state).
/// The Monitor extension changes FamilyState on schedule and then calls Shields.apply as well.
struct ServerLock {
    struct Bedtime {
        var start: DateComponents?          // nil = keep what the device has
        var end: DateComponents?
        var weekendStart: DateComponents?   // nil = weekends are the same as school nights
        var weekendEnd: DateComponents?
    }

    struct Routine {
        var on: Bool
        var windows: [GateWindow]
        /// The push was too large for the whole week: `windows` holds only the first few.
        var partial = false
        /// The weekly pattern to repeat if the server can't be reached (nil = not included, keep).
        var fallback: [FallbackGate]? = nil
    }

    /// Standard screen time (DailyTime).
    struct Time {
        var daily: Int          // minutes a day once chores are done; 0 = no limit
        var allowance: Int?     // today's minutes with bonuses and penalties; nil = no limit
        /// The same for an iPad (the PC and iPad pool, less the PC's minutes). nil = older server: use the above.
        var tablet: Pool? = nil

        struct Pool {
            var daily: Int
            var allowance: Int?
        }

        /// The numbers for this device: an iPad's own pool when the server sent one.
        var forThisDevice: Pool {
            if DailyTime.isTablet, let tablet { return tablet }
            return Pool(daily: daily, allowance: allowance)
        }
    }

    var date: String
    var approved: Bool
    var pauseIndefinite: Bool
    var pauseUntil: Date?
    var pauseFrom: Date?
    var dayPassActive: Bool
    var dayPassSkipsBedtime: Bool
    var bedtime: Bedtime?        // nil = not included, leave as is
    var reminders: [String]?     // nil = not included, leave as is
    var routine: Routine?        // nil = not included, leave as is
    var time: Time? = nil        // nil = not included (older server), leave as is
}

/// The `fc` object in a push payload (see server/src/index.ts, lockSnapshot). Times are Unix seconds.
struct PushLock: Codable {
    struct Pause: Codable {
        var indefinite: Bool
        var until: Double?
        var from: Double?
    }
    struct DayPass: Codable {
        var active: Bool
        var skipBedtime: Bool
    }
    struct Bed: Codable {
        var start: String?
        var end: String?
        var wstart: String?
        var wend: String?
    }
    struct Window: Codable {
        var k: String    // "YYYY-MM-DD|slot"
        var s: Double
        var e: Double
    }
    struct Routine: Codable {
        var on: Bool
        var windows: [Window]?
        var partial: Bool?
    }
    struct Time: Codable {
        var d: Int       // daily minutes, 0 = no limit (the phone)
        var a: Int?      // today's allowance, nil = no limit (the phone)
        var t: Tablet?   // an iPad's: the PC and iPad pool, less the PC's minutes
        struct Tablet: Codable {
            var d: Int
            var a: Int?
        }
    }

    var v: Int?
    var ts: Double?          // server clock, milliseconds: newer state wins
    var date: String
    var approved: Bool
    var pause: Pause
    var dayPass: DayPass?
    var bed: Bed?
    var reminders: [String]?
    var routine: Routine?
    var time: Time?

    var serverLock: ServerLock {
        ServerLock(
            date: date,
            approved: approved,
            pauseIndefinite: pause.indefinite,
            pauseUntil: pause.until.map { Date(timeIntervalSince1970: $0) },
            pauseFrom: pause.from.map { Date(timeIntervalSince1970: $0) },
            dayPassActive: dayPass?.active == true,
            dayPassSkipsBedtime: dayPass?.skipBedtime == true,
            bedtime: bed.map {
                ServerLock.Bedtime(start: $0.start.flatMap(FamilyState.components),
                                   end: $0.end.flatMap(FamilyState.components),
                                   weekendStart: $0.wstart.flatMap(FamilyState.components),
                                   weekendEnd: $0.wend.flatMap(FamilyState.components))
            },
            reminders: reminders,
            routine: routine.map { r in
                ServerLock.Routine(
                    on: r.on,
                    windows: (r.windows ?? []).map { w -> GateWindow in
                        let slot = w.k.split(separator: "|").last.map(String.init) ?? ""
                        return GateWindow(key: w.k, slot: slot,
                                          start: Date(timeIntervalSince1970: w.s),
                                          end: Date(timeIntervalSince1970: w.e))
                    },
                    partial: r.partial == true)
            },
            time: time.map { t in
                ServerLock.Time(daily: t.d, allowance: t.a,
                                tablet: t.t.map { ServerLock.Time.Pool(daily: $0.d, allowance: $0.a) })
            })
    }
}

enum LockSync {
    /// Server clock (ms) of the newest state this device has applied, from a push or from the API.
    private static let stampKey = "serverStateStamp"

    /// Copy the server's lock state into `s` and restart the schedules that changed.
    /// `authorized` = Screen Time permission is known to be granted. The app passes its real status.
    /// Extensions pass true: they only run on a device where it was granted, and every schedule
    /// call is a `try?`, so a refusal just leaves things as they were.
    /// `schedules: false` only updates `s` and starts or stops no DeviceActivity schedules; applyPush
    /// uses it to save the new state before it calls any Screen Time API.
    static func merge(_ lock: ServerLock, into s: inout FamilyState, authorized: Bool = true, schedules: Bool = true) {
        if s.date != lock.date {
            s.date = lock.date
            s.doneIds = []
            s.photoKeys = [:]
        }
        s.approved = lock.approved

        // Pause, or a Lock In countdown.
        // (The API sends times as text and a push sends them as numbers, so compare to the second.)
        let pauseChanged = !sameTime(s.pauseFrom, lock.pauseFrom) || !sameTime(s.pausedUntil, lock.pauseUntil)
            || s.pausedIndefinitely != lock.pauseIndefinite
        s.pausedIndefinitely = lock.pauseIndefinite
        s.pausedUntil = lock.pauseUntil
        s.pauseFrom = lock.pauseFrom
        if pauseChanged && schedules {
            if s.pausedIndefinitely || s.pausedUntil != nil {
                try? Schedules.startPause(from: s.pauseFrom, until: s.pausedUntil)
            } else {
                Schedules.stopPause()
            }
        }

        // Day Pass.
        let passDate = lock.dayPassActive ? lock.date : nil
        if passDate != s.dayPassDate || lock.dayPassSkipsBedtime != (s.dayPassSkipsBedtime ?? false) {
            s.dayPassDate = passDate
            s.dayPassSkipsBedtime = lock.dayPassSkipsBedtime
            if schedules { if passDate != nil { try? Schedules.startDayPass() } else { Schedules.stopDayPass() } }
        }

        // Bedtime: school nights, plus weekends if they differ.
        if let bed = lock.bedtime {
            let a = bed.start ?? s.bedtimeStart
            let b = bed.end ?? s.bedtimeEnd
            if a != s.bedtimeStart || b != s.bedtimeEnd
                || bed.weekendStart != s.weekendBedtimeStart || bed.weekendEnd != s.weekendBedtimeEnd {
                s.bedtimeStart = a
                s.bedtimeEnd = b
                s.weekendBedtimeStart = bed.weekendStart
                s.weekendBedtimeEnd = bed.weekendEnd
                if authorized && schedules { try? Schedules.startBedtime(s) }
                // Restarting the schedules never calls the Monitor's intervalDidEnd, so a bedtime
                // moved later would leave the screens locked until morning. Match the new window now.
                s.inBedtime = s.isBedtime()
            }
        }
        if let r = lock.reminders, r != s.reminders { s.reminders = r }

        // Scheduled routines: the gates still to clear, today and the coming week.
        if let routine = lock.routine {
            var windows = routine.on ? routine.windows : []
            if routine.on, routine.partial, let last = windows.map(\.start).max() {
                // A trimmed push: keep the later windows this device already knows about.
                let known = Set(windows.map(\.key))
                windows += (s.gateWindows ?? []).filter { $0.start > last && !known.contains($0.key) }
            }
            // The last day the server's windows cover (the plan is today plus 7 days). A trimmed push
            // doesn't cover the whole week, so it leaves the horizon where it was.
            var horizon = s.gateHorizon
            var week = s.fallbackWeek
            if !routine.on {
                horizon = nil
                week = nil
            } else {
                if !routine.partial { horizon = FamilyState.addDays(lock.date, 7) }
                if let fb = routine.fallback { week = fb }
            }
            if s.routinesOn != routine.on || (s.gateWindows ?? []) != windows
                || s.gateHorizon != horizon || s.fallbackWeek != week {
                s.routinesOn = routine.on
                s.gateWindows = windows
                s.gateHorizon = horizon
                s.fallbackWeek = week
                if authorized && schedules { Schedules.startGates(s) }
            }
        }

        // Standard screen time: the daily minutes and today's allowance. The device counts the minutes.
        if let time = lock.time {
            let t = time.forThisDevice
            s.dailyMinutes = t.daily
            s.timeAllowance = t.allowance
            s.timeDate = lock.date
            if authorized && schedules { DailyTime.sync(s) }
        }
    }

    private static func sameTime(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a.timeIntervalSince(b)) < 1
        default: return false
        }
    }

    /// The API reply's `serverTime`: pushes built before it are older than what the device has.
    static func noteServerTime(_ date: Date?) {
        guard let date else { return }
        let ms = date.timeIntervalSince1970 * 1000
        if ms > AppGroup.defaults.double(forKey: stampKey) { AppGroup.defaults.set(ms, forKey: stampKey) }
    }

    /// Apply the lock state carried in a push payload (`fc`), with no network and without the app's UI.
    /// Returns true when the payload held newer state. Pushes can arrive late or out of order, so an
    /// older payload only re-applies the shields from the saved state.
    ///
    /// Order matters. The new state is saved to the App Group FIRST, before any DeviceActivity or
    /// ManagedSettings call. In the Notification Service Extension those calls are undocumented: if
    /// iOS refuses one, or ends the extension partway, the saved state still lets the shield's OK
    /// button, the Monitor, and the next app launch apply it. (Build 53 test, 2026-12-10: a Lock Now
    /// and a Resume sent to a swiped-away app changed nothing, and OK on the shield didn't either,
    /// so the state never reached the App Group.)
    ///
    /// `source` is a short name for the caller ("nse", "app"); each step is noted in PushTrace so the
    /// next test shows where a push stopped.
    @discardableResult
    static func applyPush(_ userInfo: [AnyHashable: Any], source: String = "app") -> Bool {
        PushTrace.note(source, .received)
        guard Shields.isKidDevice else { PushTrace.note(source, .notKid); return false }
        guard let raw = userInfo["fc"] as? [String: Any],
              JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let push = try? JSONDecoder().decode(PushLock.self, from: data)
        else {
            PushTrace.note(source, .noState)
            reapply()
            return false
        }
        if let ts = push.ts, ts <= AppGroup.defaults.double(forKey: stampKey) {
            PushTrace.note(source, .stale)
            reapply()
            return false
        }
        let lock = push.serverLock
        var s = StateStore.load()
        s.resetIfNewDay()
        let before = s

        // 1. Save the new state with no Screen Time calls.
        var staged = before
        merge(lock, into: &staged, schedules: false)
        StateStore.save(staged)
        if let ts = push.ts { AppGroup.defaults.set(ts, forKey: stampKey) }
        PushTrace.note(source, .saved)

        // 2. Restart the schedules that changed (compared with the state before this push), then
        //    save again: restarting bedtime can update `inBedtime`.
        s = before
        merge(lock, into: &s)
        StateStore.save(s)
        PushTrace.note(source, .scheduled)

        // 3. Set the shields.
        Shields.apply(s)
        PushTrace.note(source, .shielded)
        return true
    }

    /// Set the shields from the state saved in the App Group. Returns the lock reason (nil = unlocked).
    @discardableResult
    static func reapply(now: Date = .now) -> LockReason? {
        guard Shields.isKidDevice else { return nil }
        let s = StateStore.load()
        Shields.apply(s, now: now)
        return s.lockReason(now: now)
    }
}

/// Where the last push got to on this device, kept in the App Group so the app can report it
/// (POST /api/kid/health, `lastPush`). Each step overwrites the one before, so the saved step is the
/// last one reached: "saved" with no "shielded" means iOS stopped the extension at the Screen Time
/// calls; no entry newer than the parent's tap means the push never arrived or never ran the code.
enum PushTrace {
    enum Step: String { case received, notKid, noState, stale, saved, scheduled, shielded }
    private static let key = "lastPush"

    static func note(_ source: String, _ step: Step) {
        AppGroup.defaults.set(["source": source, "step": step.rawValue, "at": Date().timeIntervalSince1970], forKey: key)
    }

    /// For the health report: {source, step, at (ISO 8601)}, or nil if no push has been seen.
    static func last() -> [String: String]? {
        guard let d = AppGroup.defaults.dictionary(forKey: key),
              let source = d["source"] as? String, let step = d["step"] as? String,
              let at = d["at"] as? Double else { return nil }
        return ["source": source, "step": step,
                "at": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: at))]
    }
}
