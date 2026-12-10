-- Health check: each device reports what the server can't see for itself, and the server remembers
-- push results and which red items it already told the parents about.

-- What a device last reported (POST /api/kid/health). platform = ios | windows.
ALTER TABLE devices ADD COLUMN platform TEXT;
ALTER TABLE devices ADD COLUMN report TEXT;            -- JSON, see health.ts DeviceReport
ALTER TABLE devices ADD COLUMN report_at TEXT;
-- Apple's answer to the last push sent to this device.
ALTER TABLE devices ADD COLUMN push_ok_at TEXT;
ALTER TABLE devices ADD COLUMN push_error TEXT;        -- e.g. "410 Unregistered"
ALTER TABLE devices ADD COLUMN push_error_at TEXT;

-- 1 = warn when one of this kid's iPhones or iPads has nothing on its never-lock list (Loop, Dexcom).
ALTER TABLE kids ADD COLUMN never_lock_check INTEGER NOT NULL DEFAULT 0;

-- Small server-side facts the health check keeps: AI grader results, and the red items already pushed.
CREATE TABLE health_state (
  k TEXT PRIMARY KEY,
  v TEXT NOT NULL,                                     -- JSON
  at TEXT NOT NULL
);
