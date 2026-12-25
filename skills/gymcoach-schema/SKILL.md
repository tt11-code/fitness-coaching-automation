---
name: gymcoach-schema
description: Set up the gym-coach Postgres schema (10 tables, goal rows, v_adherence view) in the user's connected Supabase database, after asking timezone, weight goal and calorie target.
---

# gymcoach-schema

## 1. Ask first, then stop
Ask exactly three things and wait for answers before touching the database:
1. Timezone (IANA name; offer the device's detected zone as the default).
2. Cutting, maintaining or bulking, and lbs per week (maintaining = 0; cutting is stored as a negative number, bulking as positive).
3. Daily calorie target, if any (if none, skip the calories goal row).

## 2. Find the database
Use the Supabase connector: `list_projects`, then `list_tables` on `public`. If tables with these
names already exist, show the user what is there and ask before changing anything.

## 3. Apply `sql/01_schema.sql` as one migration
Substitute the timezone (in `ALTER DATABASE`, `SET timezone` and every `AT TIME ZONE` in the view),
the lbs/week value and the calorie value. Everything uses IF NOT EXISTS / CREATE OR REPLACE, so
re-runs are safe.

Key rule: `e1rm numeric GENERATED ALWAYS AS (weight_lbs * (1 + reps / 30.0)) STORED` - 30.0, not 30.

## 4. Verify and show
Confirm: database TimeZone setting, all 10 tables exist, the goal rows, `v_adherence` returns 30
rows, and the `workout_sets` column list including the e1rm generation expression (must show
`/ 30.0`). Sanity check: 225 lb x 5 reps -> 262.5, not 225. Show the user the `workout_sets`
definition at the end.

## Conventions for anything that writes data later
- Lower-case every foods.name, supplements.name, exercises.name and daily_plan.target_ref.
- daily_plan item_type values the view understands: 'meal' (or 'food'), 'supplement', 'workout'/'exercise', and 'goal'.
