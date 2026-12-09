// Family Control server: one family's kids, chores, approvals, photos, and pause state.
// Parents approve from their own phones; kid devices read their state and lock or unlock.
import { sendPush, type PushTarget } from "./apns";
import { reviewPhoto, type PhotoVerdict } from "./gemini";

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
  GEMINI_API_KEY?: string;
}

type Role = "parent" | "kid";
interface Device { tokenHash: string; role: Role; name: string; kidId: string | null }
type Json = Record<string, unknown>;

const PHOTO_MAX_BYTES = 4_000_000;
const PHOTO_KEEP_DAYS = 7;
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

interface Settings { photoProof: boolean; aiMode: "off" | "backup" | "always"; aiWaitMinutes: number; standardChores: string[]; hiddenChores: string[] }

/** Chore names a parent keeps in Settings to pick from when adding a chore. */
function choreList(v: unknown, max = 50): string[] {
  if (!Array.isArray(v)) return [];
  const out: string[] = [];
  for (const x of v) {
    const t = typeof x === "string" ? x.trim().slice(0, 80) : "";
    if (t && !out.some((o) => o.toLowerCase() === t.toLowerCase())) out.push(t);
  }
  return out.slice(0, max);
}

async function readSettings(env: Env): Promise<Settings> {
  const rows = await env.DB.prepare("SELECT k, v FROM settings").all<{ k: string; v: string }>();
  const m: Json = {};
  for (const r of rows.results) m[r.k] = JSON.parse(r.v);
  const aiMode = m.aiMode === "backup" || m.aiMode === "always" ? m.aiMode : "off";
  const wait = Number(m.aiWaitMinutes);
  return { photoProof: m.photoProof === true, aiMode, aiWaitMinutes: Number.isFinite(wait) ? wait : 15,
    standardChores: choreList(m.standardChores), hiddenChores: choreList(m.hiddenChores, 100) };
}

/* ---------- reads ---------- */

interface KidRow {
  id: string; name: string; bedtime_start: string; bedtime_end: string;
  weekend_bedtime_start: string | null; weekend_bedtime_end: string | null; reminders: string;
  pause_from: string | null; pause_until: string | null; pause_indefinite: number;
  day_pass_date: string | null; day_pass_skip_bedtime: number;
  lock_mode: string; apps_block: string | null; apps_allow: string | null; apps_updated_by: string | null; apps_updated_at: string | null;
  device_apps: string | null; device_clear_seq: number;
}
interface ChoreRow { id: string; kid_id: string; title: string; needs_photo: number; sort: number }
interface SubRow {
  id: string; kid_id: string; date: string; items: string; status: string; note: string | null;
  decided_by: string | null; decided_at: string | null; ai_checked: number; ai_result: string | null; created_at: string;
}

