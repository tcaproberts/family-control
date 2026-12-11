// Family Control server: one family's kids, chores, approvals, photos, and pause state.
// Parents approve from their own phones; kid devices read their state and lock or unlock.
import { sendPush, alertPayload, APNS_MAX_BYTES, type PushMessage, type PushResult, type PushTarget } from "./apns";
import { reviewPhoto as reviewPhotoGemini, type PhotoVerdict } from "./gemini";
import { reviewPhotoClaude } from "./claude";
import * as R from "./routines";
import { pcView } from "./pc";
import { MAX_DAILY_MINUTES, deviceKindOf, pools, poolOf, type DeviceKind, type UsageRow } from "./pools";
import * as H from "./health";

export interface Env {
  DB: D1Database;
  PHOTOS: KVNamespace; // JPEG bytes, each expires on its own after PHOTO_KEEP_DAYS
  TZ: string;
  APNS_TOPIC: string;
  GEMINI_MODEL: string;
  SETUP_TOKEN?: string;
  APNS_KEY_P8?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  GEMINI_API_KEY?: string;   // older AI photo review; used only while ANTHROPIC_API_KEY isn't set
  ANTHROPIC_API_KEY?: string;  // AI photo review with Claude
  HEALTH_TOKEN?: string;   // read-only: the laptop's morning brief reads GET /api/health/status with it
}

type Role = "parent" | "kid";
interface Device { tokenHash: string; role: Role; name: string; kidId: string | null }
type Json = Record<string, unknown>;

const PHOTO_MAX_BYTES = 4_000_000;
const PHOTO_KEEP_DAYS = 7;
const REF_PREFIX = "ref-";   // a chore's "done right" photo, kept until the chore drops it
const REF_KEY = /^ref-[A-Za-z0-9_-]{8,70}\.jpg$/;
const PAIR_CODE_MINUTES = 15;
const CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"; // no 0/O, 1/I/L

/* ---------- helpers ---------- */

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
const fail = (status: number, error: string) => json({ error }, status);
const nowIso = () => new Date().toISOString();
const isObj = (x: unknown): x is Json => !!x && typeof x === "object" && !Array.isArray(x);
const str = (x: unknown, max = 200) => (typeof x === "string" ? x.trim().slice(0, max) : "");
const HHMM = /^([01]\d|2[0-3]):[0-5]\d$/;

function randomId(bytes = 12): string {
  const b = crypto.getRandomValues(new Uint8Array(bytes));
  return btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function pairCode(): string {
  const b = crypto.getRandomValues(new Uint8Array(8));
  const chars = Array.from(b, (x) => CODE_ALPHABET[x % CODE_ALPHABET.length]).join("");
  return `${chars.slice(0, 4)}-${chars.slice(4)}`;
}
const normalizeCode = (c: string) => c.toUpperCase().replace(/[^A-Z0-9]/g, "");

async function sha256Hex(data: ArrayBuffer | Uint8Array | string): Promise<string> {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
  const d = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(d)].map((x) => x.toString(16).padStart(2, "0")).join("");
}

function eq(a: string, b: string): boolean {
  const ea = new TextEncoder().encode(a), eb = new TextEncoder().encode(b);
  if (ea.length !== eb.length) return false;
  return crypto.subtle.timingSafeEqual(ea, eb);
}

/** Today's date (YYYY-MM-DD) in the family's time zone. */
function today(env: Env, at = new Date()): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: env.TZ, year: "numeric", month: "2-digit", day: "2-digit" }).format(at);
}

async function body(req: Request): Promise<Json> {
  try {
    const b = await req.json();
    return isObj(b) ? b : {};
  } catch {
    return {};
  }
}

/* ---------- auth ---------- */

function bearer(req: Request): string | null {
  const h = req.headers.get("authorization");
  return h?.startsWith("Bearer ") ? h.slice(7).trim() : null;
}

async function deviceFor(req: Request, env: Env): Promise<Device | null> {
  const token = bearer(req);
  if (!token || token.length < 20) return null;
  const hash = await sha256Hex(token);
  const row = await env.DB.prepare("SELECT token_hash, role, name, kid_id FROM devices WHERE token_hash = ?")
    .bind(hash).first<{ token_hash: string; role: Role; name: string; kid_id: string | null }>();
  if (!row) return null;
  await env.DB.prepare("UPDATE devices SET last_seen = ? WHERE token_hash = ?").bind(nowIso(), hash).run();
  return { tokenHash: row.token_hash, role: row.role, name: row.name, kidId: row.kid_id };
}

/* ---------- settings ---------- */

interface Settings {
  photoProof: boolean; aiMode: "off" | "backup" | "always"; aiWaitMinutes: number; standardChores: string[]; hiddenChores: string[];
  // Scheduled routines.
  noSchoolIcsUrl: string | null;   // a calendar of no-school days (all-day events)
  penaltyLateMinutes: number;      // a carried chore, done at a later gate
  penaltyMissedMinutes: number;    // a chore never done
  // Chore chart: every row the parent keeps on the grid, so a chore nobody has still shows (and stands out).
  choreRows: ChoreChartRow[];
}

interface ChoreChartRow { title: string; slot: R.Slot | "daily" }  // daily = the daily list

/** Chore chart rows: unique by slot and title (case-insensitive); a routine slot or "daily". */
function choreRowsIn(v: unknown, max = 150): ChoreChartRow[] {
  if (!Array.isArray(v)) return [];
  const out: ChoreChartRow[] = [];
  for (const x of v) {
    if (!isObj(x) || !(R.isSlot(x.slot) || x.slot === "daily")) continue;
    const title = str(x.title, 80);
    if (title && !out.some((o) => o.slot === x.slot && o.title.toLowerCase() === title.toLowerCase())) out.push({ title, slot: x.slot });
  }
  return out.slice(0, max);
}

/** Chore names a parent keeps in Settings to pick from when adding a chore. */
const STANDARD_MAX = 150;
function choreList(v: unknown, max = 50): string[] {
  if (!Array.isArray(v)) return [];
  const out: string[] = [];
  for (const x of v) {
    const t = typeof x === "string" ? x.trim().slice(0, 80) : "";
    if (t && !out.some((o) => o.toLowerCase() === t.toLowerCase())) out.push(t);
  }
  return out.slice(0, max);
}

/**
 * Puts chore names in the family's standard chores list (Settings → Chore list) when they aren't there yet,
 * so every chore the family gives a kid can be picked again. Names a parent deleted come back only if a
 * chore by that name is added or renamed again.
 */
function rememberChores(env: Env, titles: string[]): Promise<unknown> | undefined {
  const names = titles.map((t) => t.trim()).filter(Boolean);
  if (!names.length) return;
  return (async () => {
    const row = await env.DB.prepare("SELECT v FROM settings WHERE k = 'standardChores'").first<{ v: string }>();
    const have = choreList(row ? JSON.parse(row.v) : [], STANDARD_MAX);
    const next = choreList([...have, ...names], STANDARD_MAX);
    if (next.length === have.length) return;
    await env.DB.prepare("INSERT INTO settings (k, v) VALUES ('standardChores', ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v")
      .bind(JSON.stringify(next)).run();
  })();
}

async function readSettings(env: Env): Promise<Settings> {
  const rows = await env.DB.prepare("SELECT k, v FROM settings").all<{ k: string; v: string }>();
  const m: Json = {};
  for (const r of rows.results) m[r.k] = JSON.parse(r.v);
  const aiMode = m.aiMode === "backup" || m.aiMode === "always" ? m.aiMode : "off";
  const wait = Number(m.aiWaitMinutes);
  const mins = (v: unknown, d: number) => (typeof v === "number" && Number.isFinite(v) ? v : d);
  return { photoProof: m.photoProof === true, aiMode, aiWaitMinutes: Number.isFinite(wait) ? wait : 15,
    standardChores: choreList(m.standardChores, STANDARD_MAX), hiddenChores: choreList(m.hiddenChores, 100),
    noSchoolIcsUrl: typeof m.noSchoolIcsUrl === "string" && m.noSchoolIcsUrl ? m.noSchoolIcsUrl : null,
    penaltyLateMinutes: mins(m.penaltyLateMinutes, 15), penaltyMissedMinutes: mins(m.penaltyMissedMinutes, 30),
    choreRows: choreRowsIn(m.choreRows) };
}

/** Everything the routine engine needs, read once per request (today through a week ahead). */
async function world(env: Env, settings?: Settings): Promise<R.World> {
  const s = settings ?? await readSettings(env);
  const d = today(env);
  return R.loadWorld(env, s, R.addDays(d, -1), R.addDays(d, 8));
}

const deps = (env: Env): R.Deps => ({
  notifyKid: (kidId, title, b) => notifyKid(env, kidId, title, b),
  notifyParents: (title, b, data, category) => notifyParents(env, title, b, data, category),
});

/* ---------- reads ---------- */

interface KidRow {
  id: string; name: string; bedtime_start: string; bedtime_end: string;
  weekend_bedtime_start: string | null; weekend_bedtime_end: string | null; reminders: string;
  pause_from: string | null; pause_until: string | null; pause_indefinite: number;
  day_pass_date: string | null; day_pass_skip_bedtime: number;
  lock_mode: string; apps_block: string | null; apps_allow: string | null; apps_updated_by: string | null; apps_updated_at: string | null;
  device_apps: string | null; device_clear_seq: number; penalty_late: number | null; penalty_missed: number | null;
  never_lock_check: number; daily_minutes: number | null; screens_minutes: number | null;
}
interface ChoreRow {
  id: string; kid_id: string; title: string; needs_photo: number; sort: number;
  slot: string | null; day_types: string; approval: string; carry: number;
  weekdays: string | null; ref_photo: string | null; show_ref: number;
}
interface AnytimeRow { id: string; kid_id: string; title: string; minutes: number; sort: number; created_at: string }
interface AnytimeDoneRow {
  id: string; kid_id: string; chore_id: string; date: string; title: string; minutes: number; status: string;
  note: string | null; decided_by: string | null; decided_at: string | null; created_at: string;
}
interface SubRow {
  id: string; kid_id: string; date: string; items: string; status: string; note: string | null;
  decided_by: string | null; decided_at: string | null; ai_checked: number; ai_result: string | null; created_at: string;
  slot: string | null;
}

/** A chore's weekday picks (0 = Sunday), or null for every day. */
const weekdaysOut = (c: ChoreRow): number[] | null => {
  try { const d = c.weekdays ? JSON.parse(c.weekdays) : null; return Array.isArray(d) && d.length ? d : null; } catch { return null; }
};
/** The kid's copy only carries the reference photo when a parent turned "Kids can see it" on. */
const choreOut = (c: ChoreRow) => ({
  id: c.id, title: c.title, needsPhoto: !!c.needs_photo, weekdays: weekdaysOut(c),
  refPhoto: c.show_ref && c.ref_photo ? c.ref_photo : null, showRef: !!c.show_ref,
});
/** The parent's full copy: every setting, including the reference photo. */
const routineChoreOut = (c: ChoreRow) => ({
  id: c.id, title: c.title, needsPhoto: c.slot ? c.approval === "photo" : !!c.needs_photo, slot: c.slot,
  dayTypes: JSON.parse(c.day_types || "[]") as string[], approval: c.approval, carry: !!c.carry,
  weekdays: weekdaysOut(c), refPhoto: c.ref_photo, showRef: !!c.show_ref,
});
const subOut = (s: SubRow) => ({
  id: s.id, kidId: s.kid_id, date: s.date, items: JSON.parse(s.items), status: s.status, note: s.note,
  decidedBy: s.decided_by, decidedAt: s.decided_at, ai: s.ai_result ? JSON.parse(s.ai_result) : null, createdAt: s.created_at,
  slot: s.slot,
});

/** One "I did it" on an anytime chore. */
const anytimeDoneOut = (d: AnytimeDoneRow) => ({
  id: d.id, kidId: d.kid_id, choreId: d.chore_id, date: d.date, title: d.title, minutes: d.minutes,
  status: d.status, note: d.note, decidedBy: d.decided_by, decidedAt: d.decided_at, createdAt: d.created_at,
});

/**
 * Anytime chores: optional extras, each worth its own minutes once a parent approves. They never count
 * toward unlocking or a routine gate. `today` is the latest "I did it" on each chore today (null = not
 * done yet); `requests` is every one today, newest first, including chores since taken off the list.
 */
