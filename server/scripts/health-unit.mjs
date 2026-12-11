// Rules of the health check (server/src/health.ts), without a database.
// Run: node --experimental-strip-types scripts/health-unit.mjs   (Node 22.6+)
import assert from "node:assert/strict";
import { evaluate, toTell, briefLine, reportIn, quietHours } from "../src/health.ts";

const now = new Date("2026-12-10T17:00:00Z"); // noon in New York
const ago = (h) => new Date(now.getTime() - h * 3_600_000).toISOString();
const dev = (o) => ({ id: "d1", role: "kid", name: "Penny's iPhone", kidId: "p", createdAt: ago(500), lastSeen: ago(1), hasPushToken: true,
  platform: "ios", report: null, reportAt: ago(1), pushOkAt: ago(2), pushError: null, pushErrorAt: null, ...o });
const ios = (o = {}) => reportIn({ platform: "ios", model: "iPhone", appVersion: "1.0", build: "57", buildDate: ago(24 * 10), testFlight: true,
  screenTime: "approved", always: { apps: 2, categories: 0, sites: 0 }, ...o });
const win = (o = {}) => reportIn({ platform: "windows", agentVersion: "2026.12.11", mode: "enforce", admin: false, accountFound: true, ...o });
const base = (devices, o = {}) => ({ now, tz: "America/New_York", pushConfigured: true,
  kids: [{ id: "p", name: "Penny", neverLockCheck: true }, { id: "k", name: "Kadyn", neverLockCheck: false }],
  devices, aiMode: "off", aiKey: false, ai: {}, aiStuck: 0, ...o });
const keys = (h) => evaluate(h).map((r) => r.key);

// All green.
assert.deepEqual(keys(base([dev({ report: ios() }), dev({ id: "pc", name: "KADYN-PC (PC)", kidId: "k", platform: "windows", report: win() }),
  dev({ id: "par", role: "parent", name: "Chris", kidId: null })])), []);
assert.equal(briefLine([]), "Family Control: all green.");

// iPhone problems.
assert.deepEqual(keys(base([dev({ report: ios({ screenTime: "denied", always: { apps: 0, categories: 0 } }) })])),
  ["dev:d1:screentime", "dev:d1:neverlock"]);
assert.equal(evaluate(base([dev({ report: ios({ always: { apps: 0 } }) })]))[0].safety, true);
// Kadyn has no never-lock check, so an empty list is fine for him.
assert.deepEqual(keys(base([dev({ kidId: "k", report: ios({ always: { apps: 0 } }) })])), []);
// TestFlight: 80 days old warns (10 days left), 70 days old doesn't.
assert.deepEqual(keys(base([dev({ report: ios({ buildDate: ago(24 * 80) }) })])), ["dev:d1:build:57"]);
assert.deepEqual(keys(base([dev({ report: ios({ buildDate: ago(24 * 70) }) })])), []);
assert.deepEqual(keys(base([dev({ report: ios({ buildDate: ago(24 * 80), testFlight: false }) })])), []);
// Check-ins: a phone 2+ days quiet, a PC 3+ days quiet; a stale device skips its old report.
assert.deepEqual(keys(base([dev({ lastSeen: ago(49), report: ios({ screenTime: "denied" }) })])), ["dev:d1:checkin"]);
assert.deepEqual(keys(base([dev({ name: "X (PC)", platform: "windows", lastSeen: ago(60), report: win() })])), []);
assert.deepEqual(keys(base([dev({ name: "X (PC)", platform: "windows", lastSeen: ago(73), report: win() })])), ["dev:d1:checkin"]);

// Windows: old agent, test mode, admin account.
assert.deepEqual(keys(base([dev({ name: "KADYN-PC (PC)", platform: null, kidId: "k" })])), ["dev:d1:agent"]);
assert.deepEqual(keys(base([dev({ name: "P (PC)", platform: "windows", kidId: "k", report: win({ mode: "watch", admin: true }) })])),
  ["dev:d1:admin", "dev:d1:testmode"]);