const choreOut = (c: ChoreRow) => ({ id: c.id, title: c.title, needsPhoto: !!c.needs_photo });
const subOut = (s: SubRow) => ({
  id: s.id, kidId: s.kid_id, date: s.date, items: JSON.parse(s.items), status: s.status, note: s.note,
  decidedBy: s.decided_by, decidedAt: s.decided_at, ai: s.ai_result ? JSON.parse(s.ai_result) : null, createdAt: s.created_at,
});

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
  for (const mode of ["block", "allow"]) {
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

async function kidView(env: Env, kidId: string) {
  const date = today(env);
  const [k, chores, day, sub] = await env.DB.batch([
    env.DB.prepare("SELECT * FROM kids WHERE id = ?").bind(kidId),
    env.DB.prepare("SELECT * FROM chores WHERE kid_id = ? AND active = 1 ORDER BY sort, created_at").bind(kidId),
    env.DB.prepare("SELECT approved, decided_by, bonus_minutes FROM days WHERE kid_id = ? AND date = ?").bind(kidId, date),
    env.DB.prepare("SELECT * FROM submissions WHERE kid_id = ? AND date = ? ORDER BY created_at DESC LIMIT 1").bind(kidId, date),
  ]);
  const kid = k.results[0] as KidRow | undefined;
  if (!kid) return null;
  const d = day.results[0] as { approved: number; decided_by: string | null; bonus_minutes: number } | undefined;
  const s = sub.results[0] as SubRow | undefined;
  return {
    kid: {
      id: kid.id, name: kid.name, bedtimeStart: kid.bedtime_start, bedtimeEnd: kid.bedtime_end,
      weekendBedtimeStart: kid.weekend_bedtime_start, weekendBedtimeEnd: kid.weekend_bedtime_end,
      reminders: JSON.parse(kid.reminders || "[]") as string[],
    },
    date,
    chores: (chores.results as ChoreRow[]).map(choreOut),
    approved: !!d?.approved,
    approvedBy: d?.decided_by ?? null,
    submission: s ? subOut(s) : null,
    pause: pauseOut(kid),
    dayPass: dayPassOut(env, kid),
    bonusMinutes: d?.bonus_minutes ?? 0,
    apps: appsOut(kid),
  };
}

async function familyView(env: Env) {
  const kids = await env.DB.prepare("SELECT id FROM kids ORDER BY created_at").all<{ id: string }>();
  const views = [];
  for (const k of kids.results) views.push(await kidView(env, k.id));
  const devices = await env.DB.prepare("SELECT role, name, kid_id, last_seen FROM devices ORDER BY created_at").all();
  return { kids: views.filter(Boolean), settings: await readSettings(env), devices: devices.results, serverTime: nowIso() };
}

/* ---------- push ---------- */

async function pushTargets(env: Env, where: string, ...binds: unknown[]): Promise<PushTarget[]> {
  const rows = await env.DB.prepare(`SELECT apns_token, apns_env FROM devices WHERE apns_token IS NOT NULL AND ${where}`)
    .bind(...binds).all<{ apns_token: string; apns_env: string }>();
  return rows.results.map((r) => ({ token: r.apns_token, sandbox: r.apns_env !== "production" }));
}

async function notifyParents(env: Env, title: string, bodyText: string, data: Json, category?: string) {
  const targets = await pushTargets(env, "role = 'parent'");
  await sendPush(env, targets, { title, body: bodyText, data, category });
}

/** Tell a kid's devices to refresh (silent) and show a message. */
async function notifyKid(env: Env, kidId: string, title: string, bodyText: string) {
  const targets = await pushTargets(env, "role = 'kid' AND kid_id = ?", kidId);
  await sendPush(env, targets, { title, body: bodyText, data: { refresh: true }, contentAvailable: true });
}

/* ---------- decisions ---------- */

async function decide(env: Env, sub: SubRow, approve: boolean, by: string, note: string | null, bonus = 0) {
  const at = nowIso();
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

/** Gemini looks at each photo. All done → approve; any clearly not done → send back; otherwise wait for a parent. */
async function aiReview(env: Env, sub: SubRow) {
  if (!env.GEMINI_API_KEY) return;
  const items = JSON.parse(sub.items) as { choreId: string; title: string; photoKey?: string; duplicate?: boolean }[];
  const photoItems = items.filter((i) => i.photoKey);
  if (!photoItems.length) {
    await env.DB.prepare("UPDATE submissions SET ai_checked = 1, ai_result = ? WHERE id = ?")
      .bind(JSON.stringify({ skipped: "no photos to review" }), sub.id).run();
    return;
  }
  const results: (PhotoVerdict & { choreId: string; title: string })[] = [];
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
    const v = await reviewPhoto(env, item.title, new Uint8Array(buf));
    results.push({ choreId: item.choreId, title: item.title, ...v });
  }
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

  // Photos: parents see all; a kid sees their own.
  const photoMatch = path.match(/^\/api\/photos\/([A-Za-z0-9_-]{8,80}\.jpg)$/);
  if (photoMatch && m === "GET") {
    const key = photoMatch[1];
    const meta = await env.DB.prepare("SELECT kid_id FROM photos WHERE key = ?").bind(key).first<{ kid_id: string }>();
    if (!meta || (dev.role === "kid" && meta.kid_id !== dev.kidId)) return fail(404, "not found");
    const buf = await env.PHOTOS.get(key, "arrayBuffer");
    if (!buf) return fail(404, "not found");
    return new Response(buf, { headers: { "content-type": "image/jpeg", "cache-control": "private, max-age=86400" } });
  }

  if (dev.role === "kid") return kidRoutes(req, env, ctx, dev, path, m);
  return parentRoutes(req, env, ctx, dev, path, m);
}

async function makeCode(env: Env, role: Role, name: string, kidId: string | null) {
  const code = pairCode();
  const expiresAt = new Date(Date.now() + PAIR_CODE_MINUTES * 60_000).toISOString();
  await env.DB.prepare("INSERT INTO pair_codes (code_hash, role, name, kid_id, expires_at) VALUES (?, ?, ?, ?, ?)")
    .bind(await sha256Hex(normalizeCode(code)), role, name, kidId, expiresAt).run();
  return { code, expiresAt };
}

async function kidRoutes(req: Request, env: Env, ctx: ExecutionContext, dev: Device, path: string, m: string): Promise<Response> {
  const kidId = dev.kidId!;

  if (path === "/api/kid/state" && m === "GET") {
    const v = await kidView(env, kidId);
    return v ? json({ ...v, settings: await readSettings(env) }) : fail(404, "kid not found");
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
    const v = await kidView(env, kidId);
    return v ? json({ ...v, settings: await readSettings(env) }) : fail(404, "kid not found");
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

  if (path === "/api/kid/submit" && m === "POST") {
    const b = await body(req);
    const date = today(env);
    const settings = await readSettings(env);
    const chores = (await env.DB.prepare("SELECT * FROM chores WHERE kid_id = ? AND active = 1").bind(kidId).all<ChoreRow>()).results;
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
    if (Array.isArray(b.standardChores)) stmts.push(["standardChores", choreList(b.standardChores)]);
    if (Array.isArray(b.hiddenChores)) stmts.push(["hiddenChores", choreList(b.hiddenChores, 100)]);
    await env.DB.batch(stmts.map(([k, v]) =>
      env.DB.prepare("INSERT INTO settings (k, v) VALUES (?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v").bind(k, JSON.stringify(v))));
    return json(await readSettings(env));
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

  let mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)$/);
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
    if (Array.isArray(b.reminders)) {
      const list = b.reminders.map((r) => str(r, 80)).filter(Boolean).slice(0, 12);
      await env.DB.prepare("UPDATE kids SET reminders = ? WHERE id = ?").bind(JSON.stringify(list), mm[1]).run();
    }
    ctx.waitUntil(notifyKid(env, mm[1], "Schedule updated", "Your bedtime settings changed."));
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

  // Approve or re-lock a kid without a request (e.g. "you can have your iPad now").
  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/(unlock|lock)$/);
  if (mm && m === "POST") {
    const date = today(env);
    const approve = mm[2] === "unlock";
    await env.DB.prepare(
      "INSERT INTO days (kid_id, date, approved, decided_by, decided_at) VALUES (?, ?, ?, ?, ?) " +
      "ON CONFLICT(kid_id, date) DO UPDATE SET approved = excluded.approved, decided_by = excluded.decided_by, decided_at = excluded.decided_at",
    ).bind(mm[1], date, approve ? 1 : 0, dev.name, nowIso()).run();
    ctx.waitUntil(notifyKid(env, mm[1], approve ? "Unlocked" : "Locked", approve ? `${dev.name} unlocked your apps.` : `${dev.name} locked your apps.`));
    return json(await kidView(env, mm[1]));
  }

  mm = path.match(/^\/api\/kids\/([A-Za-z0-9_-]+)\/chores$/);
  if (mm && m === "POST") {
    const b = await body(req);
    const title = str(b.title, 80);
    if (!title) return fail(400, "title required");
    const id = randomId(9);
    await env.DB.prepare("INSERT INTO chores (id, kid_id, title, needs_photo, sort, created_at) VALUES (?, ?, ?, ?, (SELECT COALESCE(MAX(sort), 0) + 1 FROM chores WHERE kid_id = ?), ?)")
      .bind(id, mm[1], title, b.needsPhoto === true ? 1 : 0, mm[1], nowIso()).run();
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
      if (typeof b.title === "string" && str(b.title, 80)) await env.DB.prepare("UPDATE chores SET title = ? WHERE id = ?").bind(str(b.title, 80), mm[1]).run();
      if (typeof b.needsPhoto === "boolean") await env.DB.prepare("UPDATE chores SET needs_photo = ? WHERE id = ?").bind(b.needsPhoto ? 1 : 0, mm[1]).run();
    }
    return json(await kidView(env, c.kid_id));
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
    await decide(env, { ...sub, status: "pending" }, approve, dev.name, str(b.note, 300) || null);
    if (!approve) {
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
  if (settings.aiMode === "backup" && env.GEMINI_API_KEY) {
    const cutoff = new Date(Date.now() - settings.aiWaitMinutes * 60_000).toISOString();
    const due = await env.DB.prepare(
      "SELECT * FROM submissions WHERE status = 'pending' AND ai_checked = 0 AND created_at <= ? ORDER BY created_at LIMIT 5",
    ).bind(cutoff).all<SubRow>();
    for (const s of due.results) await aiReview(env, s);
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