function anytimeOut(chores: AnytimeRow[], done: AnytimeDoneRow[], earned: number) {
  const latest = new Map<string, AnytimeDoneRow>();
  for (const d of done) if (!latest.has(d.chore_id)) latest.set(d.chore_id, d);   // done is newest first
  return {
    chores: chores.map((c) => {
      const d = latest.get(c.id);
      return { id: c.id, title: c.title, minutes: c.minutes, today: d ? anytimeDoneOut(d) : null };
    }),
    requests: done.map(anytimeDoneOut),
    earnedMinutes: earned,
  };
}

const ANYTIME_MAX_MINUTES = 60;
const ANYTIME_MAX_CHORES = 30;
const anytimeMinutesIn = (x: unknown): number | undefined =>
  typeof x === "number" && Number.isFinite(x) && x >= 1 && x <= ANYTIME_MAX_MINUTES ? Math.round(x) : undefined;

const LOCK_MODES = ["blockChosen", "allowOnlyChosen"] as const;
const SELECTION_MAX = 256_000; // an encoded FamilyActivitySelection; a few hundred bytes per app
const BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

/** The app lists a parent set, plus what the kid's device picked on its own. */
function appsOut(k: KidRow) {
  let onDevice: unknown = null;
  try { onDevice = k.device_apps ? JSON.parse(k.device_apps) : null; } catch { onDevice = null; }
  return {
    mode: LOCK_MODES.includes(k.lock_mode as (typeof LOCK_MODES)[number]) ? k.lock_mode : "blockChosen",
    block: k.apps_block, allow: k.apps_allow,
    updatedBy: k.apps_updated_by, updatedAt: k.apps_updated_at,
    onDevice, clearSeq: k.device_clear_seq ?? 0,
  };
}

/** A selection from the app: base64 text, null to clear, or undefined to leave as is. */
function selectionIn(x: unknown): string | null | undefined | Error {
  if (x === undefined) return undefined;
  if (x === null || x === "") return null;
  if (typeof x !== "string" || x.length > SELECTION_MAX || !BASE64.test(x)) return new Error("bad app list");
  return x;
}

/** Counts the kid's device reports for its own picks: {block:{apps,categories,sites}, allow:{...}}. */
function countsIn(x: unknown): Json | null {
  if (!isObj(x)) return null;
  const out: Json = {};
  for (const mode of ["block", "allow", "always"]) {
    const c = x[mode];
    if (!isObj(c)) continue;
    const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? Math.max(0, Math.min(10_000, Math.floor(v))) : 0);
    out[mode] = { apps: n(c.apps), categories: n(c.categories), sites: n(c.sites) };
  }
  return out;
}

/** from = a Lock In countdown that hasn't started yet (null once locked). until = when it ends. */
function pauseOut(k: KidRow) {
  const now = new Date();
  const until = k.pause_until && new Date(k.pause_until) > now ? k.pause_until : null;
  const indefinite = !!k.pause_indefinite;
  const on = indefinite || !!until;
  const from = on && k.pause_from && new Date(k.pause_from) > now ? k.pause_from : null;
  return { indefinite: on && indefinite, until, from };
}

function dayPassOut(env: Env, k: KidRow) {
  const active = k.day_pass_date === today(env);
  return { active, skipBedtime: active && !!k.day_pass_skip_bedtime };
}

const MAX_LOCK_IN_MINUTES = 240;

async function kidView(env: Env, kidId: string, w?: R.World) {
  const date = today(env);
  w ??= await world(env);
  const [k, chores, day, sub, use, anyChores, anyDone] = await env.DB.batch([
    env.DB.prepare("SELECT * FROM kids WHERE id = ?").bind(kidId),
    env.DB.prepare("SELECT * FROM chores WHERE kid_id = ? AND active = 1 ORDER BY sort, created_at").bind(kidId),
    env.DB.prepare("SELECT approved, decided_by, bonus_minutes, penalty_minutes, used_minutes, used_at, phone_extra, screens_extra, earned_minutes FROM days WHERE kid_id = ? AND date = ?").bind(kidId, date),
    // The old daily request. Routine requests show inside `routine`.
    env.DB.prepare("SELECT * FROM submissions WHERE kid_id = ? AND date = ? AND slot IS NULL ORDER BY created_at DESC LIMIT 1").bind(kidId, date),
    env.DB.prepare("SELECT kind, minutes, at FROM device_usage WHERE kid_id = ? AND date = ?").bind(kidId, date),
    env.DB.prepare("SELECT * FROM anytime_chores WHERE kid_id = ? AND active = 1 ORDER BY sort, created_at").bind(kidId),
    env.DB.prepare("SELECT * FROM anytime_done WHERE kid_id = ? AND date = ? ORDER BY created_at DESC").bind(kidId, date),
  ]);
  const kid = k.results[0] as KidRow | undefined;
  if (!kid) return null;
  const d = day.results[0] as DayRow | undefined;
  const s = sub.results[0] as SubRow | undefined;
  return {
    kid: {
      id: kid.id, name: kid.name, bedtimeStart: kid.bedtime_start, bedtimeEnd: kid.bedtime_end,
      weekendBedtimeStart: kid.weekend_bedtime_start, weekendBedtimeEnd: kid.weekend_bedtime_end,
      reminders: JSON.parse(kid.reminders || "[]") as string[],
      neverLockCheck: !!kid.never_lock_check,
    },
    date,
    // Today's daily list (kids without routines): chores picked for another weekday are left off.
    // Routine chores are in routineChores; dailyChores is the whole daily list, for the chore chart.
    chores: (chores.results as ChoreRow[]).filter((c) => !c.slot && R.onWeekday(c.weekdays, date)).map(choreOut),
    dailyChores: (chores.results as ChoreRow[]).filter((c) => !c.slot).map(routineChoreOut),
    routineChores: (chores.results as ChoreRow[]).filter((c) => !!c.slot).map(routineChoreOut),
    routines: R.routinesOut(w, kidId),
    routine: await R.routineView(w, kidId),
    penalties: { late: kid.penalty_late, missed: kid.penalty_missed },
    approved: !!d?.approved,
    approvedBy: d?.decided_by ?? null,
    submission: s ? subOut(s) : null,
    pause: pauseOut(kid),
    dayPass: dayPassOut(env, kid),
    bonusMinutes: d?.bonus_minutes ?? 0,
    screenTime: screenTimeOut(kid, d, use.results as unknown as UsageRow[]),
    apps: appsOut(kid),
    anytime: anytimeOut(anyChores.results as AnytimeRow[], anyDone.results as AnytimeDoneRow[], d?.earned_minutes ?? 0),
  };
}

interface DayRow {
  approved: number; decided_by: string | null; bonus_minutes: number; penalty_minutes: number;
  used_minutes: number | null; used_at: string | null; phone_extra: number; screens_extra: number;
  earned_minutes?: number;
}

/**
 * Standard screen time, in two pools (pools.ts): the phone, and the iPad and PC together. Once chores
 * are done, the apps that lock stay open for each pool's minutes; then that pool locks until the next
 * morning. Approval bonuses and penalties count in both pools. allowance null = no limit. A Day Pass
 * lifts both. The top-level fields are the phone pool, as before the split.
 */
function screenTimeOut(kid: KidRow, d: DayRow | undefined, usage: UsageRow[]) {
  return pools({
    phoneDaily: kid.daily_minutes, screensDaily: kid.screens_minutes,
    bonus: d?.bonus_minutes ?? 0, earned: d?.earned_minutes ?? 0, penalty: d?.penalty_minutes ?? 0,
    phoneExtra: d?.phone_extra ?? 0, screensExtra: d?.screens_extra ?? 0,
    usage, legacyUsed: d?.used_minutes ?? null, legacyUsedAt: d?.used_at ?? null,
  });
}

async function familyView(env: Env) {
  const kids = await env.DB.prepare("SELECT id FROM kids ORDER BY created_at").all<{ id: string }>();
  const settings = await readSettings(env);
  const w = await world(env, settings);
  const views = [];
  for (const k of kids.results) views.push(await kidView(env, k.id, w));
  const devices = await env.DB.prepare("SELECT role, name, kid_id, last_seen, platform FROM devices ORDER BY created_at").all();
  return { kids: views.filter(Boolean), settings, routines: R.familyRoutines(w, today(env)), devices: devices.results, serverTime: nowIso(),
    health: await healthNow(env, settings) };
}

/** The red items right now (empty = all green). */
async function healthNow(env: Env, settings?: Settings) {
  const s = settings ?? await readSettings(env);
  try {
    const red = H.evaluate(await H.loadHealth(env, s.aiMode, s.aiWaitMinutes));
    return { red, line: H.briefLine(red), checkedAt: nowIso() };
  } catch (e) {
    console.error("health check failed", e);
    return { red: [] as H.RedItem[], line: "Family Control: the health check itself failed. Look at the server logs.", checkedAt: nowIso(), failed: true };
  }
}

/* ---------- push ---------- */

async function pushTargets(env: Env, where: string, ...binds: unknown[]): Promise<PushTarget[]> {
  const rows = await env.DB.prepare(`SELECT token_hash, apns_token, apns_env FROM devices WHERE apns_token IS NOT NULL AND ${where}`)
    .bind(...binds).all<{ token_hash: string; apns_token: string; apns_env: string }>();
  return rows.results.map((r) => ({ token: r.apns_token, sandbox: r.apns_env !== "production", id: r.token_hash }));
}

/** Keep Apple's answer per device, so the health check sees a phone that stopped getting pushes. */
const recordPush = (env: Env) => (results: PushResult[]) =>
  H.recordPush(env, results.filter((r) => r.target.id).map((r) => ({ tokenHash: r.target.id!, ok: r.ok, error: r.error })));

async function notifyParents(env: Env, title: string, bodyText: string, data: Json, category?: string) {
  const targets = await pushTargets(env, "role = 'parent'");
  await sendPush(env, targets, { title, body: bodyText, data, category }, recordPush(env));
}

/**
 * The kid's lock state, small enough to ride in a push (`fc`). The iOS app and its Notification
 * Service Extension apply it without a network call (ios/Shared/LockSync.swift, PushLock), so locks
 * and unlocks take effect even if the app is closed. Times are Unix seconds; `ts` (ms) lets the
 * device drop a push that is older than the state it already has. The parent's app lists are too
 * large for a push; those still arrive when the app refreshes.
 */
async function lockSnapshot(env: Env, kidId: string, maxWindows = 21): Promise<Json | null> {
  const v = await kidView(env, kidId);
  if (!v) return null;
  const secs = (iso: string | null) => (iso ? Date.parse(iso) / 1000 : null);
  const plan = v.routine.on ? v.routine.plan : [];
  const routine: Json = {
    on: v.routine.on,
    windows: plan.slice(0, maxWindows).map((p) => ({ k: p.key, s: secs(p.start), e: secs(p.end) })),
  };
  if (plan.length > maxWindows) routine.partial = true; // the device keeps the later windows it knows
  return {
    v: 1, ts: Date.now(), date: v.date, approved: v.approved,
    pause: { indefinite: v.pause.indefinite, until: secs(v.pause.until), from: secs(v.pause.from) },
    dayPass: v.dayPass,
    bed: { start: v.kid.bedtimeStart, end: v.kid.bedtimeEnd, wstart: v.kid.weekendBedtimeStart, wend: v.kid.weekendBedtimeEnd },
    reminders: v.kid.reminders,
    routine,
    // Standard screen time: d = the daily minutes (0 = no limit; used on a new day before the server
    // is heard from), a = today's allowance with bonuses and penalties (null = no limit). These are
    // the phone's; t is the same for an iPad, whose allowance leaves out what the PC has used.
    time: {
      d: v.screenTime.dailyMinutes, a: v.screenTime.allowance,
      t: { d: v.screenTime.screens.dailyMinutes, a: v.screenTime.screens.ipadAllowance },
    },
  };
}

/**
 * Tell a kid's devices about a change: an alert (mutable-content, so the Notification Service
 * Extension applies the lock state) plus a silent background push (content-available, so the app
 * applies it and refreshes). Both carry the lock state when it fits in Apple's 4 KB.
 */
async function notifyKid(env: Env, kidId: string, title: string, bodyText: string) {
  const targets = await pushTargets(env, "role = 'kid' AND kid_id = ?", kidId);
  if (!targets.length) return;
  const base: PushMessage = { title, body: bodyText, data: { refresh: true }, contentAvailable: true };
  let msg = base;
  try {
    // Fewer gate windows if the week doesn't fit; then no reminders; then a plain "refresh" push.
    for (const [windows, reminders] of [[21, true], [6, true], [6, false]] as const) {
      const fc = await lockSnapshot(env, kidId, windows);
      if (!fc) break;
      if (!reminders) delete fc.reminders;
      const withState: PushMessage = { ...base, data: { refresh: true, fc }, mutableContent: true };
      if (new TextEncoder().encode(alertPayload(withState)).length <= APNS_MAX_BYTES) { msg = withState; break; }
    }
  } catch (e) {
    console.warn("lock snapshot failed; sending a refresh-only push", e);
  }
  await sendPush(env, targets, msg, recordPush(env));
}

