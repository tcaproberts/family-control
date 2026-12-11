/**
 * Health check: silent unless something is red. Every 15 minutes the server looks at what each
 * device last reported and what it saw itself (check-ins, push answers from Apple, AI grader
 * results). A red item that is new gets one push to the parents' phones; the laptop's morning brief
 * reads the same list from GET /api/health/status.
 *
 * `evaluate` is pure (no database), so the rules are easy to read and test.
 */
import type { Env } from "./index";

/* ---------- what devices report (POST /api/kid/health) ---------- */

export interface IosReport {
  platform: "ios";
  model: string;                 // iPhone | iPad
  appVersion: string;
  build: string;
  buildDate: string | null;      // when CI built it (Info.plist FCBuildDate); null on local builds
  testFlight: boolean;
  screenTime: "approved" | "denied" | "notDetermined" | "unknown";
  always: { apps: number; categories: number; sites: number };
  /** Where the last lock push got to on the phone (ios/Shared/LockSync.swift, PushTrace). null = none seen yet. */
  lastPush: { source: string; step: string; at: string } | null;
}
export interface WindowsReport {
  platform: "windows";
  agentVersion: string;
  mode: "watch" | "enforce" | "unknown";
  admin: boolean;                // the kid's Windows account is an administrator
  accountFound: boolean;
  helperRunning: boolean;
  online: boolean;
}
export type DeviceReport = IosReport | WindowsReport;

const isObj = (x: unknown): x is Record<string, unknown> => !!x && typeof x === "object" && !Array.isArray(x);
const s = (x: unknown, max = 40) => (typeof x === "string" ? x.trim().slice(0, max) : "");
const n = (x: unknown) => (typeof x === "number" && Number.isFinite(x) ? Math.max(0, Math.min(10_000, Math.floor(x))) : 0);
const b = (x: unknown, d = false) => (typeof x === "boolean" ? x : d);

function pushIn(x: unknown): IosReport["lastPush"] {
  if (!isObj(x)) return null;
  const at = s(x.at, 40);
  if (!at || Number.isNaN(Date.parse(at))) return null;
  return { source: s(x.source, 10), step: s(x.step, 20), at: new Date(at).toISOString() };
}

/** A report from a device, cleaned up. null = not a report we understand. */
export function reportIn(x: unknown): DeviceReport | null {
  if (!isObj(x)) return null;
  if (x.platform === "ios") {
    const st = x.screenTime;
    const always = isObj(x.always) ? x.always : {};
    const date = s(x.buildDate, 40);
    return {
      platform: "ios",
      model: s(x.model, 20) || "iPhone",
      appVersion: s(x.appVersion, 20), build: s(x.build, 20),
      buildDate: date && !Number.isNaN(Date.parse(date)) ? new Date(date).toISOString() : null,
      testFlight: b(x.testFlight),
      screenTime: st === "approved" || st === "denied" || st === "notDetermined" ? st : "unknown",
      always: { apps: n(always.apps), categories: n(always.categories), sites: n(always.sites) },
      lastPush: pushIn(x.lastPush),
    };
  }
  if (x.platform === "windows") {
    return {
      platform: "windows",
      agentVersion: s(x.agentVersion, 20),
      mode: x.mode === "watch" || x.mode === "enforce" ? x.mode : "unknown",
      admin: b(x.admin), accountFound: b(x.accountFound, true), helperRunning: b(x.helperRunning, true), online: b(x.online, true),
    };
  }
  return null;
}

/* ---------- the rules ---------- */

export const HOURS = 3_600_000;
export const DAYS = 24 * HOURS;
/** A phone or iPad that hasn't talked to the server for this long. Gate pushes wake it several times a day. */
export const PHONE_STALE_MS = 48 * HOURS;
/** A PC agent asks every 15 seconds while the PC is on; a PC can sit switched off over a weekend. */
export const PC_STALE_MS = 72 * HOURS;
/** The first PC agent that counts the PC's minutes for the shared PC and iPad time (windows/agent.ps1). */
export const PC_TIME_AGENT = "2026.12.11";
/** TestFlight builds stop opening 90 days after upload. Warn two weeks ahead. */
export const TESTFLIGHT_DAYS = 90;
export const BUILD_WARN_MS = 14 * DAYS;
/** A device paired this recently may not have its push token yet. */
const NEW_DEVICE_MS = 1 * HOURS;

