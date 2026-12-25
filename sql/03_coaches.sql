-- The three coaches. Every number in every message is computed here; the LLM only picks and explains.
-- p_dry = true previews a message without marking it as sent. p_today lets tests pick the day.

CREATE OR REPLACE FUNCTION gym_day(t timestamptz DEFAULT now())
RETURNS date LANGUAGE sql STABLE AS $$ SELECT (t AT TIME ZONE 'America/Toronto')::date $$;

CREATE OR REPLACE FUNCTION gym_owner_chat()
RETURNS bigint LANGUAGE sql STABLE AS $$ SELECT value::bigint FROM gym_state WHERE key = 'owner_chat_id' $$;

-- True only the first time this value is said under this key.
CREATE OR REPLACE FUNCTION gym_say_once(p_key text, p_value text, p_dry boolean)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  IF p_dry THEN RETURN true; END IF;
  IF EXISTS (SELECT 1 FROM gym_state WHERE key = p_key AND value = p_value) THEN RETURN false; END IF;
  INSERT INTO gym_state (key, value) VALUES (p_key, p_value)
  ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = now();
  RETURN true;
END $$;

-- Least-squares bodyweight trend, latest weigh-in per day. NULL per_week below 5 weigh-in days.
CREATE OR REPLACE FUNCTION gym_weight_trend(p_today date, p_days int, OUT points int, OUT per_week numeric)
LANGUAGE sql STABLE AS $$
  SELECT count(*)::int,
         CASE WHEN count(*) >= 5 THEN round((regr_slope(w, d - date '2000-01-01') * 7)::numeric, 2) END
  FROM (SELECT DISTINCT ON (gym_day(recorded_at)) gym_day(recorded_at) AS d, weight_lbs AS w
          FROM body_metrics
         WHERE weight_lbs IS NOT NULL AND gym_day(recorded_at) BETWEEN p_today - p_days + 1 AND p_today
         ORDER BY gym_day(recorded_at), recorded_at DESC, id DESC) x;
$$;

-- ---------------------------------------------------------------- Nutrition coach, nightly
CREATE OR REPLACE FUNCTION gym_nutrition_message(p_dry boolean DEFAULT false, p_today date DEFAULT gym_day())
RETURNS TABLE(out_chat_id bigint, out_message text)
LANGUAGE plpgsql AS $$
DECLARE
  v_chat bigint := gym_owner_chat();
  v_goal_rate numeric; v_goal_kcal numeric; v_bw numeric; v_floor numeric;
  v_t record; v_y record; v_s record; v_food record;
  v_diff numeric; v_missed text[]; v_step numeric; v_short numeric;
  v_msg text; v_gap text; v_change text;
