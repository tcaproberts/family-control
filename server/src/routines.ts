// Scheduled routines: Morning, After school, and Evening gates for each kid.
//
// Each gate is a window of time. While a window is open and its chores aren't done, the kid's
// screens lock (Pause and Bedtime still win). Chores have an approval tier:
//   self   - tapping done is enough
//   photo  - a photo unlocks right away; a parent can send it back later
//   parent - stays locked until a parent approves (homework)
// When a window closes with chores left, each one either carries forward to the next gate today
// (and costs the late penalty once done) or is missed (the missed penalty, and parents get a flag).
// Shared chores (dishes, trash) rotate weekly between kids, with a one-day parent swap.
import type { Env } from "./index";

type Json = Record<string, unknown>;

export const SLOTS = ["morning", "after_school", "evening"] as const;
export type Slot = (typeof SLOTS)[number];
export const DAY_TYPES = ["school", "weekend", "holiday"] as const;
export type DayType = (typeof DAY_TYPES)[number];
export const APPROVALS = ["self", "photo", "parent"] as const;
export type Approval = (typeof APPROVALS)[number];

export const SLOT_TITLES: Record<Slot, string> = { morning: "Morning", after_school: "After school", evening: "Evening" };
const MIN_WINDOW_MS = 15 * 60_000;   // Apple's shortest DeviceActivity schedule
const PLAN_DAYS = 7;                 // how far ahead a kid's device caches gate windows (works offline)
const ROTATION_ANCHOR = "2026-01-05"; // a Monday; rotation weeks start on Mondays

export interface Deps {
  notifyKid(kidId: string, title: string, body: string): Promise<void>;
  notifyParents(title: string, body: string, data: Json, category?: string): Promise<void>;
}

export const isSlot = (x: unknown): x is Slot => SLOTS.includes(x as Slot);
export const isDayType = (x: unknown): x is DayType => DAY_TYPES.includes(x as DayType);
export const isApproval = (x: unknown): x is Approval => APPROVALS.includes(x as Approval);

export function dayTypesIn(x: unknown): DayType[] | null {
  if (!Array.isArray(x)) return null;
  const out = DAY_TYPES.filter((d) => x.includes(d));
  return out.length ? out : null;
}

/* ---------- time in the family's time zone ---------- */

export function localDate(tz: string, at = new Date()): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }).format(at);
}

function tzOffsetMs(tz: string, at: number): number {
  const p = new Intl.DateTimeFormat("en-US", {
    timeZone: tz, hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit",
  }).formatToParts(new Date(at));
  const g = (t: string) => Number(p.find((x) => x.type === t)?.value);
  return Date.UTC(g("year"), g("month") - 1, g("day"), g("hour"), g("minute"), g("second")) - Math.floor(at / 1000) * 1000;
}

/** A wall-clock time on a local date, as an instant. */
export function zoned(date: string, hhmm: string, tz: string): number {
  const [y, mo, d] = date.split("-").map(Number);
  const [h, mi] = hhmm.split(":").map(Number);
  const guess = Date.UTC(y, mo - 1, d, h, mi);
  const first = guess - tzOffsetMs(tz, guess);
  return guess - tzOffsetMs(tz, first);   // second pass gets DST changeover days right
}

export function addDays(date: string, n: number): string {
  const t = new Date(`${date}T12:00:00Z`);
  t.setUTCDate(t.getUTCDate() + n);
  return t.toISOString().slice(0, 10);
}

/** 0 = Sunday. */
const weekday = (date: string) => new Date(`${date}T12:00:00Z`).getUTCDay();

export function rotationWeek(date: string): number {
  const days = Math.round((Date.parse(`${date}T12:00:00Z`) - Date.parse(`${ROTATION_ANCHOR}T12:00:00Z`)) / 86_400_000);
  return Math.floor(days / 7);
}

/* ---------- rows ---------- */