export interface HealthDevice {
  id: string;                     // short, stable, not secret (from the token hash)
  role: "parent" | "kid";
  name: string;
  kidId: string | null;
  createdAt: string;
  lastSeen: string | null;
  hasPushToken: boolean;
  platform: string | null;
  report: DeviceReport | null;
  reportAt: string | null;
  pushOkAt: string | null;
  pushError: string | null;
  pushErrorAt: string | null;
}
export interface HealthKid { id: string; name: string; neverLockCheck: boolean }
export interface AiState { lastOkAt?: string; lastErrorAt?: string; lastError?: string }
export interface HealthInput {
  now: Date;
  tz: string;
  pushConfigured: boolean;        // APNs secrets set on the server
  kids: HealthKid[];
  devices: HealthDevice[];
  aiMode: "off" | "backup" | "always";
  aiKey: boolean;
  ai: AiState;
  aiStuck: number;                // requests waiting on the AI far longer than they should
}
export interface RedItem {
  key: string;                    // stable while the same problem lasts
  title: string;                  // one line, for a push title and the brief
  detail: string;                 // what it means and what fixes it
  kid?: string;
  device?: string;
  safety?: boolean;               // could lock a medical app: pushes even in quiet hours
}

const ms = (iso: string | null | undefined) => (iso ? Date.parse(iso) : NaN);
const after = (a: string | null | undefined, b: string | null | undefined) => !Number.isNaN(ms(a)) && (Number.isNaN(ms(b)) || ms(a) > ms(b));

function dayText(at: number, tz: string): string {
  return new Intl.DateTimeFormat("en-US", { timeZone: tz, weekday: "short", month: "short", day: "numeric" }).format(new Date(at));
}
function timeText(at: number, tz: string): string {
  return new Intl.DateTimeFormat("en-US", { timeZone: tz, weekday: "short", hour: "numeric", minute: "2-digit" }).format(new Date(at));
}

/** A device that looks like a Windows PC before its agent sends a report (the installer names it "NAME (PC)"). */
export const isPc = (d: Pick<HealthDevice, "platform" | "name">) => d.platform === "windows" || (!d.platform && /\(PC\)$/.test(d.name));

/** Apple's answers that mean this device's push token is dead until the app registers again. */
const DEAD_TOKEN = /^(400 BadDeviceToken|400 DeviceTokenNotForTopic|410)/;