BEGIN
  IF v_chat IS NULL AND NOT p_dry THEN RETURN; END IF;
  SELECT target_value INTO v_goal_rate FROM daily_plan WHERE active AND item_type = 'goal' AND label = 'weight_rate' LIMIT 1;
  SELECT target_value INTO v_goal_kcal FROM daily_plan WHERE active AND item_type = 'goal' AND label = 'calories' LIMIT 1;
  SELECT weight_lbs INTO v_bw FROM body_metrics
   WHERE weight_lbs IS NOT NULL AND gym_day(recorded_at) <= p_today ORDER BY recorded_at DESC, id DESC LIMIT 1;
  v_floor := 0.8 * v_bw;

  -- Seven whole days, ending yesterday. Days with no food rows are "not covered", never "under".
  WITH d AS (
    SELECT g::date AS day, sum(fl.calories) AS kcal, sum(fl.protein_g) AS p, count(fl.id) AS n
      FROM generate_series(p_today - 7, p_today - 1, interval '1 day') g
      LEFT JOIN food_log fl ON gym_day(fl.consumed_at) = g::date
     GROUP BY 1)
  SELECT count(*) FILTER (WHERE n > 0) AS logged,
         avg(kcal) FILTER (WHERE n > 0) AS kcal,
         count(*) FILTER (WHERE n > 0 AND p < v_floor) AS under,
         string_agg(to_char(day, 'Dy'), ', ' ORDER BY day) FILTER (WHERE n > 0 AND p < v_floor) AS under_days,
         avg(v_floor - p) FILTER (WHERE n > 0 AND p < v_floor) AS short,
         string_agg(to_char(day, 'Dy'), ', ' ORDER BY day) FILTER (WHERE n = 0) AS blank_days
    INTO v_s FROM d;

  IF v_s.logged < 4 THEN
    IF gym_say_once('nutrition.low_data', 'said', p_dry) THEN
      RETURN QUERY SELECT v_chat, format('Nutrition: food is logged on %s of the last 7 days. I need 4 before I can advise, so I''ll stay quiet until then.', v_s.logged);
    END IF;
    RETURN;
  END IF;
  IF NOT p_dry THEN DELETE FROM gym_state WHERE key = 'nutrition.low_data'; END IF;

  SELECT count(*) AS n, sum(calories) AS kcal, sum(protein_g) AS p, sum(carbs_g) AS c, sum(fat_g) AS f
    INTO v_y FROM food_log WHERE gym_day(consumed_at) = p_today - 1;
  v_msg := CASE WHEN v_y.n = 0 THEN 'Yesterday: nothing logged.'
                ELSE format('Yesterday: %s cal / %s P / %s C / %s F.', round(v_y.kcal), round(v_y.p), round(v_y.c), round(v_y.f)) END;

  SELECT * INTO v_t FROM gym_weight_trend(p_today, 14);
  v_diff := v_t.per_week - v_goal_rate;
  v_msg := v_msg || E'\n' || CASE
    WHEN v_t.per_week IS NULL THEN format('Weight trend: skipped, %s of the 5 weigh-ins I need in 14 days.', v_t.points)
    WHEN v_diff IS NULL THEN format('Weight trend: %s lb/week, no goal set.', v_t.per_week)
    ELSE format('Weight trend: %s lb/week against a goal of %s, %s.', v_t.per_week, v_goal_rate,
                CASE WHEN v_diff > 0.3 THEN 'above target' WHEN v_diff < -0.3 THEN 'below target' ELSE 'on target' END) END;
  IF v_s.blank_days IS NOT NULL THEN
    v_msg := v_msg || format(E'\nNot covered (no food logged): %s.', v_s.blank_days);
  END IF;

  SELECT array_agg(coalesce(p.label, p.target_ref) ORDER BY p.time_local, p.id) INTO v_missed
    FROM daily_plan p
   WHERE p.active AND p.item_type = 'meal' AND p.target_ref IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM food_log fl JOIN foods f ON f.id = fl.food_id
                      WHERE f.name = p.target_ref AND gym_day(fl.consumed_at) = p_today - 1);
  IF v_missed IS NOT NULL THEN
    v_msg := v_msg || format(E'\nPlanned but not logged yesterday: %s.', array_to_string(v_missed, ', '));
  END IF;

  -- One gap, in fixed priority: protein floor, missed meals, calories.
  IF v_s.under > 0 THEN
    v_gap := format('protein under %s g on %s of 7 days (%s)', round(v_floor), v_s.under, v_s.under_days);
    IF v_y.n > 0 AND v_y.p >= v_floor THEN
      v_change := 'no change. Yesterday already cleared the protein floor.';
    ELSE
      v_short := greatest(5, ceil(v_s.short / 5) * 5);
      SELECT f.name, f.serving_unit, v_short / f.protein_g * f.serving_size AS amount INTO v_food
        FROM food_log fl JOIN foods f ON f.id = fl.food_id
       WHERE gym_day(fl.consumed_at) > p_today - 30 AND f.protein_g > 0 AND f.calories > 0
         AND f.protein_g * 4 / f.calories >= 0.4
       ORDER BY f.protein_g / f.calories DESC, f.id LIMIT 1;
      v_change := format('eat %s g more protein', v_short) || coalesce(', about ' ||
        CASE WHEN v_food.serving_unit IN ('g', 'ml') THEN round(v_food.amount / 5) * 5 ELSE round(v_food.amount, 1) END
        || ' ' || v_food.serving_unit || ' of ' || v_food.name, '') || '.';
    END IF;
  ELSIF v_missed IS NOT NULL THEN
    v_gap := format('%s planned meal(s) missed yesterday', cardinality(v_missed));
    v_change := format('eat your planned %s.', v_missed[1]);
  ELSE
    v_gap := CASE WHEN v_goal_kcal IS NULL THEN format('none. Averaging %s cal, no calorie goal set', round(v_s.kcal))
                  ELSE format('calories averaging %s against a goal of %s', round(v_s.kcal), v_goal_kcal) END;
    -- A known weight trend decides the direction; without one, steer to the calorie goal. 1 lb/week is about 500 kcal/day.
    v_step := CASE WHEN v_diff IS NOT NULL THEN CASE WHEN abs(v_diff) > 0.3 THEN -v_diff * 500 ELSE 0 END
                   WHEN abs(v_goal_kcal - v_s.kcal) > 100 THEN v_goal_kcal - v_s.kcal ELSE 0 END;
    v_step := round(greatest(-200, least(200, coalesce(v_step, 0))) / 50) * 50;
    v_change := CASE WHEN v_step > 0 THEN format('eat about %s kcal more than your recent average.', v_step)
                     WHEN v_step < 0 THEN format('eat about %s kcal less than your recent average.', -v_step)
                     ELSE 'no change.' END;
  END IF;
  RETURN QUERY SELECT v_chat, v_msg || format(E'\n\nBiggest gap: %s.\nTomorrow: %s', v_gap, v_change);
END $$;

