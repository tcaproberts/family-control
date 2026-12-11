import CryptoKit
import DeviceActivity
import FamilyControls
import Foundation
import ManagedSettings

extension DeviceActivityName {
    /// Standard screen time: one schedule over the whole day, with an event every few minutes of use
    /// of the apps that lock. The Monitor counts the minutes and locks when today's allowance is used.
    static let dailyTime = Self("dailyTime")
}

/// Standard screen time on a kid's iPhone or iPad.
///
/// Once chores are done, the apps that lock stay open for the day's allowance (60 minutes unless a
/// parent changes it, plus approval bonuses and added minutes, minus late or missed chore penalties).
/// Only the apps that lock are counted, so the always-allowed apps (Loop, Dexcom) are never counted
/// and never locked. Those apps are shielded until chores are cleared, so the minutes start once
/// chores are done. When the allowance is used, the apps lock until the next morning (LockReason.timeUp);
/// a Day Pass lifts it.
///
/// "Allow only chosen" mode can't be counted (it locks everything except a list), so it has no daily limit.
enum DailyTime {
    static let step = 5                // minutes between events
    static let maxMinutes = 240        // the most the device counts (server: MAX_DAILY_MINUTES)
    private static let fingerprintKey = "dailyTimeFingerprint"
    private static let baseKey = "dailyTimeBase"   // [date, minutes] counted before a restart (iOS < 17.4)

    static func eventName(_ minutes: Int) -> DeviceActivityEvent.Name { .init("time.\(minutes)") }

    /// Minutes of use an event stands for, or nil if it isn't one of ours.
    static func minutes(of event: DeviceActivityEvent.Name) -> Int? {
        let raw = event.rawValue
        guard raw.hasPrefix("time.") else { return nil }
        return Int(raw.dropFirst(5))
    }

    /// The apps, categories, and websites that lock in "Block chosen" mode, minus the always-allowed ones.
    /// nil in "Allow only chosen" mode, which can't be counted.
    static func counted() -> (apps: Set<ApplicationToken>, categories: Set<ActivityCategoryToken>, sites: Set<WebDomainToken>)? {
        guard Shields.mode == .blockChosen else { return nil }
        let own = Shields.loadSelection(.blockChosen), parent = Shields.loadParentSelection(.blockChosen)
        let always = Shields.loadAlways()
        return (own.applicationTokens.union(parent.applicationTokens).subtracting(always.applicationTokens),
                own.categoryTokens.union(parent.categoryTokens).subtracting(always.categoryTokens),
                own.webDomainTokens.union(parent.webDomainTokens).subtracting(always.webDomainTokens))
    }

    /// Whether this device counts screen time now (a limit is set, and the apps can be counted).
    static func counting(_ state: FamilyState) -> Bool {
        guard state.dailyMinutes ?? 0 > 0, let c = counted() else { return false }
        return !(c.apps.isEmpty && c.categories.isEmpty && c.sites.isEmpty)
    }

    /// Start, restart, or stop the daily schedule to match the limit and the apps that lock. Restarts
    /// only when something changed, because a restart starts the count again on iOS before 17.4.
    static func sync(_ state: FamilyState, now: Date = .now) {
        guard Shields.isKidDevice else { return }
        let center = Schedules.center
        guard counting(state), let c = counted() else {
            if AppGroup.defaults.string(forKey: fingerprintKey) != nil {
                center.stopMonitoring([.dailyTime])
                AppGroup.defaults.removeObject(forKey: fingerprintKey)
            }
            return
        }
        let fp = fingerprint(c)
        guard fp != AppGroup.defaults.string(forKey: fingerprintKey) else { return }
        // Builds before this one scheduled a third routine gate; this build uses two (Schedules.gateSlots),
        // which leaves room under Apple's 20 for this schedule.
        center.stopMonitoring([.dailyTime, .gate(Schedules.gateSlots)])

        var events: [DeviceActivityEvent.Name: DeviceActivityEvent] = [:]
        let pastActivity: Bool
        if #available(iOS 17.4, *) { pastActivity = true } else { pastActivity = false }
        for m in stride(from: step, through: maxMinutes, by: step) {
            let threshold = DateComponents(minute: m)
            if #available(iOS 17.4, *) {
                events[eventName(m)] = DeviceActivityEvent(applications: c.apps, categories: c.categories,
                                                           webDomains: c.sites, threshold: threshold,
                                                           includesPastActivity: true)
            } else {
                events[eventName(m)] = DeviceActivityEvent(applications: c.apps, categories: c.categories,
                                                           webDomains: c.sites, threshold: threshold)
            }
        }
        // Before iOS 17.4 the count starts again from the restart, so remember what was used before it.
        AppGroup.defaults.set([FamilyState.dateString(now), pastActivity ? 0 : state.usedToday(now: now)] as [Any], forKey: baseKey)
        do {
            try center.startMonitoring(.dailyTime, during: DeviceActivitySchedule(
                intervalStart: DateComponents(hour: 0, minute: 0),
                intervalEnd: DateComponents(hour: 23, minute: 59, second: 59), repeats: true),
                events: events)
            AppGroup.defaults.set(fp, forKey: fingerprintKey)
        } catch {
            AppGroup.defaults.removeObject(forKey: fingerprintKey)   // try again next time
        }
    }

    /// Minutes counted before the schedule last restarted today (0 on iOS 17.4 and later).
    static func base(now: Date = .now) -> Int {
        guard let b = AppGroup.defaults.array(forKey: baseKey), b.count == 2,
              let date = b[0] as? String, date == FamilyState.dateString(now), let m = b[1] as? Int else { return 0 }
        return m
    }

    /// A stable summary of the counted apps: the same picks give the same string on every launch.
    private static func fingerprint(_ c: (apps: Set<ApplicationToken>, categories: Set<ActivityCategoryToken>, sites: Set<WebDomainToken>)) -> String {
        let enc = JSONEncoder()
        func strings<T: Encodable & Hashable>(_ set: Set<T>) -> [String] {
            set.compactMap { (try? enc.encode($0))?.base64EncodedString() }.sorted()
        }
        let all = ["a"] + strings(c.apps) + ["c"] + strings(c.categories) + ["s"] + strings(c.sites)
        let digest = SHA256.hash(data: Data(all.joined(separator: ",").utf8))
        return "v1:" + digest.map { String(format: "%02x", $0) }.joined()
    }
}
