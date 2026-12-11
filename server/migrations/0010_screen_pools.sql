-- Standard screen time in two pools per kid (server/src/pools.ts):
--   phone   = the iPhone: kids.daily_minutes, as before.
--   screens = the iPad and Windows PC together: kids.screens_minutes. 0 = no limit.
ALTER TABLE kids ADD COLUMN screens_minutes INTEGER NOT NULL DEFAULT 60;

-- Minutes a parent added to one pool today. days.bonus_minutes (approval bonuses) adds to both.
ALTER TABLE days ADD COLUMN phone_extra INTEGER NOT NULL DEFAULT 0;
ALTER TABLE days ADD COLUMN screens_extra INTEGER NOT NULL DEFAULT 0;

-- What each kid device last reported using today. kind = phone | tablet | pc.
CREATE TABLE device_usage (
  token_hash TEXT NOT NULL,
  kid_id TEXT NOT NULL,
  date TEXT NOT NULL,
  kind TEXT NOT NULL,
  minutes INTEGER NOT NULL,
  at TEXT NOT NULL,
  PRIMARY KEY (token_hash, date)
);
CREATE INDEX device_usage_kid ON device_usage(kid_id, date);