interface KidRow {
  id: string; name: string; bedtime_start: string; weekend_bedtime_start: string | null;
  day_pass_date: string | null; penalty_late: number | null; penalty_missed: number | null;
}
export interface RoutineRow {
  kid_id: string; slot: Slot; day_type: DayType; start: string | null; before_bedtime: number | null; deadline: string | null; enabled: number;
}
interface ChoreRow {
  id: string; kid_id: string; title: string; slot: Slot | null; day_types: string; approval: Approval; carry: number; sort: number;
  weekdays: string | null; ref_photo: string | null; show_ref: number;
}
export interface SharedRow {
  id: string; title: string; slot: Slot; day_types: string; approval: Approval; carry: number; kid_ids: string; sort: number; created_at: string;
  weekdays: string | null;
}
interface GateRow { kid_id: string; date: string; slot: Slot; status: string; carried_in: string; late: string; decided_by: string | null; closed_at: string | null }

export interface Settings { penaltyLateMinutes: number; penaltyMissedMinutes: number }

const parse = <T>(s: string | null | undefined, fallback: T): T => {
  try { return s ? (JSON.parse(s) as T) : fallback; } catch { return fallback; }
};

/** Everything needed to work out one family's gates, read once. */
export interface World {
  env: Env;
  settings: Settings;
  kids: Map<string, KidRow>;
  routines: RoutineRow[];
  chores: ChoreRow[];
  shared: SharedRow[];
  swaps: Map<string, string>;          // `${date}|${sharedId}` -> kid id
  overrides: Map<string, DayType>;
  noSchool: Map<string, string | null>;
}

export async function loadWorld(env: Env, settings: Settings, from: string, to: string): Promise<World> {
  const [kids, routines, chores, shared, swaps, overrides, noSchool] = await env.DB.batch([
    env.DB.prepare("SELECT id, name, bedtime_start, weekend_bedtime_start, day_pass_date, penalty_late, penalty_missed FROM kids"),
    env.DB.prepare("SELECT * FROM routines"),
    env.DB.prepare("SELECT id, kid_id, title, slot, day_types, approval, carry, sort, weekdays, ref_photo, show_ref FROM chores WHERE active = 1 AND slot IS NOT NULL ORDER BY sort, created_at"),
    env.DB.prepare("SELECT * FROM shared_chores WHERE active = 1 ORDER BY sort, created_at"),
    env.DB.prepare("SELECT * FROM shared_swaps WHERE date >= ? AND date <= ?").bind(from, to),
    env.DB.prepare("SELECT * FROM day_overrides WHERE date >= ? AND date <= ?").bind(from, to),
    env.DB.prepare("SELECT * FROM no_school_dates WHERE date >= ? AND date <= ?").bind(from, to),
  ]);
  return {
    env, settings,
    kids: new Map((kids.results as KidRow[]).map((k) => [k.id, k])),
    routines: routines.results as RoutineRow[],
    chores: chores.results as ChoreRow[],
    shared: shared.results as SharedRow[],
    swaps: new Map((swaps.results as { date: string; shared_id: string; kid_id: string }[]).map((s) => [`${s.date}|${s.shared_id}`, s.kid_id])),
    overrides: new Map((overrides.results as { date: string; day_type: DayType }[]).map((o) => [o.date, o.day_type])),
    noSchool: new Map((noSchool.results as { date: string; title: string | null }[]).map((n) => [n.date, n.title])),
  };
}

export function dayType(w: World, date: string): { type: DayType; source: "override" | "calendar" | "weekend" | "default"; note?: string | null } {
  const o = w.overrides.get(date);
  if (o) return { type: o, source: "override" };
  if (w.noSchool.has(date)) {
    const wd = weekday(date);
    return { type: wd === 0 || wd === 6 ? "weekend" : "holiday", source: "calendar", note: w.noSchool.get(date) };
  }
  const wd = weekday(date);
  if (wd === 0 || wd === 6) return { type: "weekend", source: "weekend" };
  return { type: "school", source: "default" };
}

/** Bedtime that night, as an instant. Friday and Saturday nights may have a later bedtime. */
function bedtimeAt(w: World, kid: KidRow, date: string): number {
  const wd = weekday(date);
  const hhmm = (wd === 5 || wd === 6) && kid.weekend_bedtime_start ? kid.weekend_bedtime_start : kid.bedtime_start;
  // A bedtime in the small hours belongs to the next calendar day.
  return zoned(hhmm < "12:00" ? addDays(date, 1) : date, hhmm, w.env.TZ);
}