-- ---------------------------------------------------------------- Training coach, nightly
-- "3 x 8 at 230 lb", "8, 8, 6 at 230 lb" or "225 lb x 8, 205 lb x 10". Bodyweight lifts show BW+added.
CREATE OR REPLACE FUNCTION gym_sets_text(p_loads numeric[], p_reps int[], p_bw numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  WITH s AS (
    SELECT o, r, CASE WHEN p_bw IS NULL THEN trim_scale(l) || ' lb'
                      WHEN round((l - p_bw) / 2.5) = 0 THEN 'bodyweight'
                      WHEN l > p_bw THEN 'BW+' || trim_scale(round((l - p_bw) / 2.5) * 2.5) || ' lb'
                      ELSE 'BW with ' || trim_scale(round((p_bw - l) / 2.5) * 2.5) || ' lb assistance' END AS lt
      FROM unnest(p_loads, p_reps) WITH ORDINALITY u(l, r, o))
  SELECT CASE WHEN count(DISTINCT lt) > 1 THEN string_agg(lt || ' x ' || r, ', ' ORDER BY o)
              WHEN count(DISTINCT r) > 1 THEN string_agg(r::text, ', ' ORDER BY o) || ' at ' || min(lt)
              ELSE count(*) || ' x ' || min(r) || ' at ' || min(lt) END FROM s;
$$;

CREATE OR REPLACE FUNCTION gym_training_message(p_dry boolean DEFAULT false, p_today date DEFAULT gym_day())
RETURNS TABLE(out_chat_id bigint, out_message text)
LANGUAGE plpgsql AS $$
DECLARE
  v_chat bigint := gym_owner_chat();
  v_last date; v_dates int; v_median numeric; v_bw numeric; v_bwt record; r record; v_s record;
  v_key text; v_deload date; v_from date; v_pct numeric; v_ex record; v_rir int; v_prev numeric;
  v_loads numeric[]; v_reps int[]; v_isbw numeric; v_inc numeric; v_why text; v_name text;
  v_lines text[] := '{}'; v_ignored text[] := '{}';
BEGIN
  IF v_chat IS NULL AND NOT p_dry THEN RETURN; END IF;
  SELECT max(session_date) INTO v_last FROM workouts WHERE session_date <= p_today;

  -- Nudge instead of coaching when the current gap is longer than usual; once per gap.
  SELECT count(*), percentile_cont(0.5) WITHIN GROUP (ORDER BY gap) INTO v_dates, v_median
    FROM (SELECT session_date - lag(session_date) OVER (ORDER BY session_date) AS gap
            FROM (SELECT DISTINCT session_date FROM workouts WHERE session_date BETWEEN p_today - 27 AND p_today) d) g;
  IF v_last IS NOT NULL AND (v_dates = 0 OR p_today - v_last > v_median) THEN
    IF gym_say_once('training.nudged', v_last::text, p_dry) THEN
      RETURN QUERY SELECT v_chat, format('No workout for %s days. Last one, %s: %s.', p_today - v_last, to_char(v_last, 'Dy Mon DD'),
        coalesce((SELECT string_agg(DISTINCT e.name, ', ') FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id
                    JOIN exercises e ON e.id = ws.exercise_id WHERE w.session_date = v_last), 'no sets logged'));
    END IF;
    RETURN;
  END IF;

  SELECT weight_lbs INTO v_bw FROM body_metrics
   WHERE weight_lbs IS NOT NULL AND gym_day(recorded_at) <= p_today ORDER BY recorded_at DESC, id DESC LIMIT 1;
  SELECT * INTO v_bwt FROM gym_weight_trend(p_today, 28);

  FOR r IN
    SELECT e.pattern, max(w.session_date) AS last_day
      FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
     WHERE ws.e1rm IS NOT NULL AND w.session_date BETWEEN p_today - 27 AND p_today
     GROUP BY e.pattern ORDER BY 2 DESC, 1
  LOOP
    v_name := initcap(replace(r.pattern, '_', ' '));
    v_key := 'training.deload.' || r.pattern;
    -- After a 10% drop, judge only the sessions since. Otherwise the lighter sets read as a further fall.
    SELECT value::date INTO v_deload FROM gym_state WHERE key = v_key AND value::date BETWEEN p_today - 27 AND p_today;
    v_from := coalesce(v_deload + 1, p_today - 27);

    SELECT count(*) AS n, regr_slope(m, d - date '2000-01-01')::numeric AS slope, avg(m) AS mean INTO v_s
      FROM (SELECT w.session_date AS d, max(ws.e1rm) AS m
              FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
             WHERE e.pattern = r.pattern AND ws.e1rm IS NOT NULL AND w.session_date BETWEEN v_from AND p_today
             GROUP BY 1) x;
    IF v_deload IS NULL AND v_s.n < 3 THEN v_ignored := v_ignored || lower(v_name); CONTINUE; END IF;

    -- Carry forward the top movement of the latest session.
    SELECT e.id, e.name, max(ws.e1rm) AS best INTO v_ex
      FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
     WHERE e.pattern = r.pattern AND w.session_date = r.last_day AND ws.e1rm IS NOT NULL
     GROUP BY e.id, e.name ORDER BY 3 DESC, 1 LIMIT 1;
    SELECT array_agg(ws.weight_lbs ORDER BY ws.set_index), array_agg(ws.reps ORDER BY ws.set_index),
           (array_agg(ws.rir ORDER BY ws.set_index DESC))[1]
      INTO v_loads, v_reps, v_rir
      FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id
     WHERE ws.exercise_id = v_ex.id AND w.session_date = r.last_day AND ws.e1rm IS NOT NULL;
    SELECT max(ws.e1rm) INTO v_prev FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id
     WHERE ws.exercise_id = v_ex.id AND w.session_date BETWEEN r.last_day - 7 AND r.last_day - 1;
    v_isbw := CASE WHEN gym_is_bodyweight(v_ex.name) THEN v_bw END;
    v_pct := v_s.slope * 7 / v_s.mean * 100;

    IF v_deload IS NOT NULL AND v_s.n < 3 THEN
      IF v_s.n = 0 THEN
        v_loads := ARRAY(SELECT round(l * 0.9 / 2.5) * 2.5 FROM unnest(v_loads) WITH ORDINALITY u(l, o) ORDER BY o);
        v_why := 'load down 10% for two sessions';
      ELSIF v_s.n = 1 THEN v_why := 'second session at the reduced load';
      ELSE
        v_reps := ARRAY(SELECT x + 1 FROM unnest(v_reps) WITH ORDINALITY u(x, o) ORDER BY o);
        v_why := 'reduced load done, add one rep';
      END IF;
    ELSIF v_s.slope <= 0 AND v_bwt.per_week < -0.3 THEN
      v_lines := v_lines || format('%s - %s: stalled while bodyweight falls %s lb/week. That is a food problem, so no training change.',
                                   v_name, v_ex.name, -v_bwt.per_week);
      CONTINUE;
    ELSIF v_pct < -2 THEN
      v_loads := ARRAY(SELECT round(l * 0.9 / 2.5) * 2.5 FROM unnest(v_loads) WITH ORDINALITY u(l, o) ORDER BY o);
      v_why := format('falling %s%% a week, load down 10%% for two sessions', round(-v_pct, 1));
      IF NOT p_dry THEN PERFORM gym_say_once(v_key, p_today::text, false); END IF;
    ELSIF v_s.slope <= 0 THEN
      v_reps := ARRAY(SELECT x + 1 FROM unnest(v_reps) WITH ORDINALITY u(x, o) ORDER BY o);
      v_why := 'stalled, hold the load and add one rep';
    ELSIF v_rir >= 2 THEN
      v_inc := CASE WHEN r.pattern = 'isolation' THEN 2.5 ELSE 5 END;
      v_loads := ARRAY(SELECT l + v_inc FROM unnest(v_loads) WITH ORDINALITY u(l, o) ORDER BY o);
      v_why := format('rising, add %s lb', v_inc);
    ELSE
      v_why := 'rising, repeat last session';
    END IF;
    v_lines := v_lines || format('%s - %s: %s (%s; e1RM %s%s%s)', v_name, v_ex.name, gym_sets_text(v_loads, v_reps, v_isbw), v_why,
      round(v_ex.best),
      CASE WHEN v_prev IS NULL THEN '' ELSE format(', %s on the week before', to_char(round(v_ex.best - v_prev), 'FMSG9990')) END,
      CASE WHEN v_rir IS NULL THEN '' ELSE format(', RIR %s', v_rir) END);
  END LOOP;

  IF cardinality(v_lines) = 0 THEN
    IF gym_say_once('training.low_data', 'said', p_dry) THEN
      RETURN QUERY SELECT v_chat, 'Training: no movement pattern has 3 sessions in the last 28 days yet, so I''ll stay quiet until one does.'::text;
    END IF;
    RETURN;
  END IF;
  IF NOT p_dry THEN DELETE FROM gym_state WHERE key = 'training.low_data'; END IF;
  RETURN QUERY SELECT v_chat, array_to_string(v_lines, E'\n') || CASE WHEN cardinality(v_ignored) > 0
    THEN E'\n\nIgnored (under 3 sessions in 28 days): ' || array_to_string(v_ignored, ', ') || '.' ELSE '' END;
END $$;

-- ---------------------------------------------------------------- Head coach, Sundays
-- Links between training and food/supplements that the numbers support. Each "read" is the SQL that was
-- actually executed plus its result, so the message can never show a query that did not produce the number.
CREATE OR REPLACE FUNCTION gym_head_links(p_today date DEFAULT gym_day())
RETURNS TABLE(link_id text, statement text, reads jsonb)
LANGUAGE plpgsql STABLE AS $$
DECLARE
  p record; d record; q_slope text; q_drv text; q1 text; q2 text;
  v_slope numeric; v_now numeric; v_before numeric;
  a date := p_today - 89; m date := p_today - 27;   -- window start, start of the last 28 days
BEGIN
  FOR p IN
    SELECT e.pattern FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
     WHERE ws.e1rm IS NOT NULL AND w.session_date BETWEEN a AND p_today
     GROUP BY 1 HAVING count(DISTINCT w.session_date) >= 10
                   AND count(DISTINCT w.session_date) FILTER (WHERE w.session_date >= m) >= 3 ORDER BY 1
  LOOP
    q_slope := format($q$SELECT round((regr_slope(best, day - date '2000-01-01') * 7)::numeric, 2)
FROM (SELECT w.session_date AS day, max(ws.e1rm) AS best
      FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
      WHERE e.pattern = %L AND w.session_date BETWEEN %L AND %L GROUP BY 1) s$q$, p.pattern, m, p_today);
    EXECUTE q_slope INTO v_slope;
    CONTINUE WHEN v_slope IS NULL;

    FOR d IN
      WITH food AS (SELECT DISTINCT gym_day(consumed_at) AS day FROM food_log WHERE gym_day(consumed_at) BETWEEN a AND p_today),
           ok AS (SELECT count(*) >= 10 AND count(*) FILTER (WHERE day >= m) >= 4 AND count(*) FILTER (WHERE day < m) >= 4 AS yes FROM food)
      SELECT 'protein' AS key, 'protein' AS label, 'g per lb of bodyweight a day' AS unit,
             $q$SELECT round(avg(protein) / (SELECT weight_lbs FROM body_metrics WHERE weight_lbs IS NOT NULL ORDER BY recorded_at DESC, id DESC LIMIT 1), 2)
FROM (SELECT gym_day(consumed_at) AS day, sum(protein_g) AS protein FROM food_log
      WHERE gym_day(consumed_at) BETWEEN %1$L AND %2$L GROUP BY 1) s$q$ AS q FROM ok WHERE yes
      UNION ALL
      SELECT 'calories', 'calories', 'kcal a day',
             $q$SELECT round(avg(kcal)) FROM (SELECT gym_day(consumed_at) AS day, sum(calories) AS kcal FROM food_log
      WHERE gym_day(consumed_at) BETWEEN %1$L AND %2$L GROUP BY 1) s$q$ FROM ok WHERE yes
      UNION ALL
      SELECT 'supplement:' || s.name, s.name, 'days a week',
             replace($q$SELECT round(7.0 * count(DISTINCT gym_day(sl.taken_at)) / (%2$L::date - %1$L::date + 1), 1)
FROM supplement_log sl JOIN supplements s ON s.id = sl.supplement_id
WHERE s.name = @name@ AND gym_day(sl.taken_at) BETWEEN %1$L AND %2$L$q$, '@name@', replace(quote_literal(s.name), '%', '%%'))
        FROM supplement_log sl JOIN supplements s ON s.id = sl.supplement_id
       WHERE gym_day(sl.taken_at) BETWEEN a AND p_today
       GROUP BY s.name HAVING count(DISTINCT gym_day(sl.taken_at)) >= 10
    LOOP
      q1 := format(d.q, m, p_today); q2 := format(d.q, a, m - 1);
      EXECUTE q1 INTO v_now; EXECUTE q2 INTO v_before;
      CONTINUE WHEN v_now IS NULL OR v_before IS NULL;
      IF (v_slope <= 0 AND (v_now < v_before * 0.95 OR (d.key = 'protein' AND v_now < 0.8)))
         OR (v_slope > 0 AND v_now > v_before * 1.05) THEN
        link_id := p.pattern || '/' || d.key;
        statement := format('%s e1RM %s at %s lb/week from %s to %s. Over the same dates %s averaged %s %s, against %s from %s to %s.',
          initcap(replace(p.pattern, '_', ' ')), CASE WHEN v_slope <= 0 THEN 'stalled' ELSE 'rose' END, v_slope,
          to_char(m, 'Mon DD'), to_char(p_today, 'Mon DD'), d.label, v_now, d.unit, v_before, to_char(a, 'Mon DD'), to_char(m - 1, 'Mon DD'));
        reads := jsonb_build_array(
          jsonb_build_object('title', format('%s e1RM trend, lb/week, last 28 days', replace(p.pattern, '_', ' ')), 'value', v_slope, 'sql', q_slope),
          jsonb_build_object('title', format('%s, %s, last 28 days', d.label, d.unit), 'value', v_now, 'sql', q1),
          jsonb_build_object('title', format('%s, %s, the 62 days before', d.label, d.unit), 'value', v_before, 'sql', q2));
        RETURN NEXT;
      END IF;
    END LOOP;
  END LOOP;
END $$;

-- Step 1 of the Sunday flow: either a finished message (no link yet) or the data for the LLM.
CREATE OR REPLACE FUNCTION gym_head_prepare(p_dry boolean DEFAULT false, p_today date DEFAULT gym_day())
RETURNS TABLE(out_chat_id bigint, out_message text, out_data jsonb)
LANGUAGE plpgsql AS $$
DECLARE v_chat bigint := gym_owner_chat(); v_links jsonb;
BEGIN
  IF v_chat IS NULL AND NOT p_dry THEN RETURN; END IF;
  SELECT jsonb_agg(jsonb_build_object('link_id', l.link_id, 'statement', l.statement)) INTO v_links FROM gym_head_links(p_today) l;
  IF v_links IS NULL THEN
    IF gym_say_once('head.low_data', 'said', p_dry) THEN
      RETURN QUERY SELECT v_chat, 'Head coach: the data does not support a link between your training and your food or supplements yet. I''ll stay quiet until it does.'::text, NULL::jsonb;
    END IF;
    RETURN;
  END IF;
  IF NOT p_dry THEN DELETE FROM gym_state WHERE key = 'head.low_data'; END IF;

  RETURN QUERY SELECT v_chat, NULL::text, jsonb_build_object(
    'links', v_links,
    'daily_plan', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.id), '[]') FROM daily_plan p WHERE active),
    'allowed_target_refs', jsonb_build_object(
      'meal', (SELECT coalesce(jsonb_agg(DISTINCT f.name), '[]') FROM foods f JOIN food_log fl ON fl.food_id = f.id WHERE gym_day(fl.consumed_at) > p_today - 90),
      'supplement', (SELECT coalesce(jsonb_agg(name), '[]') FROM supplements),
      'workout', (SELECT coalesce(jsonb_agg(DISTINCT pattern), '[]') FROM exercises)),
    'food_by_month', (SELECT coalesce(jsonb_agg(x), '[]') FROM (
      SELECT to_char(day, 'YYYY-MM') AS month, count(*) AS days_logged, round(avg(kcal)) AS avg_kcal, round(avg(p)) AS avg_protein_g
        FROM (SELECT gym_day(consumed_at) AS day, sum(calories) AS kcal, sum(protein_g) AS p FROM food_log
               WHERE gym_day(consumed_at) > p_today - 90 GROUP BY 1) d GROUP BY 1 ORDER BY 1) x),
    'training_by_month', (SELECT coalesce(jsonb_agg(x), '[]') FROM (
      SELECT to_char(w.session_date, 'YYYY-MM') AS month, e.pattern, count(DISTINCT w.session_date) AS sessions, round(max(ws.e1rm)) AS best_e1rm
        FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
       WHERE w.session_date > p_today - 90 GROUP BY 1, 2 ORDER BY 1, 2) x),
    'last_14_days', (SELECT jsonb_agg(x) FROM (
      SELECT g::date AS day,
             (SELECT round(sum(calories)) FROM food_log WHERE gym_day(consumed_at) = g::date) AS kcal,
             (SELECT round(sum(protein_g)) FROM food_log WHERE gym_day(consumed_at) = g::date) AS protein_g,
             (SELECT max(weight_lbs) FROM body_metrics WHERE gym_day(recorded_at) = g::date) AS weight_lbs,
             (SELECT string_agg(DISTINCT e.name, ', ') FROM workouts w JOIN workout_sets ws ON ws.workout_id = w.id
                JOIN exercises e ON e.id = ws.exercise_id WHERE w.session_date = g::date) AS lifts,
             (SELECT string_agg(DISTINCT s.name, ', ') FROM supplement_log sl JOIN supplements s ON s.id = sl.supplement_id
               WHERE gym_day(sl.taken_at) = g::date) AS supplements,
             (SELECT count(*) FROM messages WHERE gym_day(received_at) = g::date AND status = 'needs_review') AS unread_messages
        FROM generate_series(p_today - 13, p_today, interval '1 day') g) x));
