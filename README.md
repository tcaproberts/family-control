# Family Control

A small iPhone and iPad app for one family. Apps a parent picks stay locked each morning until the
day's chores are done and a parent approves. A parent can lock screens now or after a countdown
(with a 1-minute warning), give a Day Pass for sick days and trips, and approve with a +5 minute
bonus. Screens lock automatically at bedtime, with a 15-minute warning, and weekends can have a
later bedtime.

It uses Apple's Screen Time APIs (FamilyControls, ManagedSettings, and DeviceActivity) through
Family Sharing. The app collects no data and shows no ads.

## Layout

- `ios/project.yml`: XcodeGen spec (CI generates the Xcode project)
- `ios/FamilyControl`: the app (kid checklist and parent screen)
- `ios/Shared`: state, shields, and schedules shared with the extensions through an App Group
- `ios/Monitor`: DeviceActivity monitor (bedtime, wind-down warning, end of a pause, and screen time used)
- `ios/ShieldConfig` and `ios/ShieldAction`: the screen shown on a locked app, and its button
- `ios/NotificationService`: applies the lock state carried in a push while the app is closed
- `server`: the Cloudflare Worker parents and kid devices talk to; it sends the pushes

## Locks without opening the app

A kid's device locks and unlocks on its own, in four ways. All of them use `ios/Shared/LockSync.swift`
and `ios/Shared/Shields.swift`.

1. Schedules (`ios/Monitor`): bedtime, pauses, Day Pass, and routine gates start and end on time, offline.
   The server sends a week of routine gates. If it can't be reached for longer than that, the device
   repeats a saved weekly pattern (plain school days and weekends) until it hears from the server
   again. A gate from the pattern can't be cleared offline, so it stays locked until it ends; bedtime
   still wins, and the always-allowed apps (Loop, Dexcom) stay open through every lock.
2. Silent push (`content-available`): the app wakes in the background, applies the lock state in
   the payload, and then refreshes from the server.
3. Alert push (`mutable-content`): the NotificationService extension applies the lock state in the
   payload, even if the app was swiped away. Apple does not document setting Screen Time shields
   from this kind of extension, so it must be checked on a real device.
4. The OK button on a locked app re-reads the saved state and removes the lock if it is out of date.

Every server change to a kid's locks sends both pushes with the state in the payload (`fc`,
built by `lockSnapshot` in `server/src/index.ts`). The parent's app lists are too large for a push
and still arrive when the app refreshes.

Push needs these Worker secrets (`cd server && npx wrangler secret put NAME`; never committed):

- `APNS_KEY_P8`: the contents of an Apple Push Notifications key (`AuthKey_XXXXXXXXXX.p8`)
- `APNS_KEY_ID`: that key's 10-character ID
- `APNS_TEAM_ID`: the Apple Developer team ID

`APNS_TOPIC` in `server/wrangler.jsonc` is the app's bundle ID. Without the secrets the server
sends no pushes, and devices change only when the app is opened.

## Screen time

Once chores are done, the apps that lock stay open for a set number of minutes a day, in two pools
per kid (`server/src/pools.ts`), each set on the kid's page, Screen time:

- **Phone**: the kid's iPhone (60 unless a parent changes it).
- **PC and iPad**: the kid's iPad and Windows PC together, one shared count (60 unless changed).

Approval bonuses add to both pools and late or missed chore penalties take from both. "Add 15 phone
minutes" and "Add 15 PC and iPad minutes" add to one. When a pool is used up, those screens lock
until the next morning. A Day Pass lifts both; bedtime, pauses, and routine gates still lock as before.

The kid's iPhone or iPad counts the minutes itself (`ios/Shared/DailyTime.swift`): a DeviceActivity
schedule over the whole day with an event every 5 minutes of use of the apps that lock, minus the
always-allowed ones, so Loop and Dexcom are never counted or locked. "Allow only chosen" mode can't
be counted, so it has no limit. The PC agent counts the minutes the kid is signed in with the screen
unlocked. Each device reports its minutes (`POST /api/kid/usage`, with `device`: phone, tablet, or
pc). An iPad is told the shared allowance less the PC's minutes, and the PC agent gets the shared
allowance and the iPad's minutes, so each locks on its own count, offline too. iPad minutes reach the
server when the Family Control app runs (opened, or woken by a push), so the PC can run a little over
between reports; when a PC report uses up the pool, the iPads get a push and lock.

## Anytime chores

Optional extras a parent adds per kid on the kid's page ("Add anytime chores"), each worth its own
minutes of screen time (5 to 60, 15 unless changed). They show on the kid's devices under "Anytime
chores (optional)" but never count toward unlocking, a routine gate, or the daily request. The kid
taps "I did it", the parents get a push with an Approve button, and once a parent approves, the
chore's minutes go into today's earned time, which adds to both pools like a bonus. Each chore can
be earned once a day; a sent-back one can be asked again. The minutes only matter once chores are
done and a pool has a limit.

## Health check

Silent unless something is red. Every 15 minutes the server (`server/src/health.ts`) checks:

- Check-ins: a kid's iPhone or iPad quiet for 2 days, a PC for 3 days.
- Screen Time permission on each kid iPhone and iPad.
- The never-lock list (Loop, Dexcom): empty on a device of a kid whose "Warn if a device's
  never-lock list is empty" switch is on (kid page, Apps that lock).
- The PC agent: an old agent that doesn't report, test mode, the kid's Windows account being an
  administrator (the lock can't hold), or the account missing.
- The AI grader: no Gemini key, the last call failing, or requests waiting far too long.
- Pushes: the server's Apple key missing or refused, and any phone without a working push token.
- TestFlight build expiry: CI stamps `FCBuildDate` into the app, and each device reports its build.
  Red from 14 days before the 90 days run out.

A new red item gets one push to the parent phones after it shows on two checks in a row. Between
21:30 and 06:30 only never-lock items push; the rest wait for morning. Parents also see red items at
the top of the app. The laptop's morning brief reads the same list:

    curl -s https://family.sugarwatch.net/api/health/status -H "authorization: Bearer $HEALTH_TOKEN"

It answers `{ red: [{ key, title, detail, ... }], line }`, where `line` is one sentence for the brief
("Family Control: all green." when nothing is red). `HEALTH_TOKEN` is a Worker secret that can only
read this. PCs installed before the health check update with option 6 in the installer
(`irm https://family.sugarwatch.net/pc | iex`), which keeps the pairing.

## Build

GitHub Actions builds on macOS. Without Apple credentials it only checks that everything compiles.
With the repository secrets `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`, and `APPLE_TEAM_ID`, it
produces a development-signed `.ipa` for the devices registered on the team.

## Status

- v0: everything runs on the kid's device, and the parent screen is behind a PIN.
- Next: a small server so a parent approves from their own phone.
- TestFlight: waiting for Apple's Family Controls distribution entitlement.

No family data lives in this repository. Names, chores, and schedules are set in the app.
