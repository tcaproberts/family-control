-- Lock In (a pause that starts later), Day Pass, weekend bedtimes, and the +5 minute approval bonus.

-- A pause starts at pause_from (NULL = already started). It ends at pause_until, or never if pause_indefinite.
ALTER TABLE kids ADD COLUMN pause_from TEXT;

-- Day Pass: no chores needed on this date (family time zone). Optionally skips tonight's bedtime too.
ALTER TABLE kids ADD COLUMN day_pass_date TEXT;
ALTER TABLE kids ADD COLUMN day_pass_skip_bedtime INTEGER NOT NULL DEFAULT 0;

-- Weekend bedtime (Friday and Saturday nights). NULL = same as school nights.
ALTER TABLE kids ADD COLUMN weekend_bedtime_start TEXT;
ALTER TABLE kids ADD COLUMN weekend_bedtime_end TEXT;

-- Bonus minutes a parent added today (e.g. "Approve +5 min"). Used once daily time limits exist.
ALTER TABLE days ADD COLUMN bonus_minutes INTEGER NOT NULL DEFAULT 0;