export function sharedAssignee(w: World, s: SharedRow, date: string): string | null {
  const swap = w.swaps.get(`${date}|${s.id}`);
  if (swap) return swap;
  const kids = parse<string[]>(s.kid_ids, []).filter((id) => w.kids.has(id));
  if (!kids.length) return null;
  const i = w.shared.findIndex((x) => x.id === s.id);
  const n = kids.length;
  return kids[(((rotationWeek(date) + i) % n) + n) % n];
}

export interface ChoreDef { key: string; title: string; approval: Approval; carry: boolean; shared: boolean; refPhoto?: string | null }

/** Weekday picks: a JSON list of 0-6 (0 = Sunday), or null for every day. */
export function weekdaysIn(x: unknown): number[] | null {
  if (!Array.isArray(x)) return null;
  const out = [0, 1, 2, 3, 4, 5, 6].filter((d) => x.includes(d));
  return out.length && out.length < 7 ? out : null;
}

/** Whether a chore with these weekday picks is on for this date. */
export function onWeekday(weekdays: string | null | undefined, date: string): boolean {
  const days = parse<number[] | null>(weekdays ?? null, null);
  return !Array.isArray(days) || !days.length || days.includes(weekday(date));
}

/** The kid sees a chore's reference photo only when a parent turned that on. */
const refOut = (c: ChoreRow) => (c.show_ref && c.ref_photo ? c.ref_photo : null);

/** A kid's own and rotated chores for one slot on one date (not counting carried ones). */
function plannedChores(w: World, kidId: string, date: string, slot: Slot, dt: DayType): ChoreDef[] {
  const out: ChoreDef[] = [];
  for (const c of w.chores) {
    if (c.kid_id !== kidId || c.slot !== slot || !parse<string[]>(c.day_types, []).includes(dt) || !onWeekday(c.weekdays, date)) continue;
    out.push({ key: c.id, title: c.title, approval: c.approval, carry: !!c.carry, shared: false, refPhoto: refOut(c) });
  }
  for (const s of w.shared) {
    if (s.slot !== slot || !parse<string[]>(s.day_types, []).includes(dt) || !onWeekday(s.weekdays, date)) continue;
    if (sharedAssignee(w, s, date) !== kidId) continue;
    out.push({ key: `s:${s.id}`, title: s.title, approval: s.approval, carry: !!s.carry, shared: true });
  }
  return out;
}

/** Looks up a chore by key, for chores carried in from an earlier gate. */
function choreByKey(w: World, key: string): ChoreDef | null {
  if (key.startsWith("s:")) {
    const s = w.shared.find((x) => x.id === key.slice(2));
    return s ? { key, title: s.title, approval: s.approval, carry: !!s.carry, shared: true } : null;
  }
  const c = w.chores.find((x) => x.id === key);
  return c ? { key, title: c.title, approval: c.approval, carry: !!c.carry, shared: false, refPhoto: refOut(c) } : null;
}

export interface Window { kidId: string; date: string; slot: Slot; start: number; end: number; planned: ChoreDef[] }

/** A kid's gate windows on one date, in order. Windows may have no planned chores (carried ones can land there). */
export function windows(w: World, kidId: string, date: string): Window[] {
  const kid = w.kids.get(kidId);
  if (!kid) return [];
  const dt = dayType(w, date).type;
  const bed = bedtimeAt(w, kid, date);
  const rs = w.routines.filter((r) => r.kid_id === kidId && r.day_type === dt && r.enabled);
  const starts: { r: RoutineRow; start: number }[] = [];
  for (const r of rs) {
    let start: number | null = null;
    if (r.start) start = zoned(date, r.start, w.env.TZ);
    else if (r.before_bedtime != null) start = bed - r.before_bedtime * 60_000;
    if (start != null) starts.push({ r, start });
  }
  starts.sort((a, b) => a.start - b.start);
  const out: Window[] = [];
  starts.forEach(({ r, start }, i) => {
    const next = starts[i + 1]?.start;
    let end = r.deadline ? zoned(date, r.deadline, w.env.TZ) : (next ?? bed);
    if (r.deadline && end <= start) end = zoned(addDays(date, 1), r.deadline, w.env.TZ);
    end = Math.min(end, bed);                     // bedtime always wins
    if (end - start < MIN_WINDOW_MS) return;      // too short to schedule on the device
    out.push({ kidId, date, slot: r.slot, start, end, planned: plannedChores(w, kidId, date, r.slot, dt) });
  });
  return out;
}

