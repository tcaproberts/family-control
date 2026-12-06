-- Bedtime reminders (e.g. "Brush your teeth", "Take Bo out"): shown at the warning and again at lights out.
ALTER TABLE kids ADD COLUMN reminders TEXT NOT NULL DEFAULT '[]';
