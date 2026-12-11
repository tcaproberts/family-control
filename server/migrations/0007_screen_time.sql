-- Standard screen time: once a kid's chores are done, the apps that lock stay open for this many
-- minutes a day (counted on the kid's iPhone or iPad), then lock until the next morning.
-- 0 = no daily limit. Today's allowance = daily_minutes + days.bonus_minutes - days.penalty_minutes.
ALTER TABLE kids ADD COLUMN daily_minutes INTEGER NOT NULL DEFAULT 60;

-- What a kid's device last reported using today (the most any of their devices reported).
ALTER TABLE days ADD COLUMN used_minutes INTEGER;
ALTER TABLE days ADD COLUMN used_at TEXT;
