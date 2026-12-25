-- gymcoach-schema: run with :tz, :weight_rate, :calories substituted.
-- Values for this run: America/Toronto, 0 lb/week (maintaining), 2400 kcal.

-- 1. Day boundaries follow the user's midnight, not UTC.
ALTER DATABASE postgres SET timezone TO 'America/Toronto';
SET timezone TO 'America/Toronto';

-- 2. Tables
CREATE TABLE IF NOT EXISTS messages (
  id          bigserial PRIMARY KEY,
  source      text,
  chat_id     bigint,
  kind        text,
  raw_text    text,
  transcript  text,
  status      text NOT NULL DEFAULT 'pending',
  parsed_data jsonb,
  received_at timestamptz DEFAULT now()
);

CREATE TABLE IF NOT EXISTS foods (
  id           bigserial PRIMARY KEY,
  name         text NOT NULL CHECK (name = lower(name)),
  brand        text NOT NULL DEFAULT '',
  serving_size numeric,
  serving_unit text,
  calories     numeric,
  protein_g    numeric,
  carbs_g      numeric,
  fat_g        numeric,
  source_url   text,
  UNIQUE (name, brand, serving_size, serving_unit)
);

CREATE TABLE IF NOT EXISTS food_log (
  id          bigserial PRIMARY KEY,
  food_id     bigint REFERENCES foods(id),
  quantity    numeric,
  calories    numeric,
  protein_g   numeric,
  carbs_g     numeric,
  fat_g       numeric,
  consumed_at timestamptz,
  message_id  bigint REFERENCES messages(id)
);

CREATE TABLE IF NOT EXISTS exercises (
  id             bigserial PRIMARY KEY,
  name           text NOT NULL UNIQUE CHECK (name = lower(name)),
  pattern        text,
  primary_muscle text,
  equipment      text,
  is_compound    boolean
);

CREATE TABLE IF NOT EXISTS workouts (
  id             bigserial PRIMARY KEY,
  session_date   date,
  split          text,
  duration_min   int,
  bodyweight_lbs numeric,
  message_id     bigint REFERENCES messages(id)
);

CREATE TABLE IF NOT EXISTS workout_sets (
  id          bigserial PRIMARY KEY,
  workout_id  bigint REFERENCES workouts(id),
  exercise_id bigint REFERENCES exercises(id),
  set_index   int,
  weight_lbs  numeric,
  reps        int,
  rir         int,
  -- 30.0, not 30: reps/30 on an int is integer division and silently returns weight_lbs.
  e1rm        numeric GENERATED ALWAYS AS (weight_lbs * (1 + reps / 30.0)) STORED
);

CREATE TABLE IF NOT EXISTS supplements (
  id               bigserial PRIMARY KEY,
  name             text NOT NULL CHECK (name = lower(name)),
  brand            text NOT NULL DEFAULT '',
  form             text,
  serving_size     numeric,
  serving_unit     text,
  key_ingredients  jsonb,
  cost_per_serving numeric
);

CREATE TABLE IF NOT EXISTS supplement_log (
  id            bigserial PRIMARY KEY,
  supplement_id bigint REFERENCES supplements(id),
  quantity      numeric,
  taken_at      timestamptz,
  message_id    bigint REFERENCES messages(id)
);

CREATE TABLE IF NOT EXISTS body_metrics (
  id          bigserial PRIMARY KEY,
  weight_lbs  numeric,
  bodyfat_pct numeric,
  waist_in    numeric,
  resting_hr  int,
  recorded_at timestamptz,
  message_id  bigint REFERENCES messages(id)
);

CREATE TABLE IF NOT EXISTS daily_plan (
  id           bigserial PRIMARY KEY,
  time_local   time,
  item_type    text,
  label        text,
  target_ref   text CHECK (target_ref = lower(target_ref)),
  target_value numeric,
  target_unit  text,
  active       boolean NOT NULL DEFAULT true
);

