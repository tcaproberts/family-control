-- Family Control server schema.
CREATE TABLE kids (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  bedtime_start TEXT NOT NULL DEFAULT '20:30',
  bedtime_end TEXT NOT NULL DEFAULT '06:30',
  pause_until TEXT,                       -- ISO time; NULL = not paused for a set time
  pause_indefinite INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);

CREATE TABLE chores (
  id TEXT PRIMARY KEY,
  kid_id TEXT NOT NULL REFERENCES kids(id),
  title TEXT NOT NULL,
  needs_photo INTEGER NOT NULL DEFAULT 0,
  sort INTEGER NOT NULL DEFAULT 0,
  active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL
);

-- One row per kid per local day: whether apps are unlocked today.
CREATE TABLE days (
  kid_id TEXT NOT NULL,
  date TEXT NOT NULL,                     -- YYYY-MM-DD in the family's time zone
  approved INTEGER NOT NULL DEFAULT 0,
  decided_by TEXT,                        -- parent name or 'AI'
  decided_at TEXT,
  PRIMARY KEY (kid_id, date)
);

CREATE TABLE submissions (
  id TEXT PRIMARY KEY,
  kid_id TEXT NOT NULL,
  date TEXT NOT NULL,
  items TEXT NOT NULL,                    -- JSON [{choreId, title, photoKey?}]
  status TEXT NOT NULL DEFAULT 'pending', -- pending | approved | sent_back
  note TEXT,                              -- reason shown to the kid
  decided_by TEXT,
  decided_at TEXT,
  ai_checked INTEGER NOT NULL DEFAULT 0,
  ai_result TEXT,                         -- JSON per photo
  created_at TEXT NOT NULL
);
CREATE INDEX submissions_pending ON submissions(status, created_at);

CREATE TABLE photos (
  key TEXT PRIMARY KEY,
  kid_id TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX photos_sha ON photos(kid_id, sha256);

CREATE TABLE devices (
  token_hash TEXT PRIMARY KEY,
  role TEXT NOT NULL,                     -- parent | kid
  name TEXT NOT NULL,
  kid_id TEXT,
  apns_token TEXT,
  apns_env TEXT,                          -- sandbox | production
  created_at TEXT NOT NULL,
  last_seen TEXT
);

CREATE TABLE pair_codes (
  code_hash TEXT PRIMARY KEY,
  role TEXT NOT NULL,
  name TEXT NOT NULL,
  kid_id TEXT,
  expires_at TEXT NOT NULL
);

CREATE TABLE settings (
  k TEXT PRIMARY KEY,
  v TEXT NOT NULL
);
INSERT INTO settings (k, v) VALUES
  ('photoProof', 'false'),
  ('aiMode', '"off"'),
  ('aiWaitMinutes', '15');