export const kidHasRoutines = (w: World, kidId: string) => w.routines.some((r) => r.kid_id === kidId && r.enabled);

const penaltyLate = (w: World, kid?: KidRow) => kid?.penalty_late ?? w.settings.penaltyLateMinutes;
const penaltyMissed = (w: World, kid?: KidRow) => kid?.penalty_missed ?? w.settings.penaltyMissedMinutes;

/* ---------- today's state ---------- */

interface LogRow { chore_key: string; title: string; slot: Slot; status: string; late: number; penalty: number; at: string }

async function todayRows(env: Env, kidId: string, date: string) {
  const [gates, log, subs, day] = await env.DB.batch([
    env.DB.prepare("SELECT * FROM gates WHERE kid_id = ? AND date = ?").bind(kidId, date),
    env.DB.prepare("SELECT chore_key, title, slot, status, late, penalty, at FROM chore_log WHERE kid_id = ? AND date = ?").bind(kidId, date),
    env.DB.prepare("SELECT id, slot, status, note, decided_by, items FROM submissions WHERE kid_id = ? AND date = ? AND slot IS NOT NULL ORDER BY created_at DESC").bind(kidId, date),
    env.DB.prepare("SELECT penalty_minutes FROM days WHERE kid_id = ? AND date = ?").bind(kidId, date),
  ]);
  type Sub = { id: string; slot: string; status: string; note: string | null; decided_by: string | null; items: string };
  const latestSub = new Map<string, Sub>();
  for (const s of subs.results as Sub[]) {
    if (!latestSub.has(s.slot)) latestSub.set(s.slot, s);
  }
  return {
    gates: new Map((gates.results as GateRow[]).map((g) => [g.slot, g])),
    log: log.results as LogRow[],
    latestSub,
    penalty: (day.results[0] as { penalty_minutes: number } | undefined)?.penalty_minutes ?? 0,
  };
}

/** The chores at a gate right now: planned plus carried in, minus any already done today. */
function gateChores(w: World, win: Window, gate: GateRow | undefined, doneKeys: Set<string>) {
  const carried = parse<string[]>(gate?.carried_in, []);
  const late = new Set(parse<string[]>(gate?.late, []));
  const all: (ChoreDef & { carried: boolean; late: boolean })[] = [];
  for (const k of carried) {
    const c = choreByKey(w, k);
    if (c && !all.some((x) => x.key === k)) all.push({ ...c, carried: true, late: true });
  }
  for (const c of win.planned) {
    if (!all.some((x) => x.key === c.key)) all.push({ ...c, carried: false, late: late.has(c.key) });
  }
  return all.map((c) => ({ ...c, done: doneKeys.has(c.key) }));
}

const OPEN = new Set(["open", "pending"]);