// An agent from before PC time counting asks for an update.
assert.deepEqual(keys(base([dev({ name: "Q (PC)", platform: "windows", report: win({ agentVersion: "2026.12.10" }) })])), ["dev:d1:agent-time"]);

// Pushes: server key missing; a phone without a token; a dead token; a newer success clears it.
assert.deepEqual(keys(base([], { pushConfigured: false })), ["server:push"]);
assert.deepEqual(keys(base([dev({ role: "parent", kidId: null, name: "Rachelle", hasPushToken: false })])), ["dev:d1:push"]);
assert.deepEqual(keys(base([dev({ report: ios(), pushError: "410 Unregistered", pushErrorAt: ago(1), pushOkAt: ago(3) })])), ["dev:d1:push"]);
assert.deepEqual(keys(base([dev({ report: ios(), pushError: "410 Unregistered", pushErrorAt: ago(3), pushOkAt: ago(1) })])), []);
assert.deepEqual(keys(base([dev({ report: ios(), pushError: "403 InvalidProviderToken", pushErrorAt: ago(1), pushOkAt: ago(3) })])), ["server:apnskey"]);
// A device paired minutes ago may not have its token yet.
assert.deepEqual(keys(base([dev({ createdAt: ago(0.2), hasPushToken: false })])), []);

// AI grader.
assert.deepEqual(keys(base([], { aiMode: "backup", aiKey: false })), ["ai:key"]);
assert.deepEqual(keys(base([], { aiMode: "backup", aiKey: true, ai: { lastOkAt: ago(5), lastErrorAt: ago(1), lastError: "Gemini answered 429" } })), ["ai:error"]);
assert.deepEqual(keys(base([], { aiMode: "backup", aiKey: true, ai: { lastOkAt: ago(1), lastErrorAt: ago(5) } })), []);
assert.deepEqual(keys(base([], { aiMode: "always", aiKey: true, aiStuck: 2 })), ["ai:stuck"]);
assert.deepEqual(keys(base([], { aiMode: "off", aiKey: false, aiStuck: 2 })), []);

// Telling the parents: not on the first sighting, yes on the next check, never twice.
const red = evaluate(base([dev({ report: ios({ screenTime: "denied" }) })]));
let r1 = toTell(red, { first: {}, told: [] }, now, "America/New_York");
assert.equal(r1.tell.length, 0);
let r2 = toTell(red, r1.next, new Date(now.getTime() + 15 * 60_000), "America/New_York");
assert.equal(r2.tell.length, 1);
let r3 = toTell(red, r2.next, new Date(now.getTime() + 30 * 60_000), "America/New_York");
assert.equal(r3.tell.length, 0);
// Cleared, then back: news again.
const r4 = toTell([], r3.next, new Date(now.getTime() + 45 * 60_000), "America/New_York");
assert.deepEqual(r4.next, { first: {}, told: [] });
// Safety items go out at once, even at night; others wait for morning.
const night = new Date("2026-12-11T04:00:00Z"); // 11 PM New York
assert.equal(quietHours(night, "America/New_York"), true);
assert.equal(quietHours(now, "America/New_York"), false);
const safety = evaluate(base([dev({ report: ios({ always: { apps: 0 } }) })]));
assert.equal(toTell(safety, { first: {}, told: [] }, night, "America/New_York").tell.length, 1);
const nightOld = { first: { [red[0].key]: ago(24) }, told: [] };
assert.equal(toTell(red, nightOld, night, "America/New_York").tell.length, 0);

// Reports are cleaned up.
assert.equal(reportIn({ platform: "mac" }), null);
assert.equal(reportIn({ platform: "ios", screenTime: "weird" }).screenTime, "unknown");
assert.equal(reportIn({ platform: "windows", mode: "x" }).mode, "unknown");

console.log("health rules: all passed");