/* ---------- decisions ---------- */

async function decide(env: Env, sub: SubRow, approve: boolean, by: string, note: string | null, bonus = 0, wasApproved = false) {
  const at = nowIso();
  if (sub.slot) {
    // A routine request: the gate clears (or opens again), and nothing changes the old daily gate.
    await env.DB.batch([
      env.DB.prepare("UPDATE submissions SET status = ?, note = ?, decided_by = ?, decided_at = ? WHERE id = ?")
        .bind(approve ? "approved" : "sent_back", note, by, at, sub.id),
      ...(approve && bonus ? [env.DB.prepare(
        "INSERT INTO days (kid_id, date, approved, bonus_minutes) VALUES (?, ?, 0, ?) " +
        "ON CONFLICT(kid_id, date) DO UPDATE SET bonus_minutes = bonus_minutes + excluded.bonus_minutes").bind(sub.kid_id, sub.date, bonus)] : []),
    ]);
    const w = await world(env);
    await R.decideRoutine(w, deps(env), { ...sub, slot: sub.slot }, approve, by, wasApproved);
    const title = R.SLOT_TITLES[sub.slot as R.Slot] ?? "Routine";
    if (by !== "Auto") {
      await notifyKid(env, sub.kid_id,
        approve ? `${title} approved${bonus ? `, plus ${bonus} bonus minutes!` : "!"}` : `${title}: sent back`,
        approve ? `${by} approved your chores.` : (note || "Take another look and send it again."));
    }
    if (by === "AI") {
      const kid = await env.DB.prepare("SELECT name FROM kids WHERE id = ?").bind(sub.kid_id).first<{ name: string }>();
      await notifyParents(env, `AI ${approve ? "approved" : "sent back"} ${kid?.name ?? "a kid"}'s ${title.toLowerCase()} chores`,
        note || "Tap to see the photos.", { submissionId: sub.id });
    }
    return;
  }
  const stmts = [
    env.DB.prepare("UPDATE submissions SET status = ?, note = ?, decided_by = ?, decided_at = ? WHERE id = ?")
      .bind(approve ? "approved" : "sent_back", note, by, at, sub.id),
  ];
  if (approve) {
    stmts.push(env.DB.prepare(
      "INSERT INTO days (kid_id, date, approved, decided_by, decided_at, bonus_minutes) VALUES (?, ?, 1, ?, ?, ?) " +
      "ON CONFLICT(kid_id, date) DO UPDATE SET approved = 1, decided_by = excluded.decided_by, decided_at = excluded.decided_at, " +
      "bonus_minutes = bonus_minutes + excluded.bonus_minutes",
    ).bind(sub.kid_id, sub.date, by, at, bonus));
  }
  await env.DB.batch(stmts);
  const kid = await env.DB.prepare("SELECT name FROM kids WHERE id = ?").bind(sub.kid_id).first<{ name: string }>();
  await notifyKid(env, sub.kid_id,
    approve ? (bonus ? `Approved, plus ${bonus} bonus minutes!` : "Approved! Apps are unlocked.") : "Sent back",
    approve ? `${by} approved your chores${bonus ? " and liked your attitude" : ""}.` : (note || "Take another look at your chores."));
  if (by === "AI") {
    await notifyParents(env, `AI ${approve ? "approved" : "sent back"} ${kid?.name ?? "a kid"}'s chores`,
      note || "Tap to see the photos.", { submissionId: sub.id });
  }
}

/**
 * A parent's answer to an anytime chore. Approve adds its minutes to today's earned time (both pools)
 * on the day the kid asked; send back lets the kid ask again today. Either way the kid hears.
 */
async function decideAnytime(env: Env, d: AnytimeDoneRow, approve: boolean, by: string, note: string | null) {
  const at = nowIso();
  await env.DB.batch([
    env.DB.prepare("UPDATE anytime_done SET status = ?, note = ?, decided_by = ?, decided_at = ? WHERE id = ?")
      .bind(approve ? "approved" : "sent_back", note, by, at, d.id),
    ...(approve ? [env.DB.prepare(
      "INSERT INTO days (kid_id, date, approved, earned_minutes) VALUES (?, ?, 0, ?) " +
      "ON CONFLICT(kid_id, date) DO UPDATE SET earned_minutes = earned_minutes + excluded.earned_minutes").bind(d.kid_id, d.date, d.minutes)] : []),
  ]);
  await notifyKid(env, d.kid_id,
    approve ? `+${d.minutes} minutes earned!` : `${d.title}: sent back`,
    approve ? `${by} approved "${d.title}".` : (note || `${by} sent "${d.title}" back. Take another look.`));
}

/** Which AI reviews photos: Claude when its key is set, else Gemini while its key is still there. */
const aiKey = (env: Env) => !!(env.ANTHROPIC_API_KEY || env.GEMINI_API_KEY);
const reviewPhoto = (env: Env, chore: string, jpeg: Uint8Array, ref?: Uint8Array) =>
  env.ANTHROPIC_API_KEY ? reviewPhotoClaude(env, chore, jpeg, ref) : reviewPhotoGemini(env, chore, jpeg, ref);

/** The AI looks at each photo. All done → approve; any clearly not done → send back; otherwise wait for a parent. */
async function aiReview(env: Env, sub: SubRow) {
  if (!aiKey(env)) return;
  const items = JSON.parse(sub.items) as { choreId: string; title: string; photoKey?: string; duplicate?: boolean }[];
  const photoItems = items.filter((i) => i.photoKey);
  if (!photoItems.length) {
    await env.DB.prepare("UPDATE submissions SET ai_checked = 1, ai_result = ? WHERE id = ?")
      .bind(JSON.stringify({ skipped: "no photos to review" }), sub.id).run();
    return;
  }
  const results: (PhotoVerdict & { choreId: string; title: string })[] = [];
  let asked = false; // whether the AI was called at all (duplicates and missing photos skip it)
  for (const item of photoItems) {
    if (item.duplicate) {
      results.push({ choreId: item.choreId, title: item.title, verdict: "not_done", reason: "This is the same photo as an earlier day." });
      continue;
    }
    const buf = await env.PHOTOS.get(item.photoKey!, "arrayBuffer");
    if (!buf) {
      results.push({ choreId: item.choreId, title: item.title, verdict: "unsure", reason: "Photo missing." });
      continue;
    }
    // The parent's "done right" photo for this chore, when there is one, to compare against.
    let ref: Uint8Array | undefined;
    if (!item.choreId.startsWith("s:")) {
      const c = await env.DB.prepare("SELECT ref_photo FROM chores WHERE id = ?").bind(item.choreId).first<{ ref_photo: string | null }>();
      const rb = c?.ref_photo ? await env.PHOTOS.get(c.ref_photo, "arrayBuffer") : null;
      if (rb) ref = new Uint8Array(rb);
    }
    const v = await reviewPhoto(env, item.title, new Uint8Array(buf), ref);
    asked = true;
    results.push({ choreId: item.choreId, title: item.title, ...v });
  }
  // The health check keeps whether the AI answered; the error text stays out of what parents see.
  const failed = results.find((r) => r.error);
  if (asked) await H.recordAi(env, !failed, failed?.error);
  for (const r of results) delete r.error;
  await env.DB.prepare("UPDATE submissions SET ai_checked = 1, ai_result = ? WHERE id = ?")
    .bind(JSON.stringify(results), sub.id).run();

  // A parent may have decided while the AI was looking.
  const fresh = await env.DB.prepare("SELECT * FROM submissions WHERE id = ?").bind(sub.id).first<SubRow>();
  if (!fresh || fresh.status !== "pending") return;

  const notDone = results.filter((r) => r.verdict === "not_done");
  if (notDone.length) {
    await decide(env, fresh, false, "AI", notDone.map((r) => `${r.title}: ${r.reason}`).join(" "));
  } else if (results.every((r) => r.verdict === "done")) {
    await decide(env, fresh, true, "AI", results.map((r) => `${r.title}: ${r.reason}`).join(" "));
  } else {
    await notifyParents(env, "AI wasn't sure", "A chore photo needs a parent to look.", { submissionId: sub.id });
  }
}

/* ---------- routes ---------- */

