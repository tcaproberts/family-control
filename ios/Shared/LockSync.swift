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

    var v: Int?
    var ts: Double?          // server clock, milliseconds: newer state wins
    var date: String
    var approved: Bool
    var pause: Pause
    var dayPass: DayPass?
    var bed: Bed?
    var reminders: [String]?
    var routine: Routine?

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
    static func merge(_ lock: ServerLock, into s: inout FamilyState, authorized: Bool = true) {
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
        if pauseChanged {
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
            if passDate != nil { try? Schedules.startDayPass() } else { Schedules.stopDayPass() }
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
                if authorized { try? Schedules.startBedtime(s) }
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
            if s.routinesOn != routine.on || (s.gateWindows ?? []) != windows {
                s.routinesOn = routine.on
                s.gateWindows = windows
                if authorized { Schedules.startGates(s) }
            }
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
    @discardableResult
    static func applyPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard Shields.isKidDevice else { return false }
        guard let raw = userInfo["fc"] as? [String: Any],
              JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let push = try? JSONDecoder().decode(PushLock.self, from: data)
        else {
            reapply()
            return false
        }
        if let ts = push.ts, ts <= AppGroup.defaults.double(forKey: stampKey) {
            reapply()
            return false
        }
        var s = StateStore.load()
        s.resetIfNewDay()
        merge(push.serverLock, into: &s)
        StateStore.save(s)
        if let ts = push.ts { AppGroup.defaults.set(ts, forKey: stampKey) }
        Shields.apply(s)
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