/** Today's gates for one kid, plus the windows their device should lock in for the coming week. */
export async function routineView(w: World, kidId: string, now = Date.now()) {
  const env = w.env;
  const date = localDate(env.TZ, new Date(now));
  const kid = w.kids.get(kidId);
  const on = kidHasRoutines(w, kidId);
  const dt = dayType(w, date);
  if (!kid || !on) return { on: false, date, dayType: dt.type, dayTypeSource: dt.source, gates: [], plan: [], fallback: [], penaltyMinutes: 0, log: [], current: null, locked: false };

  const rows = await todayRows(env, kidId, date);
  const doneKeys = new Set(rows.log.filter((l) => l.status === "done").map((l) => l.chore_key));
  const dayPass = kid.day_pass_date === date;

  const gates = windows(w, kidId, date).map((win) => {
    const g = rows.gates.get(win.slot);
    const chores = gateChores(w, win, g, doneKeys);
    const sub = rows.latestSub.get(win.slot);
    let status = g?.status ?? "open";
    if (dayPass && OPEN.has(status)) status = "skipped";
    else if (OPEN.has(status) && chores.length && chores.every((c) => c.done)) status = "cleared";
    if (status === "open" && now < win.start) status = "upcoming";
    if (status === "open" && now >= win.end) status = "closing";   // the minute job is about to close it
    return {
      slot: win.slot, title: SLOT_TITLES[win.slot], start: new Date(win.start).toISOString(), end: new Date(win.end).toISOString(),
      status, chores: chores.map(({ key, title, approval, carry, shared, carried, late, done, refPhoto }) => ({ id: key, title, approval, carry, shared, carried, late, done, refPhoto: refPhoto ?? null })),
      // The latest request for this gate, with its photos, so a parent can spot-check auto-approved ones.
      submission: sub ? { id: sub.id, status: sub.status, note: sub.note, decidedBy: sub.decided_by, items: parse<SubmitItem[]>(sub.items, []) } : null,
      empty: !chores.length,
    };
  }).filter((g) => !g.empty);

  // Windows the device locks in: today's still-open gates with chores, then the coming days' planned ones.
  const plan: { key: string; slot: Slot; start: string; end: string }[] = [];
  for (const g of gates) {
    if (["upcoming", "open", "pending"].includes(g.status) && Date.parse(g.end) > now) {
      plan.push({ key: `${date}|${g.slot}`, slot: g.slot, start: g.start, end: g.end });
    }
  }
  for (let i = 1; i <= PLAN_DAYS; i++) {
    const d = addDays(date, i);
    for (const win of windows(w, kidId, d)) {
      if (win.planned.length) plan.push({ key: `${d}|${win.slot}`, slot: win.slot, start: new Date(win.start).toISOString(), end: new Date(win.end).toISOString() });
    }
  }

  // The weekly pattern the device repeats if it can't reach the server once the plan above runs out:
  // the next 7 days worked out as plain school days and weekends (no overrides or no-school dates).
  const plain: World = { ...w, overrides: new Map(), noSchool: new Map() };
  const fallback: { slot: Slot; start: string; end: string }[] = [];
  for (let i = 1; i <= PLAN_DAYS; i++) {
    for (const win of windows(plain, kidId, addDays(date, i))) {
      if (win.planned.length) fallback.push({ slot: win.slot, start: new Date(win.start).toISOString(), end: new Date(win.end).toISOString() });
    }
  }

  const current = gates.find((g) => Date.parse(g.start) <= now && now < Date.parse(g.end) && (g.status === "open" || g.status === "pending")) ?? null;
  return {
    on: true, date, dayType: dt.type, dayTypeSource: dt.source, dayTypeNote: dt.note ?? null,
    gates, plan, fallback, current: current?.slot ?? null, locked: !!current,
    penaltyMinutes: rows.penalty,
    log: rows.log.map((l) => ({ id: l.chore_key, title: l.title, slot: l.slot, status: l.status, late: !!l.late, penalty: l.penalty, at: l.at })),
  };
}

/** Family-wide routine info for the parent screen: today's day type and the shared chore rotation. */
export function familyRoutines(w: World, date: string) {
  const dt = dayType(w, date);
  return {
    date, dayType: dt.type, dayTypeSource: dt.source, dayTypeNote: dt.note ?? null,
    week: rotationWeek(date),
    shared: w.shared.map((s) => ({
      id: s.id, title: s.title, slot: s.slot, dayTypes: parse<string[]>(s.day_types, []), approval: s.approval, carry: !!s.carry,
      weekdays: parse<number[] | null>(s.weekdays, null),
      kidIds: parse<string[]>(s.kid_ids, []), today: sharedAssignee(w, s, date), swapped: w.swaps.has(`${date}|${s.id}`),
    })),
  };
}

export function routinesOut(w: World, kidId: string) {
  return w.routines.filter((r) => r.kid_id === kidId).map((r) => ({
    slot: r.slot, dayType: r.day_type, start: r.start, beforeBedtime: r.before_bedtime, deadline: r.deadline, enabled: !!r.enabled,
  }));
}

/* ---------- submitting and deciding ---------- */

