/**
 * Standard screen time in two daily pools per kid:
 *
 *   phone   - the kid's iPhone. Set with kids.daily_minutes (the original setting).
 *   screens - the kid's iPad and Windows PC together, one shared count. Set with kids.screens_minutes.
 *
 * Each pool's allowance today = its daily minutes + approval bonuses and old "add time" (days.bonus_minutes,
 * both pools) + minutes earned from approved anytime chores (days.earned_minutes, both pools)
 * + minutes a parent added to that pool only (days.phone_extra / days.screens_extra)
 * - late or missed chore penalties (days.penalty_minutes, both pools). Daily minutes 0 = no limit.
 *
 * Devices count their own minutes and report them (POST /api/kid/usage), one row per device per day.
 * An iPhone or iPad enforces its own count, so the server tells an iPad its allowance minus what the
 * PC has used; the PC agent gets the shared allowance and the iPad minutes and enforces the rest.
 * No imports, so it can be unit tested with plain Node (scripts/pools-unit.mjs).
 */

export const MAX_DAILY_MINUTES = 240;   // the iPhone or iPad counts up to 4 hours (ios/Shared/DailyTime.swift)

export type Pool = "phone" | "screens";
export type DeviceKind = "phone" | "tablet" | "pc";

export const poolOf = (kind: DeviceKind): Pool => (kind === "phone" ? "phone" : "screens");

/** What kind of device a usage report came from: its own word, else its health report, else a phone. */
export function deviceKindOf(said: unknown, platform: string | null, model: string | null): DeviceKind {
  if (said === "phone" || said === "tablet" || said === "pc") return said;
  if (platform === "windows") return "pc";
  if (model && /^ipad/i.test(model)) return "tablet";
  return "phone";
}

export interface UsageRow { kind: DeviceKind; minutes: number; at: string | null }

export interface PoolsIn {
  phoneDaily: number | null;     // kids.daily_minutes
  screensDaily: number | null;   // kids.screens_minutes
  bonus: number;                 // days.bonus_minutes
  earned?: number;               // days.earned_minutes: approved anytime chores
  penalty: number;               // days.penalty_minutes
  phoneExtra: number;            // days.phone_extra
  screensExtra: number;          // days.screens_extra
  usage: UsageRow[];             // today's reports, one per device
  legacyUsed?: number | null;    // days.used_minutes, from builds before the split (counted as phone)
  legacyUsedAt?: string | null;
}

const clampDaily = (m: number | null) => Math.max(0, Math.min(MAX_DAILY_MINUTES, m ?? 0));
const allowanceOf = (daily: number, add: number) =>
  daily > 0 ? Math.max(0, Math.min(MAX_DAILY_MINUTES, daily + add)) : null;
const sum = (rows: UsageRow[]) => rows.reduce((t, r) => t + r.minutes, 0);
const latest = (rows: UsageRow[]) => rows.map((r) => r.at).filter((x): x is string => !!x).sort().at(-1) ?? null;

export function pools(x: PoolsIn) {
  const phoneDaily = clampDaily(x.phoneDaily), screensDaily = clampDaily(x.screensDaily);
  const earned = x.earned ?? 0;
  const phoneRows = x.usage.filter((r) => r.kind === "phone");
  const ipadRows = x.usage.filter((r) => r.kind === "tablet");
  const pcRows = x.usage.filter((r) => r.kind === "pc");
  const phoneUsed = phoneRows.length ? sum(phoneRows) : (x.legacyUsed ?? null);
  const ipadMinutes = sum(ipadRows), pcMinutes = sum(pcRows);
  const screensUsed = ipadRows.length || pcRows.length ? ipadMinutes + pcMinutes : null;
  const phone = {
    dailyMinutes: phoneDaily,
    extraMinutes: x.phoneExtra,
    allowance: allowanceOf(phoneDaily, x.bonus + earned + x.phoneExtra - x.penalty),
    usedMinutes: phoneUsed,
    usedAt: phoneRows.length ? latest(phoneRows) : (x.legacyUsedAt ?? null),
  };
  const screensAllowance = allowanceOf(screensDaily, x.bonus + earned + x.screensExtra - x.penalty);
  const screens = {
    dailyMinutes: screensDaily,
    extraMinutes: x.screensExtra,
    allowance: screensAllowance,
    usedMinutes: screensUsed,
    usedAt: latest([...ipadRows, ...pcRows]),
    ipadMinutes,
    pcMinutes,
    /** What an iPad enforces on its own count: the shared allowance less the PC's minutes. */
    ipadAllowance: screensAllowance == null ? null : Math.max(0, screensAllowance - pcMinutes),
    minutesLeft: screensAllowance == null ? null : Math.max(0, screensAllowance - ipadMinutes - pcMinutes),
  };
  return {
    // The phone pool at the top level, as before the split, for older apps.
    dailyMinutes: phone.dailyMinutes,
    bonusMinutes: x.bonus,
    earnedMinutes: earned,
    penaltyMinutes: x.penalty,
    allowance: phone.allowance,
    usedMinutes: phone.usedMinutes,
    usedAt: phone.usedAt,
    phone,
    screens,
  };
}