export function evaluate(h: HealthInput): RedItem[] {
  const red: RedItem[] = [];
  const now = h.now.getTime();
  const kidName = (id: string | null) => h.kids.find((k) => k.id === id)?.name;

  // Pushes from the server at all.
  if (!h.pushConfigured) {
    red.push({ key: "server:push", title: "Pushes are off on the server",
      detail: "The Apple push key isn't set on the server, so phones change only when the app is opened. This warning can't reach your phones either." });
  }
  // Apple refusing the server's key shows up as 403 on every device.
  const keyRefused = h.devices.find((d) => d.pushError?.startsWith("403") && after(d.pushErrorAt, d.pushOkAt));
  if (h.pushConfigured && keyRefused) {
    red.push({ key: "server:apnskey", title: "Apple is refusing the server's push key",
      detail: `Apple said ${keyRefused.pushError}. Check the APNS_KEY_P8, APNS_KEY_ID, and APNS_TEAM_ID secrets on the server.` });
  }

  for (const d of h.devices) {
    const who = d.role === "kid" ? kidName(d.kidId) : undefined;
    const base = { kid: who, device: d.name };
    const pc = isPc(d);
    const seen = ms(d.lastSeen ?? d.createdAt);
    const age = now - seen;
    const isNew = now - ms(d.createdAt) < NEW_DEVICE_MS;

    // Push: the token is missing (parents need it for approvals and this check), or Apple called it dead.
    if (!pc && !isNew && h.pushConfigured) {
      if (!d.hasPushToken) {
        red.push({ ...base, key: `dev:${d.id}:push`, title: `${d.name} can't get pushes`,
          detail: d.role === "parent"
            ? `Approvals and health warnings can't reach ${d.name}. Open Family Control on it and allow notifications.`
            : `Its locks change only when the app is opened. Open Family Control on ${d.name} once.` });
      } else if (d.pushError && DEAD_TOKEN.test(d.pushError) && after(d.pushErrorAt, d.pushOkAt)) {
        red.push({ ...base, key: `dev:${d.id}:push`, title: `${d.name} stopped getting pushes`,
          detail: `Apple said ${d.pushError}. Opening Family Control on ${d.name} registers it again.` });
      }
    }
    if (d.role !== "kid") continue;

    // Check-ins.
    const staleMs = pc ? PC_STALE_MS : PHONE_STALE_MS;
    if (age > staleMs) {
      red.push({ ...base, key: `dev:${d.id}:checkin`, title: `${d.name} hasn't checked in since ${timeText(seen, h.tz)}`,
        detail: pc
          ? "If the PC has been on, the Chores agent may have stopped. Run the installer on it and choose Show status."
          : "It may be off, out of battery, or offline. If it's in use, open Family Control on it." });
      continue; // its last report is too old to judge the rest
    }

    // Windows PC agent.
    if (pc) {
      const r = d.report?.platform === "windows" ? d.report : null;
      if (!r) {
        red.push({ ...base, key: `dev:${d.id}:agent`, title: `The Chores agent on ${d.name} needs an update`,
          detail: "This version can't report its health. On that PC, run the installer as admin and choose Update the agent." });
        continue;
      }
      if (!r.accountFound) {
        red.push({ ...base, key: `dev:${d.id}:account`, title: `The kid's Windows account is missing on ${d.name}`,
          detail: "The agent can't find the account it locks. Run the installer on that PC and pair it again." });
      } else if (r.admin) {
        red.push({ ...base, key: `dev:${d.id}:admin`, title: `${who ?? "The kid"}'s Windows account on ${d.name} is an administrator`,
          detail: "The lock can't hold on an administrator account. Make it a Standard account (the installer offers to)." });
      }
      if (r.agentVersion < PC_TIME_AGENT) {
        red.push({ ...base, key: `dev:${d.id}:agent-time`, title: `The Chores agent on ${d.name} needs an update to count PC time`,
          detail: "PC and iPad time is shared, and this agent doesn't count the PC's minutes. On that PC, run the installer as admin and choose Update the agent." });
      }
      if (r.mode !== "enforce") {
        red.push({ ...base, key: `dev:${d.id}:testmode`, title: `${d.name} is in test mode`,
          detail: "It shows messages but doesn't lock. Run the installer on that PC and choose Turn on locking." });
      }
      continue;
    }

    // iPhone or iPad.
    const r = d.report?.platform === "ios" ? d.report : null;
    if (!r) continue; // an app from before the health check; it reports once it updates
    if (r.screenTime !== "approved") {
      red.push({ ...base, key: `dev:${d.id}:screentime`, title: `Screen Time permission is off on ${d.name}`,
        detail: `Nothing locks on ${d.name} until a parent turns it back on in Family Control there.` });
    }
    const kid = h.kids.find((k) => k.id === d.kidId);
    if (kid?.neverLockCheck && r.always.apps === 0 && r.always.categories === 0) {
      red.push({ ...base, key: `dev:${d.id}:neverlock`, safety: true, title: `Nothing is on the never-lock list on ${d.name}`,
        detail: `Apps like Loop and Dexcom could lock with the rest. On ${d.name}: Family Control, Parent settings, Choose apps that never lock.` });
    }
    if (r.testFlight && r.buildDate) {
      const expires = ms(r.buildDate) + TESTFLIGHT_DAYS * DAYS;
      if (expires - now <= BUILD_WARN_MS) {
        const gone = expires <= now;
        red.push({ ...base, key: `dev:${d.id}:build:${r.build}`,
          title: gone ? `The app on ${d.name} expired on ${dayText(expires, h.tz)}` : `The app on ${d.name} expires on ${dayText(expires, h.tz)}`,
          detail: `It runs TestFlight build ${r.build}. Install the newest build from TestFlight on ${d.name}${gone ? "" : " before then"}.` });
      }
    }
  }

  // AI grader.
  if (h.aiMode !== "off") {
    if (!h.aiKey) {
      red.push({ key: "ai:key", title: "AI photo checks have no API key",
        detail: "AI is turned on in Settings, but the server has no Claude key (ANTHROPIC_API_KEY), so requests wait for a parent." });
    } else if (h.ai.lastErrorAt && after(h.ai.lastErrorAt, h.ai.lastOkAt)) {
      red.push({ key: "ai:error", title: "The AI photo check is failing",
        detail: `Last try ${timeText(ms(h.ai.lastErrorAt), h.tz)}: ${h.ai.lastError ?? "no answer"}. Requests wait for a parent until it works.` });
    }
    if (h.aiStuck > 0) {
      red.push({ key: "ai:stuck", title: `${h.aiStuck === 1 ? "A chore request is" : `${h.aiStuck} chore requests are`} stuck waiting for the AI`,
        detail: "The AI should have looked by now. Approve from the app; the server's scheduled job may not be running." });
    }
  }
  return red;
}

