-- Anytime chores: optional extra chores a parent adds per kid, each worth its own minutes of screen
-- time. They never count toward unlocking or a routine gate. The kid taps "I did it", a parent
-- approves, and the chore's minutes go into today's earned time (both pools, like a bonus).

CREATE TABLE anytime_chores (
  id TEXT PRIMARY KEY,
  kid_id TEXT NOT NULL REFERENCES kids(id),
  title TEXT NOT NULL,
  minutes INTEGER NOT NULL DEFAULT 15,   -- screen time earned once a parent approves (1 to 60)
  sort INTEGER NOT NULL DEFAULT 0,
  active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL
);

-- A kid's "I did it" on an anytime chore. Once a day per chore, unless a parent sent it back.
CREATE TABLE anytime_done (
  id TEXT PRIMARY KEY,
  kid_id TEXT NOT NULL,
  chore_id TEXT NOT NULL,
  date TEXT NOT NULL,                     -- YYYY-MM-DD in the family's time zone
  title TEXT NOT NULL,
  minutes INTEGER NOT NULL,               -- what it was worth when the kid asked
  status TEXT NOT NULL DEFAULT 'pending', -- pending | approved | sent_back
  note TEXT,
  decided_by TEXT,
  decided_at TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX anytime_done_kid ON anytime_done(kid_id, date);
CREATE INDEX anytime_done_pending ON anytime_done(status, created_at);

-- Minutes earned today from approved anytime chores. Counts in both pools (pools.ts).
ALTER TABLE days ADD COLUMN earned_minutes INTEGER NOT NULL DEFAULT 0;