async function handle(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const url = new URL(req.url);
  const path = url.pathname;
  const m = req.method;

  if (path === "/" || path === "/api/health") return json({ ok: true, app: "family-control" });

  // Windows PC setup: `irm https://family.sugarwatch.net/pc | iex` in an admin PowerShell.
  if (path === "/pc" && m === "GET") {
    const r = await fetch("https://raw.githubusercontent.com/tcaproberts/family-control/main/windows/install.ps1");
    if (!r.ok) return fail(502, "Couldn't fetch the installer. Try again in a minute.");
    return new Response(await r.text(), { headers: { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" } });
  }

  // Health for the laptop's morning brief (read-only, its own secret): { red: [...], line }.
  if (path === "/api/health/status" && m === "GET") {
    const t = bearer(req);
    if (!env.HEALTH_TOKEN || !t || !eq(t, env.HEALTH_TOKEN)) return fail(401, "unauthorized");
    return json(await healthNow(env));
  }

  // Pairing: a code from a parent (or the setup script) turns into a device token.
  if (path === "/api/pair" && m === "POST") {
    const b = await body(req);
    const code = normalizeCode(str(b.code, 20));
    if (code.length !== 8) return fail(400, "Enter the 8-character code.");
    const hash = await sha256Hex(code);
    const row = await env.DB.prepare("SELECT * FROM pair_codes WHERE code_hash = ?").bind(hash)
      .first<{ role: Role; name: string; kid_id: string | null; expires_at: string }>();
    if (!row || new Date(row.expires_at) < new Date()) return fail(403, "That code is wrong or expired. Ask a parent for a new one.");
    const token = randomId(32);
    const deviceName = str(b.deviceName, 60) || row.name;
    await env.DB.batch([
      env.DB.prepare("DELETE FROM pair_codes WHERE code_hash = ?").bind(hash),
      env.DB.prepare("INSERT INTO devices (token_hash, role, name, kid_id, created_at) VALUES (?, ?, ?, ?, ?)")
        .bind(await sha256Hex(token), row.role, row.role === "parent" ? row.name : deviceName, row.kid_id, nowIso()),
    ]);
    const kid = row.kid_id ? await env.DB.prepare("SELECT id, name FROM kids WHERE id = ?").bind(row.kid_id).first() : null;
    return json({ token, role: row.role, name: row.name, kid });
  }

  // Setup script (laptop only): create a parent pairing code.
  if (path === "/api/setup/parent-code" && m === "POST") {
    const t = bearer(req);
    if (!env.SETUP_TOKEN || !t || !eq(t, env.SETUP_TOKEN)) return fail(401, "unauthorized");
    const b = await body(req);
    const name = str(b.name, 40) || "Parent";
    return json(await makeCode(env, "parent", name, null));
  }

  const dev = await deviceFor(req, env);
  if (!dev) return fail(401, "This device isn't paired.");

  if (path === "/api/me" && m === "GET") return json({ role: dev.role, name: dev.name, kidId: dev.kidId });

  if (path === "/api/device/push" && m === "PUT") {
    const b = await body(req);
    const token = str(b.apnsToken, 200);
    if (!/^[0-9a-f]{32,200}$/i.test(token)) return fail(400, "bad push token");
    const envName = b.env === "production" ? "production" : "sandbox";
    await env.DB.prepare("UPDATE devices SET apns_token = ?, apns_env = ? WHERE token_hash = ?").bind(token, envName, dev.tokenHash).run();
    return json({ ok: true });
  }

  if (path === "/api/device" && m === "DELETE") {
    await env.DB.prepare("DELETE FROM devices WHERE token_hash = ?").bind(dev.tokenHash).run();
    return json({ ok: true });
  }

  // Photos: parents see all; a kid sees their own. A chore's "done right" photo (ref-...) is a
  // parent's; a kid sees it only on their own chore, and only when a parent turned "Kids can see it" on.
  const photoMatch = path.match(/^\/api\/photos\/([A-Za-z0-9_-]{8,80}\.jpg)$/);
  if (photoMatch && m === "GET") {
    const key = photoMatch[1];
    if (key.startsWith(REF_PREFIX)) {
      if (dev.role === "kid") {
        const ok = await env.DB.prepare("SELECT 1 FROM chores WHERE ref_photo = ? AND kid_id = ? AND active = 1 AND show_ref = 1 LIMIT 1")
          .bind(key, dev.kidId).first();
        if (!ok) return fail(404, "not found");
      }
    } else {
      const meta = await env.DB.prepare("SELECT kid_id FROM photos WHERE key = ?").bind(key).first<{ kid_id: string }>();
      if (!meta || (dev.role === "kid" && meta.kid_id !== dev.kidId)) return fail(404, "not found");
    }
    const buf = await env.PHOTOS.get(key, "arrayBuffer");
    if (!buf) return fail(404, "not found");
    return new Response(buf, { headers: { "content-type": "image/jpeg", "cache-control": "private, max-age=86400" } });
  }

  if (dev.role === "kid") return kidRoutes(req, env, ctx, dev, path, m);
  return parentRoutes(req, env, ctx, dev, path, m);
}

/** Tell every kid device to refresh (routines depend on the day type and the shared chore rotation). */
async function refreshAllKids(env: Env, ctx: ExecutionContext, title: string, text: string) {
  const kids = (await env.DB.prepare("SELECT id FROM kids").all<{ id: string }>()).results;
  ctx.waitUntil(Promise.all(kids.map((k) => notifyKid(env, k.id, title, text))));
}

/** A shared chore from a parent. On create every field is required except dayTypes, approval, and carry. */
async function sharedIn(env: Env, b: Json, create: boolean) {
  const title = str(b.title, 80);
  if (create && !title) return fail(400, "title required");
  if ((create || b.slot !== undefined) && !R.isSlot(b.slot)) return fail(400, "slot must be morning, after_school, or evening");
  let kidIds: string[] | undefined;
  if (create || b.kidIds !== undefined) {
    if (!Array.isArray(b.kidIds)) return fail(400, "kidIds must be a list");
    const ids = [...new Set(b.kidIds.filter((x): x is string => typeof x === "string"))];
    const known = new Set((await env.DB.prepare("SELECT id FROM kids").all<{ id: string }>()).results.map((k) => k.id));
    kidIds = ids.filter((id) => known.has(id));
    if (!kidIds.length) return fail(400, "Pick at least one kid for the rotation.");
  }
  return {
    title: title || undefined,
    slot: R.isSlot(b.slot) ? b.slot : undefined,
    dayTypes: R.dayTypesIn(b.dayTypes) ?? (create ? [...R.DAY_TYPES] : undefined),
    approval: R.isApproval(b.approval) ? b.approval : create ? ("photo" as const) : undefined,
    carry: typeof b.carry === "boolean" ? b.carry : create ? true : undefined,
    // undefined = leave as is; null = every day.
    weekdays: b.weekdays === undefined ? (create ? null : undefined) : R.weekdaysIn(b.weekdays),
    kidIds,
  };
}

/**
 * The chore chart's Save. Body (every part optional):
 *   add:       [{ kidId, title, slot, approval?, carry?, dayTypes?, weekdays?, refPhoto?, showRef? }]
 *              a chore for that kid (skipped if they have it). slot "daily" = the daily list (kids without
 *              routines); approval "photo" = a photo is needed.
 *   update:    [{ id, title?, slot?, approval?, carry?, dayTypes?, weekdays?, refPhoto?, showRef? }]
 *              change a kid's chore (routine or daily). slot moves it to another routine or the daily list.
 *              weekdays: [0-6] (0 = Sunday), or null for every day. refPhoto: a "ref-" key from
 *              /api/reference-photo, or null to drop it. showRef: the kid can see the reference photo.
 *   remove:    [choreId]                                             chores to take off
 *   shared:    [{ id, kidIds }]                                      who a shared chore rotates between (at least one kid)
 *   reminders: [{ kidId, list }]                                     a kid's bedtime reminders (replaces the list)
 *   rows:      [{ title, slot }]                                     the chart's rows, kept so a chore nobody has still shows
 * Everything is checked first, then written in one batch, with one "Chores updated" push per kid touched.
 */
async function choreChart(env: Env, ctx: ExecutionContext, b: Json): Promise<Response> {
  const kidIds = new Set((await env.DB.prepare("SELECT id FROM kids").all<{ id: string }>()).results.map((k) => k.id));
  const stmts: D1PreparedStatement[] = [];
  const touched = new Set<string>();
  const list = (x: unknown) => (Array.isArray(x) ? x : []);

  const adds = list(b.add);
  const updates = list(b.update);
  const removes = list(b.remove).filter((x): x is string => typeof x === "string");
  const shared = list(b.shared);
  const reminders = list(b.reminders);
  if (adds.length + updates.length + removes.length + shared.length + reminders.length > 600) return fail(400, "Too many changes at once.");

  const existing = (await env.DB.prepare("SELECT id, kid_id, title, slot, ref_photo FROM chores WHERE active = 1")
    .all<{ id: string; kid_id: string; title: string; slot: string | null; ref_photo: string | null }>()).results;
  const keyOf = (kidId: string, slot: string | null, title: string) => `${kidId}|${slot ?? "daily"}|${title.toLowerCase()}`;
  const has = new Set(existing.map((c) => keyOf(c.kid_id, c.slot, c.title)));
  const byId = new Map(existing.map((c) => [c.id, c]));
  const slotIn = (x: unknown): string | null | undefined => (x === "daily" ? null : R.isSlot(x) ? x : undefined);
  // undefined = leave as is; null = none.
  const refIn = (x: unknown): string | null | undefined =>
    x === null ? null : typeof x === "string" && REF_KEY.test(x) ? x : undefined;
  const weekdaysJson = (x: unknown) => { const d = R.weekdaysIn(x); return d ? JSON.stringify(d) : null; };
  const dropped = new Set<string>();   // reference photos no longer on a chore, removed from storage after
  const named: string[] = [];          // chore names added or renamed here, for the standard chores list

  for (const id of removes) {
    const c = byId.get(id);
    if (!c) continue;   // already gone
    stmts.push(env.DB.prepare("UPDATE chores SET active = 0 WHERE id = ?").bind(id));
    has.delete(keyOf(c.kid_id, c.slot, c.title));
    byId.delete(id);
    touched.add(c.kid_id);
  }

  for (const u of updates) {
    if (!isObj(u) || typeof u.id !== "string") return fail(400, "A chore change needs the chore's id.");
    const c = byId.get(u.id);
    if (!c) continue;
    const title = str(u.title, 80) || c.title;
    const moved = u.slot === undefined ? undefined : slotIn(u.slot);
    const slot = moved === undefined ? c.slot : moved;
    if (title !== c.title || slot !== c.slot) {
      const key = keyOf(c.kid_id, slot, title);
      // Leave it where it was if the kid already has a chore by that name there.
      if (!has.has(key) || key === keyOf(c.kid_id, c.slot, c.title)) {
        has.delete(keyOf(c.kid_id, c.slot, c.title));
        has.add(key);
        stmts.push(env.DB.prepare("UPDATE chores SET title = ?, slot = ? WHERE id = ?").bind(title, slot, u.id));
        if (title !== c.title) named.push(title);
        c.title = title; c.slot = slot;
      }
    }
    if (u.weekdays !== undefined) stmts.push(env.DB.prepare("UPDATE chores SET weekdays = ? WHERE id = ?").bind(weekdaysJson(u.weekdays), u.id));
    const ref = refIn(u.refPhoto);
    if (ref !== undefined && ref !== c.ref_photo) {
      stmts.push(env.DB.prepare("UPDATE chores SET ref_photo = ? WHERE id = ?").bind(ref, u.id));
      if (c.ref_photo) dropped.add(c.ref_photo);
      c.ref_photo = ref;
    }
    if (typeof u.showRef === "boolean") stmts.push(env.DB.prepare("UPDATE chores SET show_ref = ? WHERE id = ?").bind(u.showRef ? 1 : 0, u.id));
    if (R.isApproval(u.approval)) {
      stmts.push(env.DB.prepare("UPDATE chores SET approval = ?, needs_photo = ? WHERE id = ?").bind(u.approval, u.approval === "photo" ? 1 : 0, u.id));
    }
    if (typeof u.carry === "boolean") stmts.push(env.DB.prepare("UPDATE chores SET carry = ? WHERE id = ?").bind(u.carry ? 1 : 0, u.id));
    const dts = R.dayTypesIn(u.dayTypes);
    if (dts) stmts.push(env.DB.prepare("UPDATE chores SET day_types = ? WHERE id = ?").bind(JSON.stringify(dts), u.id));
    touched.add(c.kid_id);
  }

  const now = nowIso();
  for (const a of adds) {
    if (!isObj(a)) return fail(400, "Each added chore needs a kid, a title, and a routine.");
    const title = str(a.title, 80);
    const kidId = typeof a.kidId === "string" ? a.kidId : "";
    const slot = slotIn(a.slot);
    if (!title || !kidIds.has(kidId) || slot === undefined) return fail(400, "Each added chore needs a kid, a title, and a routine.");
    const key = keyOf(kidId, slot, title);
    if (has.has(key)) continue;
    has.add(key);
    named.push(title);
    const approval = R.isApproval(a.approval) ? a.approval : slot ? "self" : "parent";
    const dayTypes = R.dayTypesIn(a.dayTypes) ?? [...R.DAY_TYPES];
    stmts.push(env.DB.prepare("INSERT INTO chores (id, kid_id, title, needs_photo, sort, created_at, slot, day_types, approval, carry, weekdays, ref_photo, show_ref) " +
      "VALUES (?, ?, ?, ?, (SELECT COALESCE(MAX(sort), 0) + 1 FROM chores WHERE kid_id = ?), ?, ?, ?, ?, ?, ?, ?, ?)")
      .bind(randomId(9), kidId, title, approval === "photo" ? 1 : 0, kidId, now, slot, JSON.stringify(dayTypes), approval, a.carry === false ? 0 : 1,
        weekdaysJson(a.weekdays), refIn(a.refPhoto) ?? null, a.showRef === true ? 1 : 0));
    touched.add(kidId);
  }

  for (const s of shared) {
    if (!isObj(s) || typeof s.id !== "string" || !Array.isArray(s.kidIds)) return fail(400, "A shared chore change needs its id and kids.");
    const row = await env.DB.prepare("SELECT kid_ids FROM shared_chores WHERE id = ? AND active = 1").bind(s.id).first<{ kid_ids: string }>();
    if (!row) continue;
    const ids = [...new Set(s.kidIds.filter((x): x is string => typeof x === "string" && kidIds.has(x)))];
    if (!ids.length) return fail(400, "A shared chore needs at least one kid in its rotation.");
    stmts.push(env.DB.prepare("UPDATE shared_chores SET kid_ids = ? WHERE id = ?").bind(JSON.stringify(ids), s.id));
    // Kids in a changed rotation (before or after) all refresh: the chore can move between any of them.
    for (const id of [...(JSON.parse(row.kid_ids || "[]") as string[]), ...ids]) touched.add(id);
  }

  for (const r of reminders) {
    if (!isObj(r) || typeof r.kidId !== "string" || !kidIds.has(r.kidId) || !Array.isArray(r.list)) {
      return fail(400, "A reminder change needs a kid and a list.");
    }
    const items = r.list.map((x) => str(x, 80)).filter(Boolean).slice(0, 12);
    stmts.push(env.DB.prepare("UPDATE kids SET reminders = ? WHERE id = ?").bind(JSON.stringify(items), r.kidId));
    touched.add(r.kidId);
  }

  if (Array.isArray(b.rows)) {
    // A row new to the chart (even one nobody has yet) goes in the standard chores list too.
    const kept = new Set((await readSettings(env)).choreRows.map((r) => r.title.toLowerCase()));
    for (const r of choreRowsIn(b.rows)) if (!kept.has(r.title.toLowerCase())) named.push(r.title);
    stmts.push(env.DB.prepare("INSERT INTO settings (k, v) VALUES ('choreRows', ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v")
      .bind(JSON.stringify(choreRowsIn(b.rows))));
  }

  for (const id of removes) { const k = existing.find((c) => c.id === id)?.ref_photo; if (k) dropped.add(k); }
  if (stmts.length) await env.DB.batch(stmts);
  await rememberChores(env, named);
  // A dropped reference photo is removed from storage once no chore uses it.
  ctx.waitUntil((async () => {
    for (const k of dropped) {
      const used = await env.DB.prepare("SELECT 1 FROM chores WHERE ref_photo = ? AND active = 1 LIMIT 1").bind(k).first();
      if (!used) await env.PHOTOS.delete(k);
    }
  })());
  ctx.waitUntil(Promise.all([...touched].filter((id) => kidIds.has(id)).map((id) => notifyKid(env, id, "Chores updated", "Your chore chart changed."))));
  return json(await familyView(env));
}

async function makeCode(env: Env, role: Role, name: string, kidId: string | null) {
  const code = pairCode();
  const expiresAt = new Date(Date.now() + PAIR_CODE_MINUTES * 60_000).toISOString();
  await env.DB.prepare("INSERT INTO pair_codes (code_hash, role, name, kid_id, expires_at) VALUES (?, ?, ?, ?, ?)")
    .bind(await sha256Hex(normalizeCode(code)), role, name, kidId, expiresAt).run();
  return { code, expiresAt };
}

/** A kid device's state, plus `pc`: the lock decision worked out for the Windows PC agent. */
async function kidStateOut(env: Env, kidId: string): Promise<Response> {
  const v = await kidView(env, kidId);
  if (!v) return fail(404, "kid not found");
  const k = v.kid;
  const pc = pcView({
    tz: env.TZ,
    kid: { name: k.name, bedtime_start: k.bedtimeStart, bedtime_end: k.bedtimeEnd, weekend_bedtime_start: k.weekendBedtimeStart, weekend_bedtime_end: k.weekendBedtimeEnd },
    approved: v.approved, dayPass: v.dayPass, pause: v.pause, routine: v.routine,
    choresLeft: v.submission?.status === "pending" ? 0 : v.chores.length,
    time: { daily: v.screenTime.screens.dailyMinutes, allowance: v.screenTime.screens.allowance,
            ipadMinutes: v.screenTime.screens.ipadMinutes, pcMinutes: v.screenTime.screens.pcMinutes },
  });
  return json({ ...v, pc, serverTime: nowIso(), settings: await readSettings(env) });
}

async function kidRoutes(req: Request, env: Env, ctx: ExecutionContext, dev: Device, path: string, m: string): Promise<Response> {
  const kidId = dev.kidId!;

  if (path === "/api/kid/state" && m === "GET") {
    return kidStateOut(env, kidId);
  }

  // The kid's device, from its PIN-protected settings: change the lock mode, and report how many
  // apps were picked on the device itself so parents can see them.
  if (path === "/api/kid/apps" && m === "PUT") {
    const b = await body(req);
    if (b.mode !== undefined) {
      if (!LOCK_MODES.includes(b.mode as (typeof LOCK_MODES)[number])) return fail(400, "mode must be blockChosen or allowOnlyChosen");
      await env.DB.prepare("UPDATE kids SET lock_mode = ?, apps_updated_by = ?, apps_updated_at = ? WHERE id = ?")
        .bind(b.mode, dev.name, nowIso(), kidId).run();
    }
    const counts = countsIn(b.counts);
    if (counts) await env.DB.prepare("UPDATE kids SET device_apps = ? WHERE id = ?").bind(JSON.stringify(counts), kidId).run();
    return kidStateOut(env, kidId);
  }

  // A kid device's health report: Screen Time permission, never-lock list, app build (iPhone and
  // iPad), or agent mode and account type (Windows PC). See health.ts.
  if (path === "/api/kid/health" && m === "POST") {
    const r = H.reportIn(await body(req));
    if (!r) return fail(400, "bad health report");
    await env.DB.prepare("UPDATE devices SET platform = ?, report = ?, report_at = ? WHERE token_hash = ?")
      .bind(r.platform, JSON.stringify(r), nowIso(), dev.tokenHash).run();
    return json({ ok: true });
  }

  // How many minutes of standard screen time this device has used today: { date, minutes, device }.
  // device = phone | tablet | pc (older builds send none: the health report's model decides).
  // iPhones and iPads enforce their own count; the PC agent locks on the shared PC and iPad pool,
  // and when a PC report uses up that pool, the kid's iPads hear about it in a push.
  if (path === "/api/kid/usage" && m === "POST") {
    const b = await body(req);
    const date = today(env);
    if (b.date !== date) return json({ ok: true, ignored: true });   // an old day's count
    const minutes = typeof b.minutes === "number" && Number.isFinite(b.minutes) ? Math.max(0, Math.min(1440, Math.round(b.minutes))) : null;
    if (minutes == null) return fail(400, "minutes must be a number");
    const row = await env.DB.prepare("SELECT platform, report FROM devices WHERE token_hash = ?").bind(dev.tokenHash)
      .first<{ platform: string | null; report: string | null }>();
    let model: string | null = null;
    try { model = row?.report ? (JSON.parse(row.report).model ?? null) : null; } catch { /* no model */ }
    const kind: DeviceKind = deviceKindOf(b.device, row?.platform ?? null, model);
    const before = kind === "pc" ? (await kidView(env, kidId))?.screenTime.screens.minutesLeft : undefined;
    await env.DB.prepare(
      "INSERT INTO device_usage (token_hash, kid_id, date, kind, minutes, at) VALUES (?, ?, ?, ?, ?, ?) " +
      "ON CONFLICT(token_hash, date) DO UPDATE SET kind = excluded.kind, minutes = MAX(minutes, excluded.minutes), at = excluded.at",
    ).bind(dev.tokenHash, kidId, date, kind, minutes, nowIso()).run();
    if (kind === "pc" && before != null && before > 0) {
      const v = await kidView(env, kidId);
      if (v && v.screenTime.screens.minutesLeft === 0 && !v.dayPass.active) {
        ctx.waitUntil(notifyKid(env, kidId, "PC and iPad time is up", "That's your PC and iPad time for today. They unlock again tomorrow."));
      }
    }
    return json({ ok: true, pool: poolOf(kind) });
  }

  // An anytime chore done: { choreId }. Never needed to unlock; a parent approves it for its minutes.
  // Once a day per chore, unless a parent sent it back.
  if (path === "/api/kid/anytime" && m === "POST") {
    const b = await body(req);
    const choreId = str(b.choreId, 40);
    const c = await env.DB.prepare("SELECT * FROM anytime_chores WHERE id = ? AND kid_id = ? AND active = 1").bind(choreId, kidId).first<AnytimeRow>();
    if (!c) return fail(404, "That chore isn't on your list anymore.");
    const date = today(env);
    const last = await env.DB.prepare("SELECT status FROM anytime_done WHERE kid_id = ? AND chore_id = ? AND date = ? ORDER BY created_at DESC LIMIT 1")
      .bind(kidId, c.id, date).first<{ status: string }>();
    if (last?.status === "pending") return fail(409, `"${c.title}" is already waiting for a parent.`);
    if (last?.status === "approved") return fail(409, `You already earned time for "${c.title}" today.`);
    const id = randomId();
    await env.DB.prepare("INSERT INTO anytime_done (id, kid_id, chore_id, date, title, minutes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)")
      .bind(id, kidId, c.id, date, c.title, c.minutes, nowIso()).run();
    const kid = await env.DB.prepare("SELECT name FROM kids WHERE id = ?").bind(kidId).first<{ name: string }>();
    ctx.waitUntil(notifyParents(env, `${kid?.name ?? "A kid"} did an extra chore`,
      `${c.title}, for ${c.minutes} minutes of screen time. Tap to approve.`, { anytimeId: id }, "ANYTIME"));
    return kidStateOut(env, kidId);
  }

  if (path === "/api/kid/photo" && m === "POST") {
    const type = req.headers.get("content-type") ?? "";
    if (!type.startsWith("image/jpeg")) return fail(415, "JPEG only");
    const bytes = new Uint8Array(await req.arrayBuffer());
    if (bytes.length < 1000 || bytes.length > PHOTO_MAX_BYTES) return fail(413, "photo too large or empty");
    if (bytes[0] !== 0xff || bytes[1] !== 0xd8) return fail(415, "not a JPEG");
    const key = `${randomId(18)}.jpg`;
    await env.PHOTOS.put(key, bytes, { expirationTtl: PHOTO_KEEP_DAYS * 86_400 });
    await env.DB.prepare("INSERT INTO photos (key, kid_id, sha256, created_at) VALUES (?, ?, ?, ?)")
      .bind(key, kidId, await sha256Hex(bytes), nowIso()).run();
    return json({ key });
  }

  // A routine gate: { slot, items: [{choreId, photoKey?}] }. Self-check and photo chores unlock right
  // away (parents can spot-check and send back later); any parent-approve chore waits for a parent.
  if (path === "/api/kid/submit" && m === "POST" && R.isSlot((await req.clone().json().catch(() => ({})) as Json).slot)) {
    const b = await body(req);
    const slot = b.slot as R.Slot;
    const w = await world(env);
    const need = await R.choresForSubmit(w, kidId, slot);
    if ("error" in need) return fail(409, need.error!);
    const given = new Map<string, string | undefined>();
    for (const it of Array.isArray(b.items) ? b.items : []) {
      if (isObj(it) && typeof it.choreId === "string") given.set(it.choreId, typeof it.photoKey === "string" ? it.photoKey : undefined);
    }
    const items: R.SubmitItem[] = [];
    for (const c of need.chores) {
      if (!given.has(c.key)) return fail(400, `"${c.title}" isn't checked off yet.`);
      const photoKey = given.get(c.key);
      if (c.approval === "photo" && !photoKey) return fail(400, `"${c.title}" needs a photo.`);
      let duplicate = false;
      if (photoKey) {
        const p = await env.DB.prepare("SELECT kid_id, sha256, created_at FROM photos WHERE key = ?").bind(photoKey)
          .first<{ kid_id: string; sha256: string; created_at: string }>();
        if (!p || p.kid_id !== kidId) return fail(400, "Photo not found. Take it again.");
        duplicate = !!(await env.DB.prepare("SELECT 1 FROM photos WHERE kid_id = ? AND sha256 = ? AND key != ? AND created_at < ? LIMIT 1")
          .bind(kidId, p.sha256, photoKey, p.created_at).first());
      }
      items.push({ choreId: c.key, title: c.title, approval: c.approval,
        ...(photoKey ? { photoKey } : {}), ...(duplicate ? { duplicate } : {}), ...(c.late ? { late: true } : {}) });
    }
    const needsParent = items.some((i) => i.approval === "parent");
    const id = randomId();
    await env.DB.batch([
      env.DB.prepare("UPDATE submissions SET status = 'sent_back', note = 'Replaced by a newer request' WHERE kid_id = ? AND date = ? AND slot = ? AND status = 'pending'").bind(kidId, need.date, slot),
      env.DB.prepare("INSERT INTO submissions (id, kid_id, date, items, created_at, slot) VALUES (?, ?, ?, ?, ?, ?)")
        .bind(id, kidId, need.date, JSON.stringify(items), nowIso(), slot),
    ]);
    const sub = (await env.DB.prepare("SELECT * FROM submissions WHERE id = ?").bind(id).first<SubRow>())!;
    if (!needsParent) {
      await decide(env, sub, true, "Auto", null);   // no push to parents: they spot-check in the app
    } else {
      await R.markSubmitted(env, kidId, need.date, slot, true);
      const kid = await env.DB.prepare("SELECT name FROM kids WHERE id = ?").bind(kidId).first<{ name: string }>();
      const toCheck = items.filter((i) => i.approval === "parent").map((i) => i.title).join(", ");
      ctx.waitUntil(notifyParents(env, `${kid?.name ?? "A kid"}: ${R.SLOT_TITLES[slot].toLowerCase()} chores done`,
        `${toCheck} to approve. Tap to review.`, { submissionId: id }, "APPROVAL"));
      if ((await readSettings(env)).aiMode === "always") ctx.waitUntil(aiReview(env, sub));
    }
    return json({ ok: true, submissionId: id, approved: !needsParent });
  }

  if (path === "/api/kid/submit" && m === "POST") {
    const b = await body(req);
    const date = today(env);
    const settings = await readSettings(env);
    const chores = (await env.DB.prepare("SELECT * FROM chores WHERE kid_id = ? AND active = 1 AND slot IS NULL").bind(kidId).all<ChoreRow>()).results
      .filter((c) => R.onWeekday(c.weekdays, date));
    if (!chores.length) return fail(400, "No chores are set up yet.");
    const given = new Map<string, string | undefined>();
    for (const it of Array.isArray(b.items) ? b.items : []) {
      if (isObj(it) && typeof it.choreId === "string") given.set(it.choreId, typeof it.photoKey === "string" ? it.photoKey : undefined);
    }
    const items = [];
    for (const c of chores) {
      if (!given.has(c.id)) return fail(400, `"${c.title}" isn't checked off yet.`);
      const photoKey = given.get(c.id);
      if (settings.photoProof && c.needs_photo && !photoKey) return fail(400, `"${c.title}" needs a photo.`);
      let duplicate = false;
      if (photoKey) {
        const p = await env.DB.prepare("SELECT kid_id, sha256, created_at FROM photos WHERE key = ?").bind(photoKey)
          .first<{ kid_id: string; sha256: string; created_at: string }>();
        if (!p || p.kid_id !== kidId) return fail(400, "Photo not found. Take it again.");
        const earlier = await env.DB.prepare("SELECT 1 FROM photos WHERE kid_id = ? AND sha256 = ? AND key != ? AND created_at < ? LIMIT 1")
          .bind(kidId, p.sha256, photoKey, p.created_at).first();
        duplicate = !!earlier;
      }
      items.push({ choreId: c.id, title: c.title, ...(photoKey ? { photoKey } : {}), ...(duplicate ? { duplicate } : {}) });
    }
    const id = randomId();
    const at = nowIso();
    await env.DB.batch([
      env.DB.prepare("UPDATE submissions SET status = 'sent_back', note = 'Replaced by a newer request' WHERE kid_id = ? AND date = ? AND status = 'pending'").bind(kidId, date),
      env.DB.prepare("INSERT INTO submissions (id, kid_id, date, items, created_at) VALUES (?, ?, ?, ?, ?)")
        .bind(id, kidId, date, JSON.stringify(items), at),
    ]);
    const kid = await env.DB.prepare("SELECT name FROM kids WHERE id = ?").bind(kidId).first<{ name: string }>();
    const photos = items.filter((i) => "photoKey" in i).length;
    ctx.waitUntil(notifyParents(env, `${kid?.name ?? "A kid"} finished chores`,
      photos ? `${photos} photo${photos > 1 ? "s" : ""} to check. Tap to review.` : "Tap to approve or send back.",
      { submissionId: id }, "APPROVAL"));
    if (settings.aiMode === "always") {
      const sub = await env.DB.prepare("SELECT * FROM submissions WHERE id = ?").bind(id).first<SubRow>();
      if (sub) ctx.waitUntil(aiReview(env, sub));
    }
    return json({ ok: true, submissionId: id });
  }

  return fail(404, "not found");
}

async function parentRoutes(req: Request, env: Env, ctx: ExecutionContext, dev: Device, path: string, m: string): Promise<Response> {
  if (path === "/api/family" && m === "GET") return json(await familyView(env));

  if (path === "/api/settings" && m === "PUT") {
    const b = await body(req);
    const stmts = [];
    if (typeof b.photoProof === "boolean") stmts.push(["photoProof", b.photoProof]);
    if (b.aiMode === "off" || b.aiMode === "backup" || b.aiMode === "always") stmts.push(["aiMode", b.aiMode]);
    if (typeof b.aiWaitMinutes === "number" && b.aiWaitMinutes >= 1 && b.aiWaitMinutes <= 240) stmts.push(["aiWaitMinutes", Math.round(b.aiWaitMinutes)]);
    if (Array.isArray(b.standardChores)) stmts.push(["standardChores", choreList(b.standardChores, STANDARD_MAX)]);
    if (Array.isArray(b.hiddenChores)) stmts.push(["hiddenChores", choreList(b.hiddenChores, 100)]);
    if (b.noSchoolIcsUrl === null || b.noSchoolIcsUrl === "") stmts.push(["noSchoolIcsUrl", ""]);
    else if (typeof b.noSchoolIcsUrl === "string") {
      const u = b.noSchoolIcsUrl.trim().replace(/^webcal:/i, "https:");
      if (!/^https:\/\/\S{4,500}$/.test(u)) return fail(400, "The calendar link must start with https:// or webcal://");
      stmts.push(["noSchoolIcsUrl", u]);
    }
    for (const k of ["penaltyLateMinutes", "penaltyMissedMinutes"] as const) {
      if (typeof b[k] === "number" && b[k] >= 0 && b[k] <= 240) stmts.push([k, Math.round(b[k] as number)]);
    }
    if (!stmts.length) return json(await readSettings(env));
    await env.DB.batch(stmts.map(([k, v]) =>
      env.DB.prepare("INSERT INTO settings (k, v) VALUES (?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v").bind(k, JSON.stringify(v))));
    const saved = await readSettings(env);
    if (typeof b.noSchoolIcsUrl === "string" && saved.noSchoolIcsUrl) {
      try { await R.syncNoSchool(env, saved.noSchoolIcsUrl); } catch (e) { return fail(400, `Saved, but the calendar didn't load: ${(e as Error).message}`); }
    }
    return json(saved);
  }

  // Day type for a date (default today): school, weekend, or holiday. null = back to automatic.
  if (path === "/api/day-type" && m === "PUT") {
    const b = await body(req);
    const date = typeof b.date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(b.date) ? b.date : today(env);
    if (b.dayType === null) await env.DB.prepare("DELETE FROM day_overrides WHERE date = ?").bind(date).run();
    else if (R.isDayType(b.dayType)) {
      await env.DB.prepare("INSERT INTO day_overrides (date, day_type) VALUES (?, ?) ON CONFLICT(date) DO UPDATE SET day_type = excluded.day_type").bind(date, b.dayType).run();
    } else return fail(400, "dayType must be school, weekend, holiday, or null");
    await refreshAllKids(env, ctx, "Schedule changed", "Today's routines changed.");
    return json(await familyView(env));
  }

  if (path === "/api/no-school/sync" && m === "POST") {
    const url = (await readSettings(env)).noSchoolIcsUrl;
    if (!url) return fail(400, "Add a no-school calendar link in Settings first.");
    try { return json({ dates: await R.syncNoSchool(env, url) }); } catch (e) { return fail(502, `The calendar didn't load: ${(e as Error).message}`); }
  }

  // Chore chart: many assignment changes saved at once, with one "Chores updated" push per kid touched.
  if (path === "/api/chore-chart" && m === "POST") return choreChart(env, ctx, await body(req));

  // A chore's "done right" photo, from the parent's camera or library. Kept with no expiry; the
  // chart's Save puts the key on the chore. Returns { key }.
  if (path === "/api/reference-photo" && m === "POST") {
    const type = req.headers.get("content-type") ?? "";
    if (!type.startsWith("image/jpeg")) return fail(415, "JPEG only");
    const bytes = new Uint8Array(await req.arrayBuffer());
    if (bytes.length < 1000 || bytes.length > PHOTO_MAX_BYTES) return fail(413, "photo too large or empty");
    if (bytes[0] !== 0xff || bytes[1] !== 0xd8) return fail(415, "not a JPEG");
    const key = `${REF_PREFIX}${randomId(18)}.jpg`;
    await env.PHOTOS.put(key, bytes);
    return json({ key });
  }

  // Shared chores that rotate weekly between kids.
  if (path === "/api/shared-chores" && m === "POST") {
    const b = await body(req);
    const v = await sharedIn(env, b, true);
    if (v instanceof Response) return v;
    const id = randomId(9);
    await env.DB.prepare("INSERT INTO shared_chores (id, title, slot, day_types, approval, carry, kid_ids, sort, created_at, weekdays) " +
      "VALUES (?, ?, ?, ?, ?, ?, ?, (SELECT COALESCE(MAX(sort), 0) + 1 FROM shared_chores), ?, ?)")
      .bind(id, v.title, v.slot, JSON.stringify(v.dayTypes), v.approval, v.carry ? 1 : 0, JSON.stringify(v.kidIds), nowIso(),
        v.weekdays ? JSON.stringify(v.weekdays) : null).run();
    await rememberChores(env, [v.title ?? ""]);
    await refreshAllKids(env, ctx, "Chores updated", "A shared chore changed.");
    return json(await familyView(env));
  }

  if (path === "/api/kids" && m === "POST") {
    const b = await body(req);
    const name = str(b.name, 40);
    if (!name) return fail(400, "name required");
    const id = randomId(9);
    await env.DB.prepare("INSERT INTO kids (id, name, created_at) VALUES (?, ?, ?)").bind(id, name, nowIso()).run();
    return json(await kidView(env, id));
  }

  if (path === "/api/pair-codes" && m === "POST") {
    const b = await body(req);
    if (b.role === "parent") return json(await makeCode(env, "parent", str(b.name, 40) || "Parent", null));
    const kidId = str(b.kidId, 40);
    const kid = await env.DB.prepare("SELECT name FROM kids WHERE id = ?").bind(kidId).first<{ name: string }>();
    if (!kid) return fail(404, "kid not found");
    return json(await makeCode(env, "kid", `${kid.name}'s device`, kidId));
  }

  // Pause ("Lock Now" / "Lock In") all kids, or one kid.
  //   minutes:   how long the pause lasts (omit = until resumed). At least 15 (Apple's shortest schedule).
  //   inMinutes: lock after a countdown (omit = lock now). Up to MAX_LOCK_IN_MINUTES.
  if ((path === "/api/pause" || path === "/api/resume") && m === "POST") {
    const b = await body(req);
    const kidId = str(b.kidId, 40) || null;
    const where = kidId ? "WHERE id = ?" : "";
    const binds = kidId ? [kidId] : [];
    let msg: [string, string];
    if (path === "/api/resume") {
      await env.DB.prepare(`UPDATE kids SET pause_from = NULL, pause_until = NULL, pause_indefinite = 0 ${where}`).bind(...binds).run();
      msg = ["Screens are back", "Pause is over."];
    } else {
      const delay = typeof b.inMinutes === "number" && b.inMinutes > 0 ? Math.min(Math.round(b.inMinutes), MAX_LOCK_IN_MINUTES) : 0;
      const start = new Date(Date.now() + delay * 60_000);
      const from = delay ? start.toISOString() : null;
      const timed = typeof b.minutes === "number" && b.minutes > 0;
      const until = timed ? new Date(start.getTime() + Math.max(15, Math.min(b.minutes as number, 720)) * 60_000).toISOString() : null;
      await env.DB.prepare(`UPDATE kids SET pause_from = ?, pause_until = ?, pause_indefinite = ? ${where}`)
        .bind(from, until, timed ? 0 : 1, ...binds).run();
      msg = delay
        ? [`Screens lock in ${delay} minutes`, `${dev.name} set a countdown. Save your game and start wrapping up.`]
        : ["Screens paused", `${dev.name} paused screens for family time.`];
    }
    const kids = (await env.DB.prepare(`SELECT id FROM kids ${where}`).bind(...binds).all<{ id: string }>()).results;
    ctx.waitUntil(Promise.all(kids.map((k) => notifyKid(env, k.id, msg[0], msg[1]))));
    return json(await familyView(env));
  }

  // Add time to a Lock In countdown that hasn't run out yet (the "+5m" button).
  if (path === "/api/pause/extend" && m === "POST") {
    const b = await body(req);
    const kidId = str(b.kidId, 40) || null;
    const add = (typeof b.minutes === "number" && b.minutes > 0 ? Math.min(Math.round(b.minutes), 60) : 5) * 60_000;
    const rows = (await env.DB.prepare(`SELECT * FROM kids ${kidId ? "WHERE id = ?" : ""}`).bind(...(kidId ? [kidId] : [])).all<KidRow>()).results;
    const changed: string[] = [];
    for (const k of rows) {
      const p = pauseOut(k);
      if (!p.from) continue;
      const from = new Date(new Date(p.from).getTime() + add);
      if (from.getTime() - Date.now() > MAX_LOCK_IN_MINUTES * 60_000) continue;
      const until = p.until ? new Date(new Date(p.until).getTime() + add).toISOString() : null;
      await env.DB.prepare("UPDATE kids SET pause_from = ?, pause_until = ? WHERE id = ?").bind(from.toISOString(), until, k.id).run();
      changed.push(k.id);
    }
    if (!changed.length) return fail(409, "There's no countdown running.");
    ctx.waitUntil(Promise.all(changed.map((id) => notifyKid(env, id, `${add / 60_000} more minutes`, `${dev.name} added time before screens lock.`))));
    return json(await familyView(env));
  }

  // Day Pass: no chores needed today, for one kid or everyone. skipBedtime also skips tonight's bedtime.
  if (path === "/api/day-pass" && m === "POST") {
    const b = await body(req);
    const kidId = str(b.kidId, 40) || null;
    const where = kidId ? "WHERE id = ?" : "";
    const binds = kidId ? [kidId] : [];
    const cancel = b.cancel === true;
    await env.DB.prepare(`UPDATE kids SET day_pass_date = ?, day_pass_skip_bedtime = ? ${where}`)
      .bind(cancel ? null : today(env), !cancel && b.skipBedtime === true ? 1 : 0, ...binds).run();
    const kids = (await env.DB.prepare(`SELECT id FROM kids ${where}`).bind(...binds).all<{ id: string }>()).results;
    const msg = cancel
      ? ["Day Pass ended", "Chores are back on for today."]
      : ["Day Pass!", b.skipBedtime === true ? "No chores today, and no bedtime lock tonight." : "No chores needed today."];
    ctx.waitUntil(Promise.all(kids.map((k) => notifyKid(env, k.id, msg[0], msg[1]))));
    return json(await familyView(env));
  }

  let mm = path.match(/^\/api\/shared-chores\/([A-Za-z0-9_-]+)$/);
  if (mm && (m === "PATCH" || m === "DELETE")) {
    const row = await env.DB.prepare("SELECT * FROM shared_chores WHERE id = ? AND active = 1").bind(mm[1]).first<R.SharedRow>();
    if (!row) return fail(404, "chore not found");
    if (m === "DELETE") {
      await env.DB.prepare("UPDATE shared_chores SET active = 0 WHERE id = ?").bind(mm[1]).run();
    } else {
      const v = await sharedIn(env, await body(req), false);
      if (v instanceof Response) return v;
      await env.DB.prepare("UPDATE shared_chores SET title = ?, slot = ?, day_types = ?, approval = ?, carry = ?, kid_ids = ?, weekdays = ? WHERE id = ?").bind(
        v.title ?? row.title, v.slot ?? row.slot, v.dayTypes ? JSON.stringify(v.dayTypes) : row.day_types, v.approval ?? row.approval,
        v.carry === undefined ? row.carry : v.carry ? 1 : 0, v.kidIds ? JSON.stringify(v.kidIds) : row.kid_ids,
        v.weekdays === undefined ? row.weekdays : v.weekdays ? JSON.stringify(v.weekdays) : null, mm[1]).run();
      if (v.title && v.title !== row.title) await rememberChores(env, [v.title]);
    }
    await refreshAllKids(env, ctx, "Chores updated", "A shared chore changed.");
    return json(await familyView(env));
  }

  // Swap who has a shared chore today (or on `date`). kidId null = back to the rotation.
  mm = path.match(/^\/api\/shared-chores\/([A-Za-z0-9_-]+)\/swap$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const date = typeof b.date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(b.date) ? b.date : today(env);
    if (b.kidId === null) {
      await env.DB.prepare("DELETE FROM shared_swaps WHERE date = ? AND shared_id = ?").bind(date, mm[1]).run();
    } else {
      const kid = await env.DB.prepare("SELECT id FROM kids WHERE id = ?").bind(str(b.kidId, 40)).first();
      if (!kid) return fail(404, "kid not found");
      await env.DB.prepare("INSERT INTO shared_swaps (date, shared_id, kid_id) VALUES (?, ?, ?) ON CONFLICT(date, shared_id) DO UPDATE SET kid_id = excluded.kid_id")
        .bind(date, mm[1], str(b.kidId, 40)).run();
    }
    await refreshAllKids(env, ctx, "Chores swapped", "Who has a shared chore changed today.");
    return json(await familyView(env));
  }

  // A kid's routines: the full list of {slot, dayType, start | beforeBedtime, deadline, enabled}. Replaces all.
  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/routines$/);
  if (mm && m === "PUT") {
    const b = await body(req);
    const kid = await env.DB.prepare("SELECT id FROM kids WHERE id = ?").bind(mm[1]).first();
    if (!kid) return fail(404, "kid not found");
    if (!Array.isArray(b.routines)) return fail(400, "routines must be a list");
    const stmts = [env.DB.prepare("DELETE FROM routines WHERE kid_id = ?").bind(mm[1])];
    const seen = new Set<string>();
    for (const r of b.routines) {
      if (!isObj(r) || !R.isSlot(r.slot) || !R.isDayType(r.dayType)) return fail(400, "each routine needs a slot and a dayType");
      const k = `${r.slot}|${r.dayType}`;
      if (seen.has(k)) continue;
      seen.add(k);
      const start = typeof r.start === "string" && HHMM.test(r.start) ? r.start : null;
      const before = typeof r.beforeBedtime === "number" && r.beforeBedtime >= 15 && r.beforeBedtime <= 720 ? Math.round(r.beforeBedtime) : null;
      const deadline = typeof r.deadline === "string" && HHMM.test(r.deadline) ? r.deadline : null;
      if (!start && before == null) return fail(400, `${R.SLOT_TITLES[r.slot]} needs a start time.`);
      stmts.push(env.DB.prepare("INSERT INTO routines (kid_id, slot, day_type, start, before_bedtime, deadline, enabled) VALUES (?, ?, ?, ?, ?, ?, ?)")
        .bind(mm[1], r.slot, r.dayType, start, start ? null : before, deadline, r.enabled === false ? 0 : 1));
    }
    await env.DB.batch(stmts);
    ctx.waitUntil(notifyKid(env, mm[1], "Routines updated", "Your chore schedule changed."));
    return json(await kidView(env, mm[1]));
  }

  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)$/);
  if (mm && m === "PATCH") {
    const b = await body(req);
    const kid = await env.DB.prepare("SELECT id FROM kids WHERE id = ?").bind(mm[1]).first();
    if (!kid) return fail(404, "kid not found");
    if (typeof b.name === "string" && str(b.name, 40)) await env.DB.prepare("UPDATE kids SET name = ? WHERE id = ?").bind(str(b.name, 40), mm[1]).run();
    if (typeof b.bedtimeStart === "string" && HHMM.test(b.bedtimeStart)) await env.DB.prepare("UPDATE kids SET bedtime_start = ? WHERE id = ?").bind(b.bedtimeStart, mm[1]).run();
    if (typeof b.bedtimeEnd === "string" && HHMM.test(b.bedtimeEnd)) await env.DB.prepare("UPDATE kids SET bedtime_end = ? WHERE id = ?").bind(b.bedtimeEnd, mm[1]).run();
    // Weekend (Friday and Saturday nights). null = same as school nights.
    for (const [field, col] of [["weekendBedtimeStart", "weekend_bedtime_start"], ["weekendBedtimeEnd", "weekend_bedtime_end"]] as const) {
      const v = b[field];
      if (v === null || (typeof v === "string" && HHMM.test(v))) {
        await env.DB.prepare(`UPDATE kids SET ${col} = ? WHERE id = ?`).bind(v, mm[1]).run();
      }
    }
    // Penalty minutes for this kid. null = the family setting.
    for (const [field, col] of [["penaltyLate", "penalty_late"], ["penaltyMissed", "penalty_missed"]] as const) {
      const v = b[field];
      if (v === null || (typeof v === "number" && v >= 0 && v <= 240)) {
        await env.DB.prepare(`UPDATE kids SET ${col} = ? WHERE id = ?`).bind(v === null ? null : Math.round(v as number), mm[1]).run();
      }
    }
    if (Array.isArray(b.reminders)) {
      const list = b.reminders.map((r) => str(r, 80)).filter(Boolean).slice(0, 12);
      await env.DB.prepare("UPDATE kids SET reminders = ? WHERE id = ?").bind(JSON.stringify(list), mm[1]).run();
    }
    // Standard screen time a day, once chores are done: dailyMinutes = the phone, screensMinutes =
    // the iPad and PC together. 0 = no daily limit.
    if (typeof b.dailyMinutes === "number" && b.dailyMinutes >= 0 && b.dailyMinutes <= MAX_DAILY_MINUTES) {
      await env.DB.prepare("UPDATE kids SET daily_minutes = ? WHERE id = ?").bind(Math.round(b.dailyMinutes), mm[1]).run();
    }
    if (typeof b.screensMinutes === "number" && b.screensMinutes >= 0 && b.screensMinutes <= MAX_DAILY_MINUTES) {
      await env.DB.prepare("UPDATE kids SET screens_minutes = ? WHERE id = ?").bind(Math.round(b.screensMinutes), mm[1]).run();
    }
    // Health check: warn when this kid's iPhone or iPad has nothing on its never-lock list.
    if (typeof b.neverLockCheck === "boolean") {
      await env.DB.prepare("UPDATE kids SET never_lock_check = ? WHERE id = ?").bind(b.neverLockCheck ? 1 : 0, mm[1]).run();
    }
    // Only the health warning changed: nothing on the kid's devices changes, so no push to them.
    if (Object.keys(b).some((k) => k !== "neverLockCheck")) {
      const only = (k: string) => Object.keys(b).every((x) => x === k || x === "neverLockCheck");
      const mins = (x: unknown, what: string) => typeof x === "number" && x > 0
        ? `You get ${Math.round(x)} ${what} minutes a day once your chores are done.` : `No daily ${what} time limit now.`;
      ctx.waitUntil(only("dailyMinutes") ? notifyKid(env, mm[1], "Screen time updated", mins(b.dailyMinutes, "phone"))
        : only("screensMinutes") ? notifyKid(env, mm[1], "Screen time updated", mins(b.screensMinutes, "PC and iPad"))
        : Object.keys(b).every((x) => ["dailyMinutes", "screensMinutes", "neverLockCheck"].includes(x))
          ? notifyKid(env, mm[1], "Screen time updated", "Your daily screen time changed.")
          : notifyKid(env, mm[1], "Schedule updated", "Your bedtime settings changed."));
    }
    return json(await kidView(env, mm[1]));
  }

  // Which apps lock on this kid's devices: the mode, and the lists picked on a parent phone.
  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/apps$/);
  if (mm && m === "PUT") {
    const b = await body(req);
    const kid = await env.DB.prepare("SELECT id FROM kids WHERE id = ?").bind(mm[1]).first();
    if (!kid) return fail(404, "kid not found");
    const block = selectionIn(b.block), allow = selectionIn(b.allow);
    if (block instanceof Error || allow instanceof Error) return fail(400, "bad app list");
    if (b.mode !== undefined && !LOCK_MODES.includes(b.mode as (typeof LOCK_MODES)[number])) {
      return fail(400, "mode must be blockChosen or allowOnlyChosen");
    }
    const sets: string[] = [], binds: unknown[] = [];
    if (b.mode !== undefined) { sets.push("lock_mode = ?"); binds.push(b.mode); }
    if (block !== undefined) { sets.push("apps_block = ?"); binds.push(block); }
    if (allow !== undefined) { sets.push("apps_allow = ?"); binds.push(allow); }
    if (b.clearDevice === true) sets.push("device_clear_seq = device_clear_seq + 1, device_apps = NULL");
    if (!sets.length) return fail(400, "nothing to change");
    sets.push("apps_updated_by = ?", "apps_updated_at = ?");
    binds.push(dev.name, nowIso(), mm[1]);
    await env.DB.prepare(`UPDATE kids SET ${sets.join(", ")} WHERE id = ?`).bind(...binds).run();
    ctx.waitUntil(notifyKid(env, mm[1], "Apps updated", `${dev.name} changed which apps lock.`));
    return json(await kidView(env, mm[1]));
  }

  // Add minutes to a kid's screen time today: { minutes, pool } (1 to 120). pool = phone | screens,
  // or both when left out (older apps). Ends with the day.
  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/time$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const kid = await env.DB.prepare("SELECT id FROM kids WHERE id = ?").bind(mm[1]).first();
    if (!kid) return fail(404, "kid not found");
    const minutes = typeof b.minutes === "number" ? Math.round(b.minutes) : 0;
    if (minutes < 1 || minutes > 120) return fail(400, "minutes must be 1 to 120");
    if (b.pool !== undefined && b.pool !== "phone" && b.pool !== "screens") return fail(400, "pool must be phone or screens");
    const col = b.pool === "phone" ? "phone_extra" : b.pool === "screens" ? "screens_extra" : "bonus_minutes";
    await env.DB.prepare(
      `INSERT INTO days (kid_id, date, approved, ${col}) VALUES (?, ?, 0, ?) ` +
      `ON CONFLICT(kid_id, date) DO UPDATE SET ${col} = ${col} + excluded.${col}`,
    ).bind(mm[1], today(env), minutes).run();
    const where = b.pool === "phone" ? " of phone time" : b.pool === "screens" ? " of PC and iPad time" : "";
    ctx.waitUntil(notifyKid(env, mm[1], "More screen time", `${dev.name} added ${minutes} minutes${where} for today.`));
    return json(await kidView(env, mm[1]));
  }

  // Approve or re-lock a kid without a request (e.g. "you can have your iPad now").
  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/(unlock|lock)$/);
  if (mm && m === "POST") {
    const date = today(env);
    const approve = mm[2] === "unlock";
    await env.DB.prepare(
      "INSERT INTO days (kid_id, date, approved, decided_by, decided_at) VALUES (?, ?, ?, ?, ?) " +
      "ON CONFLICT(kid_id, date) DO UPDATE SET approved = excluded.approved, decided_by = excluded.decided_by, decided_at = excluded.decided_at",
    ).bind(mm[1], date, approve ? 1 : 0, dev.name, nowIso()).run();
    if (approve) await R.clearCurrentGate(await world(env), mm[1], dev.name);
    ctx.waitUntil(notifyKid(env, mm[1], approve ? "Unlocked" : "Locked", approve ? `${dev.name} unlocked your apps.` : `${dev.name} locked your apps.`));
    return json(await kidView(env, mm[1]));
  }

  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/chores$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const title = str(b.title, 80);
    if (!title) return fail(400, "title required");
    const id = randomId(9);
    // Routine chores: slot, dayTypes, approval (self | photo | parent), carry. Without a slot: the daily list.
    const slot = R.isSlot(b.slot) ? b.slot : null;
    const approval = R.isApproval(b.approval) ? b.approval : b.needsPhoto === true ? "photo" : "parent";
    const dayTypes = R.dayTypesIn(b.dayTypes) ?? [...R.DAY_TYPES];
    await env.DB.prepare("INSERT INTO chores (id, kid_id, title, needs_photo, sort, created_at, slot, day_types, approval, carry) " +
      "VALUES (?, ?, ?, ?, (SELECT COALESCE(MAX(sort), 0) + 1 FROM chores WHERE kid_id = ?), ?, ?, ?, ?, ?)")
      .bind(id, mm[1], title, b.needsPhoto === true || approval === "photo" ? 1 : 0, mm[1], nowIso(), slot, JSON.stringify(dayTypes), approval, b.carry === false ? 0 : 1).run();
    await rememberChores(env, [title]);
    if (slot) ctx.waitUntil(notifyKid(env, mm[1], "Chores updated", "Your routine changed."));
    return json(await kidView(env, mm[1]));
  }

  mm = path.match(/^\/api\/chores\/([A-Za-z0-9_-]+)$/);
  if (mm && (m === "PATCH" || m === "DELETE")) {
    const c = await env.DB.prepare("SELECT kid_id FROM chores WHERE id = ?").bind(mm[1]).first<{ kid_id: string }>();
    if (!c) return fail(404, "chore not found");
    if (m === "DELETE") {
      await env.DB.prepare("UPDATE chores SET active = 0 WHERE id = ?").bind(mm[1]).run();
    } else {
      const b = await body(req);
      if (typeof b.title === "string" && str(b.title, 80)) {
        await env.DB.prepare("UPDATE chores SET title = ? WHERE id = ?").bind(str(b.title, 80), mm[1]).run();
        await rememberChores(env, [str(b.title, 80)]);
      }
      if (typeof b.needsPhoto === "boolean") await env.DB.prepare("UPDATE chores SET needs_photo = ? WHERE id = ?").bind(b.needsPhoto ? 1 : 0, mm[1]).run();
      if (b.slot === null || R.isSlot(b.slot)) await env.DB.prepare("UPDATE chores SET slot = ? WHERE id = ?").bind(b.slot, mm[1]).run();
      const dts = R.dayTypesIn(b.dayTypes);
      if (dts) await env.DB.prepare("UPDATE chores SET day_types = ? WHERE id = ?").bind(JSON.stringify(dts), mm[1]).run();
      if (R.isApproval(b.approval)) {
        await env.DB.prepare("UPDATE chores SET approval = ?, needs_photo = ? WHERE id = ?").bind(b.approval, b.approval === "photo" ? 1 : 0, mm[1]).run();
      }
      if (typeof b.carry === "boolean") await env.DB.prepare("UPDATE chores SET carry = ? WHERE id = ?").bind(b.carry ? 1 : 0, mm[1]).run();
    }
    return json(await kidView(env, c.kid_id));
  }

  // Anytime chores (optional, each earns its own minutes): add one for a kid: { title, minutes }.
  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/anytime$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const kid = await env.DB.prepare("SELECT id FROM kids WHERE id = ?").bind(mm[1]).first();
    if (!kid) return fail(404, "kid not found");
    const title = str(b.title, 80);
    if (!title) return fail(400, "title required");
    const minutes = b.minutes === undefined ? 15 : anytimeMinutesIn(b.minutes);
    if (minutes === undefined) return fail(400, `minutes must be 1 to ${ANYTIME_MAX_MINUTES}`);
    const have = (await env.DB.prepare("SELECT title FROM anytime_chores WHERE kid_id = ? AND active = 1").bind(mm[1]).all<{ title: string }>()).results;
    if (have.some((c) => c.title.toLowerCase() === title.toLowerCase())) return fail(409, `${title} is already an anytime chore.`);
    if (have.length >= ANYTIME_MAX_CHORES) return fail(400, `Up to ${ANYTIME_MAX_CHORES} anytime chores per kid.`);
    await env.DB.prepare("INSERT INTO anytime_chores (id, kid_id, title, minutes, sort, created_at) " +
      "VALUES (?, ?, ?, ?, (SELECT COALESCE(MAX(sort), 0) + 1 FROM anytime_chores WHERE kid_id = ?), ?)")
      .bind(randomId(9), mm[1], title, minutes, mm[1], nowIso()).run();
    await rememberChores(env, [title]);
    ctx.waitUntil(notifyKid(env, mm[1], "New anytime chore", `${title}: do it any time for ${minutes} extra minutes.`));
    return json(await kidView(env, mm[1]));
  }

  // Change an anytime chore ({ title?, minutes? }) or take it off the list. A request already made
  // keeps the minutes it was asked for.
  mm = path.match(/^\/api\/anytime\/([A-Za-z0-9_-]+)$/);
  if (mm && (m === "PATCH" || m === "DELETE")) {
    const c = await env.DB.prepare("SELECT * FROM anytime_chores WHERE id = ? AND active = 1").bind(mm[1]).first<AnytimeRow>();
    if (!c) return fail(404, "chore not found");
    if (m === "DELETE") {
      await env.DB.prepare("UPDATE anytime_chores SET active = 0 WHERE id = ?").bind(mm[1]).run();
    } else {
      const b = await body(req);
      const title = str(b.title, 80);
      if (title && title !== c.title) {
        const clash = await env.DB.prepare("SELECT 1 FROM anytime_chores WHERE kid_id = ? AND active = 1 AND id != ? AND lower(title) = lower(?)")
          .bind(c.kid_id, c.id, title).first();
        if (clash) return fail(409, `${title} is already an anytime chore.`);
        await env.DB.prepare("UPDATE anytime_chores SET title = ? WHERE id = ?").bind(title, c.id).run();
        await rememberChores(env, [title]);
      }
      if (b.minutes !== undefined) {
        const minutes = anytimeMinutesIn(b.minutes);
        if (minutes === undefined) return fail(400, `minutes must be 1 to ${ANYTIME_MAX_MINUTES}`);
        await env.DB.prepare("UPDATE anytime_chores SET minutes = ? WHERE id = ?").bind(minutes, c.id).run();
      }
    }
    ctx.waitUntil(notifyKid(env, c.kid_id, "Anytime chores updated", "Your extra chores changed."));
    return json(await kidView(env, c.kid_id));
  }

  // Approve or send back an anytime chore: { decision: approve | send_back, note? }.
  mm = path.match(/^\/api\/anytime-done\/([A-Za-z0-9_-]+)\/decide$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const d = await env.DB.prepare("SELECT * FROM anytime_done WHERE id = ?").bind(mm[1]).first<AnytimeDoneRow>();
    if (!d) return fail(404, "request not found");
    if (d.status !== "pending") return fail(409, `Already ${d.status === "approved" ? "approved" : "sent back"} by ${d.decided_by}.`);
    const approve = b.decision === "approve";
    if (!approve && b.decision !== "send_back") return fail(400, "decision must be approve or send_back");
    await decideAnytime(env, d, approve, dev.name, str(b.note, 300) || null);
    return json(await kidView(env, d.kid_id));
  }

  mm = path.match(/^\/api\/submissions\/([A-Za-z0-9_-]+)\/decide$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const sub = await env.DB.prepare("SELECT * FROM submissions WHERE id = ?").bind(mm[1]).first<SubRow>();
    if (!sub) return fail(404, "request not found");
    if (sub.status !== "pending") return fail(409, `Already ${sub.status === "approved" ? "approved" : "sent back"} by ${sub.decided_by}.`);
    const approve = b.decision === "approve";
    if (!approve && b.decision !== "send_back") return fail(400, "decision must be approve or send_back");
    const bonus = approve && typeof b.bonusMinutes === "number" && b.bonusMinutes > 0 ? Math.min(Math.round(b.bonusMinutes), 60) : 0;
    await decide(env, sub, approve, dev.name, str(b.note, 300) || null, bonus);
    return json(await kidView(env, sub.kid_id));
  }

  // A parent can overrule the AI (or each other) after the fact.
  mm = path.match(/^\/api\/submissions\/([A-Za-z0-9_-]+)\/overrule$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const sub = await env.DB.prepare("SELECT * FROM submissions WHERE id = ?").bind(mm[1]).first<SubRow>();
    if (!sub) return fail(404, "request not found");
    const approve = b.decision === "approve";
    await decide(env, { ...sub, status: "pending" }, approve, dev.name, str(b.note, 300) || null, 0, sub.status === "approved");
    if (!approve && !sub.slot) {
      await env.DB.prepare("UPDATE days SET approved = 0, decided_by = ?, decided_at = ? WHERE kid_id = ? AND date = ?")
        .bind(dev.name, nowIso(), sub.kid_id, sub.date).run();
    }
    return json(await kidView(env, sub.kid_id));
  }

  return fail(404, "not found");
}

