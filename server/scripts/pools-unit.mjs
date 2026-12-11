// Screen time pools (server/src/pools.ts), without a database.
// Run: node --experimental-strip-types scripts/pools-unit.mjs   (Node 22.6+)
import assert from "node:assert/strict";
import { pools, deviceKindOf, poolOf } from "../src/pools.ts";

const base = { phoneDaily: 120, screensDaily: 60, bonus: 0, penalty: 0, phoneExtra: 0, screensExtra: 0, usage: [] };
const at = "2026-12-11T15:00:00Z";

// Defaults: two separate pools, nothing used.
let p = pools(base);
assert.equal(p.phone.allowance, 120);
assert.equal(p.screens.allowance, 60);
assert.equal(p.allowance, 120, "top level is the phone pool, for older apps");
assert.equal(p.screens.usedMinutes, null);
assert.equal(p.screens.minutesLeft, 60);

// Bonuses and penalties count in both pools; added time only in its own.
p = pools({ ...base, bonus: 10, penalty: 15, phoneExtra: 30, screensExtra: 5 });
assert.equal(p.phone.allowance, 120 + 10 - 15 + 30);
assert.equal(p.screens.allowance, 60 + 10 - 15 + 5);

// Minutes earned from anytime chores count in both pools, and penalties still come off.
p = pools({ ...base, earned: 20, penalty: 5 });
assert.equal(p.phone.allowance, 120 + 20 - 5);
assert.equal(p.screens.allowance, 60 + 20 - 5);
assert.equal(p.earnedMinutes, 20);
assert.equal(pools(base).earnedMinutes, 0, "older callers send no earned minutes");

// Phone minutes don't touch the PC and iPad pool; iPad and PC share one.
p = pools({ ...base, usage: [
  { kind: "phone", minutes: 90, at },
  { kind: "tablet", minutes: 20, at },
  { kind: "pc", minutes: 25, at: "2026-12-11T16:00:00Z" },
] });
assert.equal(p.phone.usedMinutes, 90);
assert.equal(p.screens.usedMinutes, 45);
assert.equal(p.screens.minutesLeft, 15);
assert.equal(p.screens.ipadAllowance, 35, "the iPad enforces 60 less the PC's 25");
assert.equal(p.screens.usedAt, "2026-12-11T16:00:00Z");

// Used up, and never below zero.
p = pools({ ...base, usage: [{ kind: "pc", minutes: 70, at }] });
assert.equal(p.screens.minutesLeft, 0);
assert.equal(p.screens.ipadAllowance, 0);

// 0 = no limit; the cap is 240.
p = pools({ ...base, screensDaily: 0, phoneDaily: 999, bonus: 30 });
assert.equal(p.screens.allowance, null);
assert.equal(p.screens.ipadAllowance, null);
assert.equal(p.phone.allowance, 240);

// A report from a build before the split counts as phone time.
p = pools({ ...base, legacyUsed: 40, legacyUsedAt: at });
assert.equal(p.phone.usedMinutes, 40);

// Which device a report came from.
assert.equal(deviceKindOf("tablet", "ios", "iPhone"), "tablet");
assert.equal(deviceKindOf(undefined, "windows", null), "pc");
assert.equal(deviceKindOf(undefined, "ios", "iPad"), "tablet");
assert.equal(deviceKindOf(undefined, "ios", "iPhone"), "phone");
assert.equal(deviceKindOf("laptop", null, null), "phone");
assert.equal(poolOf("pc"), "screens");
assert.equal(poolOf("tablet"), "screens");
assert.equal(poolOf("phone"), "phone");

console.log("pools: all ok");
