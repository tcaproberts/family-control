# Family Control

A small iPhone and iPad app for one family. Apps a parent picks stay locked each morning until the
day's chores are done and a parent approves. A parent can pause all screens for family time, and
screens lock automatically at bedtime, with a 15-minute warning.

It uses Apple's Screen Time APIs (FamilyControls, ManagedSettings, and DeviceActivity) through
Family Sharing. The app collects no data and shows no ads.

## Layout

- `ios/project.yml`: XcodeGen spec (CI generates the Xcode project)
- `ios/FamilyControl`: the app (kid checklist and parent screen)
- `ios/Shared`: state, shields, and schedules shared with the extensions through an App Group
- `ios/Monitor`: DeviceActivity monitor (bedtime, wind-down warning, and end of a pause)
- `ios/ShieldConfig` and `ios/ShieldAction`: the screen shown on a locked app, and its button

## Build

GitHub Actions builds on macOS. Without Apple credentials it only checks that everything compiles.
With the repository secrets `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`, and `APPLE_TEAM_ID`, it
produces a development-signed `.ipa` for the devices registered on the team.

## Status

- v0: everything runs on the kid's device, and the parent screen is behind a PIN.
- Next: a small server so a parent approves from their own phone.
- TestFlight: waiting for Apple's Family Controls distribution entitlement.

No family data lives in this repository. Names, chores, and schedules are set in the app.