/* ---------- scheduled: AI backup review and photo cleanup ---------- */

async function scheduled(env: Env) {
  const settings = await readSettings(env);
  if (settings.aiMode === "backup" && aiKey(env)) {
    const cutoff = new Date(Date.now() - settings.aiWaitMinutes * 60_000).toISOString();
    const due = await env.DB.prepare(
      "SELECT * FROM submissions WHERE status = 'pending' AND ai_checked = 0 AND created_at <= ? ORDER BY created_at LIMIT 5",
    ).bind(cutoff).all<SubRow>();
    for (const s of due.results) await aiReview(env, s);
  }

  // Routines: close gates whose window ended (carry or miss their chores), and announce new ones.
  try {
    const w = await world(env, settings);
    await R.closeDueGates(w, deps(env));
    await R.announceOpeningGates(w, deps(env));
  } catch (e) { console.error("routine tick failed", e); }

  // Every 15 minutes: the health check. Silent unless something new is red; then one push to the parents.
  if (new Date().getUTCMinutes() % 15 === 3) {
    try {
      await H.healthTick(env, settings.aiMode, settings.aiWaitMinutes,
        (title, text) => notifyParents(env, title, text, { health: true }));
    } catch (e) { console.error("health tick failed", e); }
  }

  // Once an hour (minute 17): refresh the no-school calendar.
  if (new Date().getUTCMinutes() === 17 && settings.noSchoolIcsUrl) {
    try { await R.syncNoSchool(env, settings.noSchoolIcsUrl); } catch (e) { console.error("no-school calendar failed", e); }
  }

  // Once an hour (minute 7): forget photos older than a week (KV already expired them), and expired pairing codes.
  if (new Date().getUTCMinutes() === 7) {
    const cutoff = new Date(Date.now() - PHOTO_KEEP_DAYS * 86_400_000).toISOString();
    await env.DB.prepare("DELETE FROM photos WHERE created_at < ?").bind(cutoff).run();
    await env.DB.prepare("DELETE FROM pair_codes WHERE expires_at < ?").bind(nowIso()).run();
  }
}

export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    try {
      return await handle(req, env, ctx);
    } catch (e) {
      console.error("request failed", e);
      return fail(500, "Something went wrong on the server.");
    }
  },
  async scheduled(_c: ScheduledController, env: Env, ctx: ExecutionContext) {
    ctx.waitUntil(scheduled(env));
  },
} satisfies ExportedHandler<Env>;
