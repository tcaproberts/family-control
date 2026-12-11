-- Settings → Chore list: start the family's standard chores list with every chore already in use
-- (each kid's chores, shared chores, and the chore chart's rows), keeping what's there. From here on
-- the server adds each chore name as it's added or renamed (rememberChores in index.ts).
-- Names that differ only in case are merged when the list is read.
INSERT INTO settings (k, v)
SELECT 'standardChores', json_group_array(title) FROM (
  SELECT trim(value) AS title FROM settings, json_each(settings.v) WHERE settings.k = 'standardChores'
  UNION SELECT trim(title) FROM chores WHERE active = 1 AND kid_id IN (SELECT id FROM kids)
  UNION SELECT trim(title) FROM shared_chores WHERE active = 1
  UNION SELECT trim(json_extract(value, '$.title')) FROM settings, json_each(settings.v) WHERE settings.k = 'choreRows'
  ORDER BY 1 COLLATE NOCASE
) WHERE title <> ''
ON CONFLICT(k) DO UPDATE SET v = excluded.v;