END $$;

CREATE OR REPLACE FUNCTION gym_plan_text(j jsonb)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN coalesce(j, 'null') = 'null' THEN '(not in plan)' WHEN NOT (j->>'active')::boolean THEN '(off)'
              ELSE concat_ws(', ', j->>'item_type' || ' "' || (j->>'label') || '"', j->>'target_ref',
                             nullif(concat_ws(' ', j->>'target_value', j->>'target_unit'), ''), left(j->>'time_local', 5)) END;
$$;

-- Turn one proposed action into {plan_id, before, after}, or {error}. The LLM's output is never trusted.
-- Goals: only calories, and never more than 200 kcal from where the goal stood 7 days ago.
CREATE OR REPLACE FUNCTION gym_check_change(c jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE v_row daily_plan%ROWTYPE; v_before jsonb; v_after jsonb; v_base numeric; v_new numeric; v_time text := nullif(c->>'time_local', '');
BEGIN
  IF c->>'plan_id' IS NOT NULL THEN
    SELECT * INTO v_row FROM daily_plan WHERE id = (c->>'plan_id')::bigint AND active;
    IF NOT FOUND THEN RETURN jsonb_build_object('error', 'that plan row does not exist'); END IF;
    v_before := to_jsonb(v_row);
  END IF;
  v_new := (c->>'target_value')::numeric;
  IF v_new IS NOT NULL AND v_new <= 0 THEN RETURN jsonb_build_object('error', 'the amount must be above zero'); END IF;

  IF v_row.item_type = 'goal' THEN
    IF v_row.label IS DISTINCT FROM 'calories' THEN RETURN jsonb_build_object('error', 'the weight goal is off limits'); END IF;
    SELECT (x.e->'before'->>'target_value')::numeric INTO v_base
      FROM plan_proposals p, jsonb_array_elements(p.changes) x(e)
     WHERE p.status = 'applied' AND p.decided_at > now() - interval '7 days' AND (x.e->>'plan_id')::bigint = v_row.id
     ORDER BY p.decided_at LIMIT 1;
    v_base := coalesce(v_base, v_row.target_value);
    IF v_new IS NULL OR abs(v_new - v_base) > 200 THEN
      RETURN jsonb_build_object('error', 'calorie changes are capped at 200 kcal a week');
    END IF;
    v_after := v_before || jsonb_build_object('target_value', v_new);
  ELSE
    IF v_time IS NOT NULL AND v_time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
      RETURN jsonb_build_object('error', 'the time is not valid');
    END IF;
    v_after := coalesce(v_before, jsonb_build_object('active', true, 'item_type', c->>'item_type')) || jsonb_strip_nulls(jsonb_build_object(
      'label', nullif(trim(c->>'label'), ''), 'target_ref', lower(nullif(trim(c->>'target_ref'), '')), 'target_value', v_new,
      'target_unit', nullif(trim(c->>'target_unit'), ''), 'time_local', v_time || ':00', 'active', CASE WHEN v_before IS NOT NULL THEN (c->>'active')::boolean END));
    IF coalesce(v_after->>'item_type', '') NOT IN ('meal', 'food', 'supplement', 'workout', 'exercise') OR v_after->>'label' IS NULL THEN
      RETURN jsonb_build_object('error', 'it needs a label and a type of meal, supplement or workout');
    END IF;
    IF NOT (CASE WHEN v_after->>'item_type' IN ('meal', 'food') THEN EXISTS (SELECT 1 FROM foods WHERE name = v_after->>'target_ref')
                WHEN v_after->>'item_type' = 'supplement' THEN EXISTS (SELECT 1 FROM supplements WHERE name = v_after->>'target_ref')
                ELSE EXISTS (SELECT 1 FROM exercises WHERE pattern = v_after->>'target_ref') END) THEN
      RETURN jsonb_build_object('error', format('"%s" is not something you have logged', coalesce(v_after->>'target_ref', '')));
    END IF;
  END IF;
  IF v_after = v_before THEN RETURN jsonb_build_object('error', 'it changes nothing'); END IF;
  RETURN jsonb_build_object('plan_id', v_row.id, 'before', v_before, 'after', v_after);
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RETURN jsonb_build_object('error', 'it was not readable');
END $$;

-- Step 2: LLM output in, three Telegram messages out. LLM prose containing any digit is dropped,
-- because every number the reader sees must come from SQL.
CREATE OR REPLACE FUNCTION gym_head_compose(p_llm jsonb, p_today date DEFAULT gym_day())
RETURNS TABLE(out_chat_id bigint, out_message text, out_sql text, out_approval text, out_proposal_id bigint)
LANGUAGE plpgsql AS $$
DECLARE v_link record; v_item jsonb; v_c jsonb; v_ok jsonb := '[]'; v_lines text[] := '{}'; v_out text[] := '{}'; v_id bigint; v_why text;
BEGIN
  SELECT * INTO v_link FROM gym_head_links(p_today) l ORDER BY (l.link_id = p_llm->>'link_id') DESC NULLS LAST LIMIT 1;
  IF NOT FOUND THEN RETURN; END IF;

  FOR v_item IN SELECT e FROM jsonb_array_elements(coalesce(p_llm->'actions', '[]')) WITH ORDINALITY a(e, o) ORDER BY o LIMIT 3 LOOP
    v_c := gym_check_change(v_item);
    IF v_c ? 'error' THEN v_out := v_out || (v_c->>'error'); CONTINUE; END IF;
    IF v_c->>'plan_id' IS NOT NULL AND v_ok @> jsonb_build_array(jsonb_build_object('plan_id', v_c->'plan_id')) THEN
      v_out := v_out || 'two changes to the same row'::text; CONTINUE;
    END IF;
    v_ok := v_ok || jsonb_build_array(v_c);
    v_why := CASE WHEN v_item->>'reason' !~ '\d' THEN left(v_item->>'reason', 200) END;
    v_lines := v_lines || (format(E'%s. Before: %s\n   After: %s', jsonb_array_length(v_ok), gym_plan_text(v_c->'before'), gym_plan_text(v_c->'after'))
                           || coalesce(E'\n   Why: ' || v_why, ''));
  END LOOP;
  IF jsonb_array_length(v_ok) > 0 THEN
    INSERT INTO plan_proposals (changes) VALUES (v_ok) RETURNING id INTO v_id;
  END IF;

  RETURN QUERY SELECT gym_owner_chat(),
    v_link.statement
      || CASE WHEN p_llm->>'link_id' = v_link.link_id AND p_llm->>'why' !~ '\d' THEN E'\n\n' || left(p_llm->>'why', 600) ELSE '' END
      || E'\n\nThese moved together. That does not prove one caused the other.\n\nSupporting reads:\n'
      || (SELECT string_agg(format('- %s: %s', x.e->>'title', x.e->>'value'), E'\n' ORDER BY x.o) FROM jsonb_array_elements(v_link.reads) WITH ORDINALITY x(e, o)),
    (SELECT string_agg(format(E'%s\n%s;', x.e->>'title', x.e->>'sql'), E'\n\n' ORDER BY x.o) FROM jsonb_array_elements(v_link.reads) WITH ORDINALITY x(e, o)),
    CASE WHEN v_id IS NOT NULL THEN E'Proposed changes for the next 7 days:\n\n' || array_to_string(v_lines, E'\n\n')
      || CASE WHEN cardinality(v_out) > 0 THEN E'\n\nLeft out: ' || array_to_string(v_out, '; ') || '.' ELSE '' END
      || E'\n\nNothing changes unless you approve.' END,
    v_id;
END $$;

-- Step 3: apply an approved proposal, all or nothing.
CREATE OR REPLACE FUNCTION gym_head_decide(p_id bigint, p_approved boolean)
RETURNS TABLE(out_chat_id bigint, out_message text)
LANGUAGE plpgsql AS $$
DECLARE v_p plan_proposals%ROWTYPE; c jsonb; a daily_plan%ROWTYPE; v_lines text[] := '{}'; v_status text;
BEGIN
  SELECT * INTO v_p FROM plan_proposals WHERE id = p_id FOR UPDATE;
  IF NOT FOUND OR v_p.status <> 'proposed' THEN
    RETURN QUERY SELECT gym_owner_chat(), 'That proposal was already dealt with. Nothing changed.'::text; RETURN;
  END IF;
  v_status := CASE WHEN NOT coalesce(p_approved, false) THEN 'rejected'
                   WHEN v_p.created_at < now() - interval '7 days' THEN 'expired' ELSE 'applied' END;
  IF v_status = 'applied' THEN
    FOR c IN SELECT jsonb_array_elements(v_p.changes) LOOP
      IF c->>'plan_id' IS NOT NULL AND
         (SELECT to_jsonb(d) FROM daily_plan d WHERE d.id = (c->>'plan_id')::bigint) IS DISTINCT FROM c->'before' THEN
        v_status := 'expired';
      END IF;
    END LOOP;
  END IF;
  UPDATE plan_proposals SET status = v_status, decided_at = now() WHERE id = p_id;
  IF v_status <> 'applied' THEN
    RETURN QUERY SELECT gym_owner_chat(), CASE v_status WHEN 'rejected' THEN 'OK, your plan stays as it is.'
      ELSE 'Your plan changed since that proposal, or it is over a week old. Nothing changed.' END; RETURN;
  END IF;

  FOR c IN SELECT jsonb_array_elements(v_p.changes) LOOP
    a := jsonb_populate_record(NULL::daily_plan, c->'after');
    IF c->>'plan_id' IS NULL THEN
      INSERT INTO daily_plan (time_local, item_type, label, target_ref, target_value, target_unit)
      VALUES (a.time_local, a.item_type, a.label, a.target_ref, a.target_value, a.target_unit);
    ELSE
      UPDATE daily_plan SET time_local = a.time_local, label = a.label, target_ref = a.target_ref,
             target_value = a.target_value, target_unit = a.target_unit, active = a.active WHERE id = a.id;
    END IF;
    v_lines := v_lines || format('- %s -> %s', gym_plan_text(c->'before'), gym_plan_text(c->'after'));
  END LOOP;
  RETURN QUERY SELECT gym_owner_chat(), E'Plan updated:\n' || array_to_string(v_lines, E'\n');
END $$;

-- Same lock-down as 02: nothing here is callable through the Supabase API.
DO $$
DECLARE f regprocedure;
BEGIN
  FOR f IN SELECT oid::regprocedure FROM pg_proc
            WHERE pronamespace = 'public'::regnamespace AND proname LIKE 'gym\_%' LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('ALTER FUNCTION %s SET search_path = public, pg_temp', f);
  END LOOP;
END $$;