-- Small key/value store: 'owner_chat_id' (the only chat the bot listens to) and the coaches' "already said" flags.
CREATE TABLE IF NOT EXISTS gym_state (
  key        text PRIMARY KEY,
  value      text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- Head-coach plan changes: nothing here touches daily_plan until it is approved.
CREATE TABLE IF NOT EXISTS plan_proposals (
  id         bigserial PRIMARY KEY,
  changes    jsonb NOT NULL,
  status     text NOT NULL DEFAULT 'proposed',   -- proposed | applied | rejected | expired
  created_at timestamptz NOT NULL DEFAULT now(),
  decided_at timestamptz
);

-- Supabase exposes public tables over its API; RLS with no policies keeps them
-- private to the service role / direct connections.
ALTER TABLE messages       ENABLE ROW LEVEL SECURITY;
ALTER TABLE foods          ENABLE ROW LEVEL SECURITY;
ALTER TABLE food_log       ENABLE ROW LEVEL SECURITY;
ALTER TABLE exercises      ENABLE ROW LEVEL SECURITY;
ALTER TABLE workouts       ENABLE ROW LEVEL SECURITY;
ALTER TABLE workout_sets   ENABLE ROW LEVEL SECURITY;
ALTER TABLE supplements    ENABLE ROW LEVEL SECURITY;
ALTER TABLE supplement_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE body_metrics   ENABLE ROW LEVEL SECURITY;
ALTER TABLE daily_plan     ENABLE ROW LEVEL SECURITY;
ALTER TABLE gym_state      ENABLE ROW LEVEL SECURITY;
ALTER TABLE plan_proposals ENABLE ROW LEVEL SECURITY;

-- 3. Goals (idempotent)
INSERT INTO daily_plan (item_type, label, target_value, target_unit)
SELECT 'goal', 'weight_rate', 0, 'lbs/week'
WHERE NOT EXISTS (SELECT 1 FROM daily_plan WHERE item_type='goal' AND label='weight_rate');

INSERT INTO daily_plan (item_type, label, target_value, target_unit)
SELECT 'goal', 'calories', 2400, 'kcal'
WHERE NOT EXISTS (SELECT 1 FROM daily_plan WHERE item_type='goal' AND label='calories');

-- 4. Adherence view: last 30 days including today, in the user's timezone.
--    item_type 'meal' / 'food' -> food_log joined to foods.name = target_ref
--    item_type 'supplement' -> supplement_log joined to supplements.name = target_ref
--    item_type 'workout' / 'exercise' -> a workouts row that day; if target_ref is set,
--                              it must contain a set whose exercises.pattern = target_ref
CREATE OR REPLACE VIEW v_adherence WITH (security_invoker = true) AS
WITH days AS (
  SELECT d::date AS day
  FROM generate_series(
         (now() AT TIME ZONE 'America/Toronto')::date - 29,
         (now() AT TIME ZONE 'America/Toronto')::date,
         interval '1 day') AS d
),
plan AS (
  SELECT * FROM daily_plan WHERE active AND item_type IS DISTINCT FROM 'goal'
),
scored AS (
  SELECT dy.day,
         p.id AS plan_id,
         CASE
           WHEN p.item_type IN ('meal', 'food') THEN EXISTS (
             SELECT 1 FROM food_log fl JOIN foods f ON f.id = fl.food_id
             WHERE f.name = p.target_ref
               AND (fl.consumed_at AT TIME ZONE 'America/Toronto')::date = dy.day)
           WHEN p.item_type = 'supplement' THEN EXISTS (
             SELECT 1 FROM supplement_log sl JOIN supplements s ON s.id = sl.supplement_id
             WHERE s.name = p.target_ref
               AND (sl.taken_at AT TIME ZONE 'America/Toronto')::date = dy.day)
           WHEN p.item_type IN ('workout', 'exercise') THEN EXISTS (
             SELECT 1 FROM workouts w
             WHERE w.session_date = dy.day
               AND (p.target_ref IS NULL OR EXISTS (
                     SELECT 1 FROM workout_sets ws JOIN exercises e ON e.id = ws.exercise_id
                     WHERE ws.workout_id = w.id AND e.pattern = p.target_ref)))
           ELSE false
         END AS is_hit
  FROM days dy CROSS JOIN plan p
)
SELECT dy.day,
       count(s.plan_id)::int                                    AS planned,
       count(*) FILTER (WHERE s.is_hit)::int                    AS hit,
       (count(s.plan_id) - count(*) FILTER (WHERE s.is_hit))::int AS missed,
       round(100.0 * count(*) FILTER (WHERE s.is_hit) / nullif(count(s.plan_id), 0)) AS pct
FROM days dy
LEFT JOIN scored s ON s.day = dy.day
GROUP BY dy.day
ORDER BY dy.day;