export interface SubmitItem { choreId: string; title: string; approval: Approval; photoKey?: string; duplicate?: boolean; late?: boolean }

/** Which chores a kid must send for a gate now, or an error. */
export async function choresForSubmit(w: World, kidId: string, slot: Slot, now = Date.now()) {
  const date = localDate(w.env.TZ, new Date(now));
  const win = windows(w, kidId, date).find((x) => x.slot === slot);
  if (!win) return { error: "That routine isn't on today." } as const;
  if (now >= win.end) return { error: "That routine has closed. Its chores moved to the next one." } as const;
  const rows = await todayRows(w.env, kidId, date);
  const g = rows.gates.get(slot);
  if (g && !OPEN.has(g.status)) return { error: "That routine is already done." } as const;
  const doneKeys = new Set(rows.log.filter((l) => l.status === "done").map((l) => l.chore_key));
  const chores = gateChores(w, win, g, doneKeys).filter((c) => !c.done);
  if (!chores.length) return { error: "Nothing left to do here." } as const;
  return { date, chores } as const;
}

async function ensureGate(env: Env, kidId: string, date: string, slot: string) {
  await env.DB.prepare("INSERT INTO gates (kid_id, date, slot) VALUES (?, ?, ?) ON CONFLICT DO NOTHING").bind(kidId, date, slot).run();
}

async function addPenalty(env: Env, kidId: string, date: string, minutes: number) {
  if (!minutes) return;
  await env.DB.prepare(
    "INSERT INTO days (kid_id, date, approved, penalty_minutes) VALUES (?, ?, 0, ?) " +
    "ON CONFLICT(kid_id, date) DO UPDATE SET penalty_minutes = MAX(0, penalty_minutes + excluded.penalty_minutes)",
  ).bind(kidId, date, minutes).run();
}

/** Mark a gate's request: pending while a parent decides, or cleared. */
export async function markSubmitted(env: Env, kidId: string, date: string, slot: string, pending: boolean) {
  await ensureGate(env, kidId, date, slot);
  await env.DB.prepare("UPDATE gates SET status = ? WHERE kid_id = ? AND date = ? AND slot = ?")
    .bind(pending ? "pending" : "open", kidId, date, slot).run();
}

/** A routine request was approved (by a parent, the AI, or automatically) or sent back. */
export async function decideRoutine(
  w: World, deps: Deps,
  sub: { id: string; kid_id: string; date: string; slot: string; items: string },
  approve: boolean, by: string, wasApproved: boolean,
) {
  const env = w.env;
  const kid = w.kids.get(sub.kid_id);
  const items = parse<SubmitItem[]>(sub.items, []);
  const at = new Date().toISOString();
  if (approve) {
    let penalty = 0;
    for (const it of items) {
      const p = it.late ? penaltyLate(w, kid) : 0;
      const r = await env.DB.prepare(
        "INSERT INTO chore_log (kid_id, date, chore_key, title, slot, status, late, penalty, at) VALUES (?, ?, ?, ?, ?, 'done', ?, ?, ?) " +
        "ON CONFLICT(kid_id, date, chore_key) DO NOTHING",
      ).bind(sub.kid_id, sub.date, it.choreId, it.title, sub.slot, it.late ? 1 : 0, p, at).run();
      if (r.meta.changes) penalty += p;
    }
    await ensureGate(env, sub.kid_id, sub.date, sub.slot);
    await env.DB.prepare("UPDATE gates SET status = 'cleared', decided_by = ?, closed_at = ? WHERE kid_id = ? AND date = ? AND slot = ?")
      .bind(by, at, sub.kid_id, sub.date, sub.slot).run();
    await addPenalty(env, sub.kid_id, sub.date, penalty);
  } else {
    // Sent back: undo anything already counted as done, and redoing it now costs the late penalty.
    let refund = 0;
    if (wasApproved) {
      for (const it of items) {
        const row = await env.DB.prepare("SELECT penalty FROM chore_log WHERE kid_id = ? AND date = ? AND chore_key = ? AND status = 'done'")
          .bind(sub.kid_id, sub.date, it.choreId).first<{ penalty: number }>();
        if (!row) continue;
        refund += row.penalty;
        await env.DB.prepare("DELETE FROM chore_log WHERE kid_id = ? AND date = ? AND chore_key = ?").bind(sub.kid_id, sub.date, it.choreId).run();
      }
    }
    await ensureGate(env, sub.kid_id, sub.date, sub.slot);
    const g = await env.DB.prepare("SELECT late FROM gates WHERE kid_id = ? AND date = ? AND slot = ?").bind(sub.kid_id, sub.date, sub.slot).first<{ late: string }>();
    const late = new Set(parse<string[]>(g?.late, []));
    if (wasApproved) for (const it of items) late.add(it.choreId);
    await env.DB.prepare("UPDATE gates SET status = 'open', late = ?, decided_by = ?, closed_at = NULL WHERE kid_id = ? AND date = ? AND slot = ?")
      .bind(JSON.stringify([...late]), by, sub.kid_id, sub.date, sub.slot).run();
    await addPenalty(env, sub.kid_id, sub.date, -refund);
  }
}

