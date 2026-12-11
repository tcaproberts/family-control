-- A "done right" reference photo per chore, and weekday picks.
-- weekdays: JSON list of 0-6 (0 = Sunday); NULL = every day. Works alongside day_types:
-- a chore shows on a day only when both its day type and its weekday match.
-- ref_photo: a KV key ("ref-....jpg") a parent took or picked; kept with no expiry.
-- show_ref: 1 = the kid can see the reference photo.
ALTER TABLE chores ADD COLUMN weekdays TEXT;
ALTER TABLE chores ADD COLUMN ref_photo TEXT;
ALTER TABLE chores ADD COLUMN show_ref INTEGER NOT NULL DEFAULT 0;
ALTER TABLE shared_chores ADD COLUMN weekdays TEXT;
