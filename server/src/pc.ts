/**
 * What a kid's Windows PC should do right now, worked out on the server so the PC agent
 * stays simple. Same rules as the iPhone (ios/Shared/FamilyState.swift lockReason):
 * bedtime > paused > routine gate > chores due > time up; a Day Pass removes gates, "chores due",
 * and "time up", and also tonight's bedtime when the parent chose "skip bedtime".
 *
 * Time up: the PC shares one daily pool with the kid's iPad (pools.ts). The agent counts the PC's
 * own minutes and reports them; `time` carries what it needs to lock on its own count, offline too.
 *
 * `schedule` lists the coming week's lock windows (bedtime and routine gates) so the PC can
 * keep locking on time when it can't reach the server.
 */
import { addDays, localDate, zoned } from "./routines";

export interface PcKid {
  name: string;
  bedtime_start: string; bedtime_end: string;
  weekend_bedtime_start: string | null; weekend_bedtime_end: string | null;
}
export interface PcInput {
  tz: string;
  kid: PcKid;
  approved: boolean;
  dayPass: { active: boolean; skipBedtime: boolean };
  pause: { indefinite: boolean; until: string | null; from: string | null };
  routine: {
    on: boolean; current: string | null;
    gates: { slot: string; title: string; end: string; status: string; chores: { title: string; done: boolean }[] }[];
    plan: { slot: string; start: string; end: string }[];
  };
  choresLeft: number;   // daily-list chores (kids without routines)
  /** The PC and iPad pool today. allowance null = no limit. */
  time?: { daily: number; allowance: number | null; ipadMinutes: number; pcMinutes: number };
}

type Reason = "bedtime" | "paused" | "routine" | "choresDue" | "timeUp";
interface Span { start: number; end: number; reason: Reason; title: string }

const DAYS = 7;
const weekday = (date: string) => new Date(`${date}T12:00:00Z`).getUTCDay();   // 0 = Sunday

/** The bedtime that begins on the evening of `date` (Friday and Saturday nights may differ). */
export function bedtimeWindow(kid: PcKid, date: string, tz: string): { start: number; end: number } {
  const wd = weekday(date);
  const weekend = wd === 5 || wd === 6;
  const s = (weekend && kid.weekend_bedtime_start) || kid.bedtime_start;
  const e = (weekend && kid.weekend_bedtime_end) || kid.bedtime_end;
  const startDate = s < "12:00" ? addDays(date, 1) : date;   // a bedtime in the small hours belongs to the next day
  const start = zoned(startDate, s, tz);
  const endDate = e <= s ? addDays(startDate, 1) : startDate;
  return { start, end: zoned(endDate, e, tz) };
}

const clock = (t: number, tz: string) =>
  new Intl.DateTimeFormat("en-US", { timeZone: tz, hour: "numeric", minute: "2-digit" }).format(new Date(t));

export function pcView(x: PcInput, now = Date.now()) {
  const today = localDate(x.tz, new Date(now));
  const midnight = zoned(addDays(today, 1), "00:00", x.tz);

  // Bedtime windows from last night through the coming week. A Day Pass with "skip bedtime"
  // removes tonight's bedtime until midnight, as on the iPhone.
  const beds: Span[] = [];
  for (let i = -1; i <= DAYS; i++) {
    const d = addDays(today, i);
    let { start, end } = bedtimeWindow(x.kid, d, x.tz);
    if (x.dayPass.skipBedtime && start < midnight && end > now) start = Math.max(start, midnight);
    if (end > now && end > start) beds.push({ start, end, reason: "bedtime", title: "Bedtime" });
  }
  const gates: Span[] = x.routine.on
    ? x.routine.plan.map((p) => ({
        start: Date.parse(p.start), end: Date.parse(p.end), reason: "routine" as Reason,
        title: x.routine.gates.find((g) => g.slot === p.slot)?.title ?? "Chores",
      })).filter((g) => g.end > now)
    : [];
  // A Lock In countdown that hasn't started yet: lock on time even if the PC goes offline.
  const pending: Span[] = x.pause.from
    ? [{ start: Date.parse(x.pause.from), end: x.pause.until ? Date.parse(x.pause.until) : Date.parse(x.pause.from) + 12 * 3600_000, reason: "paused" as Reason, title: "Screens pause" }]
    : [];
  // A Day Pass clears today's gates.
  const gatesLeft = x.dayPass.active ? gates.filter((g) => g.start >= midnight) : gates;

  const bedNow = beds.find((b) => b.start <= now && now < b.end);
  const pauseStarted = (x.pause.indefinite || !!x.pause.until) && !x.pause.from;
  const gate = x.routine.on && !x.dayPass.active && x.routine.current
    ? x.routine.gates.find((g) => g.slot === x.routine.current) ?? null : null;

  const timeApplies = !!x.time && x.time.allowance != null && !x.dayPass.active;
  let reason: Reason | null = null, until: number | null = null, message = "";
  if (bedNow) {
    reason = "bedtime"; until = bedNow.end;
    message = `Bedtime. The PC unlocks at ${clock(bedNow.end, x.tz)}.`;
  } else if (pauseStarted) {
    reason = "paused"; until = x.pause.until ? Date.parse(x.pause.until) : null;
    message = until ? `Screens are paused until ${clock(until, x.tz)}.` : "Screens are paused until a parent resumes them.";
  } else if (gate) {
    const left = gate.chores.filter((c) => !c.done);
    reason = "routine"; until = Date.parse(gate.end);
    message = gate.status === "pending"
      ? `${gate.title} chores are waiting for a parent to approve.`
      : `${gate.title} chores first: ${left.map((c) => c.title).join(", ") || "check the Chores app"}.`;
  } else if (!x.routine.on && !x.approved && !x.dayPass.active) {
    reason = "choresDue";
    message = x.choresLeft ? `Chores first: ${x.choresLeft} left in the Chores app.` : "Waiting for a parent to approve today's chores.";
  } else if (timeApplies && x.time!.ipadMinutes + x.time!.pcMinutes >= x.time!.allowance!) {
    reason = "timeUp";
    message = "That's your PC and iPad time for today. The PC unlocks again tomorrow.";
  }

  // The next locks coming up, for warnings: a Lock In countdown, bedtime, and routine gates.
  const upcoming: { at: string; reason: Reason; title: string }[] = [];
  if (x.pause.from) upcoming.push({ at: x.pause.from, reason: "paused", title: "Screens pause" });
  for (const s of [...beds, ...gatesLeft]) if (s.start > now) upcoming.push({ at: new Date(s.start).toISOString(), reason: s.reason, title: s.title });
  upcoming.sort((a, b) => Date.parse(a.at) - Date.parse(b.at));

  return {
    date: today,
    routinesOn: x.routine.on,
    locked: reason !== null,
    reason,
    until: until ? new Date(until).toISOString() : null,
    message,
    upcoming: upcoming.slice(0, 5),
    // The PC and iPad pool, for the agent to lock on its own count (and offline). daily = a new day's
    // allowance before the server is heard from; applies = false with no limit or a Day Pass.
    time: x.time ? {
      applies: timeApplies, daily: x.time.daily, allowance: x.time.allowance,
      ipadMinutes: x.time.ipadMinutes, pcMinutes: x.time.pcMinutes,
    } : null,
    // Offline fallback: windows the PC locks in by itself.
    schedule: [...beds, ...gatesLeft, ...pending]
      .sort((a, b) => a.start - b.start)
      .map((s) => ({ start: new Date(s.start).toISOString(), end: new Date(s.end).toISOString(), reason: s.reason })),
  };
}