/** A parent unlocked a kid by hand: clear whatever gate is open right now, with no penalty. */
export async function clearCurrentGate(w: World, kidId: string, by: string, now = Date.now()) {
  const date = localDate(w.env.TZ, new Date(now));
  for (const win of windows(w, kidId, date)) {
    if (win.start <= now && now < win.end) {
      await ensureGate(w.env, kidId, date, win.slot);
      await w.env.DB.prepare("UPDATE gates SET status = 'cleared', decided_by = ?, closed_at = ? WHERE kid_id = ? AND date = ? AND slot = ? AND status IN ('open', 'pending')")
        .bind(by, new Date(now).toISOString(), kidId, date, win.slot).run();
    }
  }
}

/* ---------- the minute job: close gates whose window ended ---------- */

export async function closeDueGates(w: World, deps: Deps, now = Date.now()) {
  const env = w.env;
  const date = localDate(env.TZ, new Date(now));
  const kidIds = [...new Set(w.routines.filter((r) => r.enabled).map((r) => r.kid_id))];
  for (const kidId of kidIds) {
    const kid = w.kids.get(kidId);
    if (!kid) continue;
    const wins = windows(w, kidId, date);
    const due = wins.filter((x) => x.end <= now);
    if (!due.length) continue;
    const rows = await todayRows(env, kidId, date);
    const doneKeys = new Set(rows.log.filter((l) => l.status === "done").map((l) => l.chore_key));
    const at = new Date(now).toISOString();
    for (const win of due) {
      const g = rows.gates.get(win.slot);
      if (g && g.status !== "open") continue;   // already closed, cleared, skipped, or waiting on a parent
      const chores = gateChores(w, win, g, doneKeys);
      const left = chores.filter((c) => !c.done);
      if (kid.day_pass_date === date) {
        await ensureGate(env, kidId, date, win.slot);
        await env.DB.prepare("UPDATE gates SET status = 'skipped', closed_at = ? WHERE kid_id = ? AND date = ? AND slot = ?").bind(at, kidId, date, win.slot).run();
        continue;
      }
      if (!chores.length || !left.length) {
        if (g) await env.DB.prepare("UPDATE gates SET status = 'cleared', closed_at = ? WHERE kid_id = ? AND date = ? AND slot = ?").bind(at, kidId, date, win.slot).run();
        continue;
      }
      const next = wins.find((x) => x.start > win.start);
      const carried: string[] = [], missed: string[] = [];
      let penalty = 0;
      for (const c of left) {
        if (c.carry && next) {
          carried.push(c.key);
        } else {
          missed.push(c.title);
          const p = penaltyMissed(w, kid);
          const r = await env.DB.prepare(
            "INSERT INTO chore_log (kid_id, date, chore_key, title, slot, status, late, penalty, at) VALUES (?, ?, ?, ?, ?, 'missed', 0, ?, ?) ON CONFLICT DO NOTHING",
          ).bind(kidId, date, c.key, c.title, win.slot, p, at).run();
          if (r.meta.changes) penalty += p;
        }
      }
      if (carried.length && next) {
        await ensureGate(env, kidId, date, next.slot);
        const ng = await env.DB.prepare("SELECT carried_in FROM gates WHERE kid_id = ? AND date = ? AND slot = ?").bind(kidId, date, next.slot).first<{ carried_in: string }>();
        const set = new Set(parse<string[]>(ng?.carried_in, []));
        carried.forEach((k) => set.add(k));
        await env.DB.prepare("UPDATE gates SET carried_in = ? WHERE kid_id = ? AND date = ? AND slot = ?").bind(JSON.stringify([...set]), kidId, date, next.slot).run();
      }
      await ensureGate(env, kidId, date, win.slot);
      await env.DB.prepare("UPDATE gates SET status = 'missed', closed_at = ? WHERE kid_id = ? AND date = ? AND slot = ?").bind(at, kidId, date, win.slot).run();
      await addPenalty(env, kidId, date, penalty);
      if (carried.length && next) {
        await deps.notifyKid(kidId, `${SLOT_TITLES[win.slot]} chores moved`,
          `${carried.length === 1 ? "1 chore moves" : `${carried.length} chores move`} to ${SLOT_TITLES[next.slot].toLowerCase()}. They cost ${penaltyLate(w, kid)} minutes once done.`);
      } else {
        await deps.notifyKid(kidId, "Routine closed", "Your apps follow the schedule again.");
      }
      if (missed.length) {
        await deps.notifyParents(`${kid.name} missed ${missed.length === 1 ? "a chore" : `${missed.length} chores`}`,
          `${missed.join(", ")} (${SLOT_TITLES[win.slot].toLowerCase()}). −${penalty} min of screen time.`, { kidId });
      }
    }
  }
}