/** One line for the morning brief. */
export function briefLine(red: RedItem[]): string {
  if (!red.length) return "Family Control: all green.";
  const list = red.map((r) => r.title).join("; ");
  return `Family Control: ${red.length === 1 ? "1 problem" : `${red.length} problems`}: ${list}.`;
}

/* ---------- reading the database ---------- */

async function shortId(tokenHash: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`health:${tokenHash}`));
  return [...new Uint8Array(d)].slice(0, 5).map((x) => x.toString(16).padStart(2, "0")).join("");
}

export async function getState<T>(env: Env, k: string): Promise<T | null> {
  const row = await env.DB.prepare("SELECT v FROM health_state WHERE k = ?").bind(k).first<{ v: string }>();
  try { return row ? (JSON.parse(row.v) as T) : null; } catch { return null; }
}
export async function setState(env: Env, k: string, v: unknown): Promise<void> {
  await env.DB.prepare("INSERT INTO health_state (k, v, at) VALUES (?, ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, at = excluded.at")
    .bind(k, JSON.stringify(v), new Date().toISOString()).run();
}

/** Remember how the last AI review went (one line of state, no photos or chore names). */
export async function recordAi(env: Env, ok: boolean, error?: string): Promise<void> {
  const cur = (await getState<AiState>(env, "ai")) ?? {};
  const at = new Date().toISOString();
  await setState(env, "ai", ok ? { ...cur, lastOkAt: at } : { ...cur, lastErrorAt: at, lastError: (error ?? "no answer").slice(0, 120) });
}

/** Remember Apple's answer for each device's last push. */
export async function recordPush(env: Env, results: { tokenHash: string; ok: boolean; error?: string }[]): Promise<void> {
  if (!results.length) return;
  const at = new Date().toISOString();
  await env.DB.batch(results.map((r) => r.ok
    ? env.DB.prepare("UPDATE devices SET push_ok_at = ? WHERE token_hash = ?").bind(at, r.tokenHash)
    : env.DB.prepare("UPDATE devices SET push_error = ?, push_error_at = ? WHERE token_hash = ?").bind((r.error ?? "error").slice(0, 120), at, r.tokenHash)));
}

