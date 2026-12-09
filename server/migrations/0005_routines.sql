-- Scheduled routines: Morning, After school, and Evening gates per kid, by day type
-- (school day, weekend, or holiday). Kids with no routines keep the single daily chore gate.

-- One row per kid, slot, and day type. A slot runs from `start` (or `before_bedtime` minutes before
-- that night's bedtime) until `deadline`, or, with no deadline, until the next gate or bedtime.
CREATE TABLE routines (
  kid_id TEXT NOT NULL,
  slot TEXT NOT NULL,                     -- morning | after_school | evening
  day_type TEXT NOT NULL,                 -- school | weekend | holiday
  start TEXT,                             -- HH:MM; NULL when anchored to bedtime
  before_bedtime INTEGER,                 -- minutes before bedtime (evening)
  deadline TEXT,                          -- HH:MM; NULL = open until the next gate or bedtime
  enabled INTEGER NOT NULL DEFAULT 1,
  PRIMARY KEY (kid_id, slot, day_type)
);

-- Chores can belong to a routine slot. slot NULL = the old single daily list.
ALTER TABLE chores ADD COLUMN slot TEXT;
ALTER TABLE chores ADD COLUMN day_types TEXT NOT NULL DEFAULT '["school","weekend","holiday"]';
ALTER TABLE chores ADD COLUMN approval TEXT NOT NULL DEFAULT 'parent';   -- self | photo | parent
ALTER TABLE chores ADD COLUMN carry INTEGER NOT NULL DEFAULT 1;          -- 1 = carries forward, 0 = expires

-- Shared chores (dishes, trash) rotate weekly between kids. Chore i goes to kid_ids[(week + i) % n],
-- so two shared chores land on different kids while there are at least two kids in the rotation.
CREATE TABLE shared_chores (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  slot TEXT NOT NULL,
  day_types TEXT NOT NULL DEFAULT '["school","weekend","holiday"]',
  approval TEXT NOT NULL DEFAULT 'photo',
  carry INTEGER NOT NULL DEFAULT 1,
  kid_ids TEXT NOT NULL,                  -- JSON rotation order
  sort INTEGER NOT NULL DEFAULT 0,
  active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL
);

-- A parent's one-day swap of who has a shared chore.
CREATE TABLE shared_swaps (
  date TEXT NOT NULL,
  shared_id TEXT NOT NULL,
  kid_id TEXT NOT NULL,
  PRIMARY KEY (date, shared_id)
);

-- Day type: parent override, then a no-school date from the calendar, then weekend, then school day.
CREATE TABLE day_overrides (
  date TEXT PRIMARY KEY,
  day_type TEXT NOT NULL
);
CREATE TABLE no_school_dates (
  date TEXT PRIMARY KEY,
  title TEXT
);

-- What happened at each gate each day.
CREATE TABLE gates (
  kid_id TEXT NOT NULL,
  date TEXT NOT NULL,
  slot TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open',    -- open | pending | cleared | missed | skipped
  carried_in TEXT NOT NULL DEFAULT '[]',  -- JSON chore keys carried from an earlier gate today
  late TEXT NOT NULL DEFAULT '[]',        -- JSON chore keys that cost the late penalty once done
  decided_by TEXT,
  closed_at TEXT,
  PRIMARY KEY (kid_id, date, slot)
);

-- Each routine chore's outcome for the day (the daily report).
CREATE TABLE chore_log (
  kid_id TEXT NOT NULL,
  date TEXT NOT NULL,
  chore_key TEXT NOT NULL,                -- chore id, or s:<shared id>
  title TEXT NOT NULL,
  slot TEXT NOT NULL,                     -- the gate it was finally done (or missed) at
  status TEXT NOT NULL,                   -- done | missed
  late INTEGER NOT NULL DEFAULT 0,
  penalty INTEGER NOT NULL DEFAULT 0,     -- minutes of earned time lost
  at TEXT NOT NULL,
  PRIMARY KEY (kid_id, date, chore_key)
);

-- Earned time lost today. Applied once earned time exists; it never goes below zero.
ALTER TABLE days ADD COLUMN penalty_minutes INTEGER NOT NULL DEFAULT 0;
-- Which gate a request was for (NULL = the old daily list).
ALTER TABLE submissions ADD COLUMN slot TEXT;
-- Per-kid penalty amounts. NULL = the family setting.
ALTER TABLE kids ADD COLUMN penalty_late INTEGER;
ALTER TABLE kids ADD COLUMN penalty_missed INTEGER;