/** Tell kid devices when a gate opens, so the checklist is fresh (the device locks on its own). */
export async function announceOpeningGates(w: World, deps: Deps, now = Date.now()) {
  const date = localDate(w.env.TZ, new Date(now));
  const kidIds = [...new Set(w.routines.filter((r) => r.enabled).map((r) => r.kid_id))];
  for (const kidId of kidIds) {
    if (w.kids.get(kidId)?.day_pass_date === date) continue;
    for (const win of windows(w, kidId, date)) {
      if (win.start <= now && now - win.start < 60_000 && win.planned.length) {
        await deps.notifyKid(kidId, `${SLOT_TITLES[win.slot]} routine`, "Chores first, then screens.");
      }
    }
  }
}

/* ---------- no-school calendar (ICS) ---------- */

/** All-day events in an ICS feed count as no-school days. Returns how many dates were found. */
export async function syncNoSchool(env: Env, url: string): Promise<number> {
  const res = await fetch(url, { headers: { accept: "text/calendar" } });
  if (!res.ok) throw new Error(`calendar returned ${res.status}`);
  const text = (await res.text()).replace(/\r?\n[ \t]/g, "");   // unfold long lines
  const dates = new Map<string, string>();
  for (const ev of text.split("BEGIN:VEVENT").slice(1)) {
    const start = ev.match(/^DTSTART;VALUE=DATE:(\d{8})/m)?.[1];
    if (!start) continue;                                         // only all-day events
    const end = ev.match(/^DTEND;VALUE=DATE:(\d{8})/m)?.[1];
    const title = (ev.match(/^SUMMARY[^:]*:(.*)$/m)?.[1] ?? "").replace(/\\,/g, ",").trim().slice(0, 80);
    const iso = (s: string) => `${s.slice(0, 4)}-${s.slice(4, 6)}-${s.slice(6, 8)}`;
    let d = iso(start);
    const last = end ? addDays(iso(end), -1) : d;                 // DTEND is exclusive
    for (let i = 0; i < 60 && d <= last; i++, d = addDays(d, 1)) dates.set(d, title);
  }
  const today = localDate(env.TZ);
  const stmts = [env.DB.prepare("DELETE FROM no_school_dates WHERE date >= ?").bind(today)];
  for (const [date, title] of dates) {
    if (date >= today) stmts.push(env.DB.prepare("INSERT OR REPLACE INTO no_school_dates (date, title) VALUES (?, ?)").bind(date, title || null));
  }
  await env.DB.batch(stmts);
  return dates.size;
}
