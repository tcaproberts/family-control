-- Which apps lock on each kid's devices, set from a parent phone.
-- apps_block / apps_allow hold a FamilyActivitySelection (opaque Apple tokens) as base64 JSON.
ALTER TABLE kids ADD COLUMN lock_mode TEXT NOT NULL DEFAULT 'blockChosen'; -- blockChosen | allowOnlyChosen
ALTER TABLE kids ADD COLUMN apps_block TEXT;
ALTER TABLE kids ADD COLUMN apps_allow TEXT;
ALTER TABLE kids ADD COLUMN apps_updated_by TEXT;
ALTER TABLE kids ADD COLUMN apps_updated_at TEXT;
-- Counts the kid's device reports for apps picked on the device itself (JSON), and a counter a
-- parent bumps to clear those on-device picks.
ALTER TABLE kids ADD COLUMN device_apps TEXT;
ALTER TABLE kids ADD COLUMN device_clear_seq INTEGER NOT NULL DEFAULT 0;