export async function loadHealth(env: Env, aiMode: HealthInput["aiMode"], aiWaitMinutes: number, now = new Date()): Promise<HealthInput> {
  const [kids, devices] = await env.DB.batch([
    env.DB.prepare("SELECT id, name, never_lock_check FROM kids ORDER BY created_at"),
    env.DB.prepare("SELECT token_hash, role, name, kid_id, created_at, last_seen, apns_token, platform, report, report_at, push_ok_at, push_error, push_error_at FROM devices ORDER BY created_at"),
  ]);
  type DevRow = { token_hash: string; role: "parent" | "kid"; name: string; kid_id: string | null; created_at: string; last_seen: string | null;
    apns_token: string | null; platform: string | null; report: string | null; report_at: string | null;
    push_ok_at: string | null; push_error: string | null; push_error_at: string | null };
  const devs: HealthDevice[] = [];
  for (const d of devices.results as DevRow[]) {
    let report: DeviceReport | null = null;
    try { report = d.report ? reportIn(JSON.parse(d.report)) : null; } catch { report = null; }
    devs.push({ id: await shortId(d.token_hash), role: d.role, name: d.name, kidId: d.kid_id, createdAt: d.created_at, lastSeen: d.last_seen,
      hasPushToken: !!d.apns_token, platform: d.platform, report, reportAt: d.report_at,
      pushOkAt: d.push_ok_at, pushError: d.push_error, pushErrorAt: d.push_error_at });
  }
  let aiStuck = 0;
  if (aiMode !== "off" && (env.ANTHROPIC_API_KEY || env.GEMINI_API_KEY)) {
    // In "always" mode the AI looks right away; in "backup" after aiWaitMinutes. Allow 30 more minutes.
    const wait = (aiMode === "always" ? 0 : aiWaitMinutes) + 30;
    const cutoff = new Date(now.getTime() - wait * 60_000).toISOString();
    const row = await env.DB.prepare("SELECT COUNT(*) AS c FROM submissions WHERE status = 'pending' AND ai_checked = 0 AND created_at <= ?")
      .bind(cutoff).first<{ c: number }>();
    aiStuck = row?.c ?? 0;
  }
  return {
    now, tz: env.TZ,
    pushConfigured: !!(env.APNS_KEY_P8 && env.APNS_KEY_ID && env.APNS_TEAM_ID),
    kids: (kids.results as { id: string; name: string; never_lock_check: number }[]).map((k) => ({ id: k.id, name: k.name, neverLockCheck: !!k.never_lock_check })),
    devices: devs, aiMode, aiKey: !!(env.ANTHROPIC_API_KEY || env.GEMINI_API_KEY), ai: (await getState<AiState>(env, "ai")) ?? {}, aiStuck,
  };
}

/* ---------- telling the parents ---------- */

/** No pushes between 21:30 and 06:30 (family time zone), except for a medical-app risk. */
export function quietHours(now: Date, tz: string): boolean {
  const hm = new Intl.DateTimeFormat("en-GB", { timeZone: tz, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(now);
  return hm >= "21:30" || hm < "06:30";
}

interface Seen { first: Record<string, string>; told: string[] }

/**
 * Which red items to push now. An item is told once: when it has been red on two checks in a row
 * (so a blip doesn't wake anyone), or at once if it is a safety item. Outside quiet hours only,
 * except safety items. Items that clear are forgotten, so a later return is news again.
 */
export function toTell(red: RedItem[], seen: Seen, now: Date, tz: string, minAgeMs = 10 * 60_000): { tell: RedItem[]; next: Seen } {
  const first: Record<string, string> = {};
  for (const r of red) first[r.key] = seen.first[r.key] ?? now.toISOString();
  const told = seen.told.filter((k) => k in first);
  const quiet = quietHours(now, tz);
  const tell = red.filter((r) => !told.includes(r.key)
    && (r.safety || (!quiet && now.getTime() - Date.parse(first[r.key]) >= minAgeMs)));
  return { tell, next: { first, told: [...told, ...tell.map((r) => r.key)] } };
}

/** The scheduled check. `notify` sends one push to every parent phone. */
export async function healthTick(env: Env, aiMode: HealthInput["aiMode"], aiWaitMinutes: number,
  notify: (title: string, body: string) => Promise<void>): Promise<void> {
  const now = new Date();
  const red = evaluate(await loadHealth(env, aiMode, aiWaitMinutes, now));
  const seen = (await getState<Seen>(env, "seen")) ?? { first: {}, told: [] };
  const { tell, next } = toTell(red, seen, now, env.TZ);
  if (tell.length) {
    const title = tell.length === 1 ? tell[0].title : `Family Control: ${tell.length} things need a look`;
    const text = tell.length === 1 ? tell[0].detail : tell.map((r) => r.title).join(". ") + ".";
    await notify(title, text);
  }
  await setState(env, "seen", next);
  await setState(env, "last", { at: now.toISOString(), red: red.map((r) => r.key) });
}
