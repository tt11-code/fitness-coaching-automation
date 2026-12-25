-- Gym - Parse: database side. Every write for one message happens inside gym_apply_parse,
-- which is one transaction: delete-children, inserts and status update all commit or none do.

-- 0. Receiving: who may write, what gets stored, and "undo".
CREATE OR REPLACE FUNCTION gym_is_owner(p_chat_id bigint)
RETURNS TABLE(is_owner boolean)
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM gym_state WHERE key = 'owner_chat_id' AND value = p_chat_id::text);
$$;

-- Remove every child row one message wrote, plus foods it introduced that nothing else uses.
CREATE OR REPLACE FUNCTION gym_delete_children(p_message_id bigint)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_written jsonb; v_workouts bigint[];
BEGIN
  SELECT coalesce(parsed_data->'written', '{}'::jsonb) INTO v_written FROM messages WHERE id = p_message_id;
  DELETE FROM food_log       WHERE message_id = p_message_id;
  DELETE FROM supplement_log WHERE message_id = p_message_id;
  DELETE FROM body_metrics   WHERE message_id = p_message_id;
  WITH d AS (
    DELETE FROM workout_sets
     WHERE id IN (SELECT jsonb_array_elements_text(coalesce(v_written->'workout_set_ids', '[]'::jsonb))::bigint)
    RETURNING workout_id)
  SELECT array_agg(DISTINCT workout_id) INTO v_workouts FROM d;
  DELETE FROM workouts w
   WHERE w.id = ANY(v_workouts)
     AND NOT EXISTS (SELECT 1 FROM workout_sets ws WHERE ws.workout_id = w.id);
  DELETE FROM foods f
   WHERE f.id IN (SELECT jsonb_array_elements_text(coalesce(v_written->'new_food_ids', '[]'::jsonb))::bigint)
     AND NOT EXISTS (SELECT 1 FROM food_log fl WHERE fl.food_id = f.id);
END $$;

-- One call per Telegram message. No row back means "not the owner: say nothing".
-- p_failed = the voice note could not be downloaded or transcribed.
CREATE OR REPLACE FUNCTION gym_receive(p_chat_id bigint, p_kind text, p_text text DEFAULT NULL,
                                       p_failed boolean DEFAULT false)
RETURNS TABLE(out_reply text, out_pending boolean)
LANGUAGE plpgsql AS $$
DECLARE v_text text := nullif(trim(coalesce(p_text, '')), ''); v_m messages%ROWTYPE;
BEGIN
  IF NOT (SELECT o.is_owner FROM gym_is_owner(p_chat_id) o) THEN RETURN; END IF;

  IF lower(regexp_replace(coalesce(v_text, ''), '[^a-zA-Z]', '', 'g')) = 'undo' THEN
    SELECT * INTO v_m FROM messages m
     WHERE m.chat_id = p_chat_id
       AND (m.status IN ('pending', 'parsing')
            OR (m.status IN ('parsed', 'needs_review') AND (
                  coalesce((m.parsed_data->'written'->>'food_log')::int, 0)
                + coalesce((m.parsed_data->'written'->>'workout_sets')::int, 0)
                + coalesce((m.parsed_data->'written'->>'supplement_log')::int, 0)
                + coalesce((m.parsed_data->'written'->>'body_metrics')::int, 0)) > 0))
     ORDER BY m.received_at DESC, m.id DESC LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
      RETURN QUERY SELECT 'Nothing to undo.'::text, false; RETURN;
    ELSIF v_m.status = 'parsing' THEN
      RETURN QUERY SELECT 'Still logging that one. Send undo again in a minute.'::text, false; RETURN;
    END IF;
    PERFORM gym_delete_children(v_m.id);
    UPDATE messages SET status = 'undone' WHERE id = v_m.id;
    RETURN QUERY SELECT format('Undone: "%s"', left(v_m.transcript, 200)), false; RETURN;
  END IF;

  INSERT INTO messages (source, chat_id, kind, raw_text, transcript, status, received_at)
  VALUES ('telegram', p_chat_id, p_kind, CASE WHEN p_kind = 'text' THEN v_text END, v_text,
          CASE WHEN p_failed OR v_text IS NULL THEN 'needs_review' ELSE 'pending' END, now());

  RETURN QUERY SELECT CASE
      WHEN p_failed OR (v_text IS NULL AND p_kind = 'voice') THEN
        'I couldn''t transcribe that voice note, so nothing was logged. Please resend it or type it.'
      WHEN v_text IS NULL THEN 'I can only read text and voice notes, so nothing was logged.'
      ELSE 'Got it - logging now.' END,
    NOT p_failed AND v_text IS NOT NULL;
END $$;

-- Hourly sweep: requeue rows stuck in 'parsing' (a run died), give up after 3 tries, report what is waiting.
CREATE OR REPLACE FUNCTION gym_sweep()
RETURNS TABLE(out_pending int)
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE messages
     SET status = CASE WHEN coalesce((parsed_data->>'attempts')::int, 0) >= 3 THEN 'needs_review' ELSE 'pending' END
   WHERE status = 'parsing'
     AND coalesce((parsed_data->>'claimed_at')::timestamptz, received_at) < now() - interval '30 minutes';
  RETURN QUERY SELECT count(*)::int FROM messages WHERE status = 'pending';
END $$;

-- 1. Claim up to 10 pending rows and mark them 'parsing' in the same statement.
--    known_exercises lets the LLM reuse a name you already have ("bench press" -> "bench").
DROP FUNCTION IF EXISTS gym_claim_pending();
CREATE FUNCTION gym_claim_pending()
RETURNS TABLE(id bigint, transcript text, known_exercises text)
LANGUAGE sql AS $$
  WITH c AS (
    SELECT p.id FROM messages p
    WHERE p.status = 'pending'
    ORDER BY p.received_at
    LIMIT 10
    FOR UPDATE SKIP LOCKED
  )
  UPDATE messages m
     SET status = 'parsing',
         parsed_data = coalesce(m.parsed_data, '{}'::jsonb) || jsonb_build_object(
           'claimed_at', now(), 'attempts', coalesce((m.parsed_data->>'attempts')::int, 0) + 1)
  FROM c WHERE m.id = c.id
  RETURNING m.id, m.transcript,
            coalesce((SELECT string_agg(e.name, ', ' ORDER BY e.name) FROM exercises e), '(none yet)');
$$;

-- 2. Unit normalisation: dimension, factor to g / ml, and a singular "canonical" word.
CREATE OR REPLACE FUNCTION gym_unit_norm(u text, OUT dim text, OUT factor numeric, OUT canon text)
LANGUAGE sql IMMUTABLE AS $$
  WITH v AS (SELECT regexp_replace(lower(trim(coalesce(u, ''))), '\.$', '') AS c)
  SELECT t.dim, t.factor, regexp_replace(v.c, 's$', '')
  FROM v
  LEFT JOIN (VALUES
    ('g','mass',1::numeric),('gram','mass',1),('grams','mass',1),('gr','mass',1),
    ('kg','mass',1000),('kilogram','mass',1000),('kilograms','mass',1000),
    ('mg','mass',0.001),
    ('oz','mass',28.349523125),('ounce','mass',28.349523125),('ounces','mass',28.349523125),
    ('lb','mass',453.59237),('lbs','mass',453.59237),('pound','mass',453.59237),('pounds','mass',453.59237),
    ('ml','volume',1),('milliliter','volume',1),('milliliters','volume',1),
    ('millilitre','volume',1),('millilitres','volume',1),
    ('l','volume',1000),('liter','volume',1000),('liters','volume',1000),
    ('litre','volume',1000),('litres','volume',1000),
    ('tsp','volume',4.92892159375),('teaspoon','volume',4.92892159375),('teaspoons','volume',4.92892159375),
    ('tbsp','volume',14.78676478125),('tablespoon','volume',14.78676478125),('tablespoons','volume',14.78676478125),
    ('cup','volume',236.5882365),('cups','volume',236.5882365),
    ('fl oz','volume',29.5735295625),('fl_oz','volume',29.5735295625),
    ('fluid ounce','volume',29.5735295625),('fluid ounces','volume',29.5735295625)
  ) t(name, dim, factor) ON t.name = v.c;
$$;

-- 3. servings = quantity converted into the food's serving_unit, divided by serving_size.
--    NULL means "cannot convert" (e.g. grams vs cups, or "2 eggs" against a per-100 g food).
CREATE OR REPLACE FUNCTION gym_servings(qty numeric, qunit text, ssize numeric, sunit text)
RETURNS numeric
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE q record; s record;
BEGIN
  IF qty IS NULL OR ssize IS NULL OR ssize = 0 THEN RETURN NULL; END IF;
  SELECT * INTO q FROM gym_unit_norm(qunit);
  SELECT * INTO s FROM gym_unit_norm(sunit);
  IF q.dim IS NOT NULL AND q.dim = s.dim THEN
    RETURN qty * q.factor / (ssize * s.factor);
  END IF;
  IF q.dim IS NULL AND s.dim IS NULL AND q.canon <> '' AND q.canon = s.canon THEN
    RETURN qty / ssize;   -- count units: egg / egg, slice / slice
  END IF;
  RETURN NULL;
END $$;

-- 4. Movement pattern from an exercise name (first match wins; default isolation).
CREATE OR REPLACE FUNCTION gym_pattern(n text)
RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN n ~ '(farmer|suitcase|carry|yoke)' THEN 'carry'
    WHEN n ~ '(curl|extension|raise|fly|flye|pushdown|push-down|kickback|shrug|crunch|pec deck|face pull)' THEN 'isolation'
    WHEN n ~ '(deadlift|rdl|hip thrust|good morning|swing|glute bridge|rack pull|clean|snatch)' THEN 'hinge'
    WHEN n ~ '(squat|leg press|lunge|step[- ]?up)' THEN 'squat'
    WHEN n ~ '(pull[- ]?up|chin[- ]?up|pull[- ]?down|lat pull)' THEN 'vertical_pull'
    WHEN n ~ 'row' THEN 'horizontal_pull'
    WHEN n ~ '(overhead|ohp|military|shoulder press|push press|arnold|handstand|landmine press)' THEN 'vertical_push'
    WHEN n ~ '(bench|push[- ]?up|chest press|dip|floor press|incline press|decline press)' THEN 'horizontal_push'
    ELSE 'isolation'
  END;
$$;

-- Lifts where your own body is the load (weight_lbs from the LLM is then the ADDED weight).
CREATE OR REPLACE FUNCTION gym_is_bodyweight(n text)
RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
  SELECT n ~ '(pull[- ]?up|chin[- ]?up|muscle[- ]?up|\mdips?\M)' AND n !~ 'machine';
$$;

-- 5. Store the LLM output on the message and return the foods we cannot log yet: unknown,
--    or known only in a unit that this amount cannot be converted into.
CREATE OR REPLACE FUNCTION gym_missing_foods(p_message_id bigint, p_extracted jsonb)
RETURNS TABLE(missing_foods jsonb)
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE messages m
     SET parsed_data = coalesce(m.parsed_data, '{}'::jsonb) || jsonb_build_object('extracted', p_extracted)
   WHERE m.id = p_message_id;

  RETURN QUERY
  SELECT coalesce(jsonb_agg(s.f ORDER BY s.ord), '[]'::jsonb)
  FROM (
    SELECT DISTINCT ON (lower(trim(e->>'name')), lower(trim(coalesce(e->>'brand', ''))), lower(trim(coalesce(e->>'unit', ''))))
           jsonb_build_object('name',  lower(trim(e->>'name')),
                              'brand', lower(trim(coalesce(e->>'brand', ''))),
                              'usda_query', e->'usda_query',
                              'quantity', e->'quantity',
                              'unit', e->'unit') AS f,
           a.ord
    FROM jsonb_array_elements(coalesce(p_extracted->'foods', '[]'::jsonb)) WITH ORDINALITY a(e, ord)
    WHERE coalesce(trim(e->>'name'), '') <> ''
      AND e->>'quantity' IS NOT NULL
      AND NOT EXISTS (
        SELECT 1 FROM foods fo
        WHERE lower(fo.name) = lower(trim(e->>'name'))
          AND lower(coalesce(fo.brand, '')) = lower(trim(coalesce(e->>'brand', '')))
          AND gym_servings((e->>'quantity')::numeric, e->>'unit', fo.serving_size, fo.serving_unit) IS NOT NULL)
    ORDER BY lower(trim(e->>'name')), lower(trim(coalesce(e->>'brand', ''))), lower(trim(coalesce(e->>'unit', ''))), a.ord
  ) s;
END $$;

-- 6. Write everything for one message, set its status, and build the Telegram reply.
CREATE OR REPLACE FUNCTION gym_apply_parse(p_message_id bigint,
                                           p_new_foods jsonb DEFAULT '[]',
                                           p_lookup jsonb DEFAULT '{}')
RETURNS TABLE(out_status text, out_chat_id bigint, out_reply text)
LANGUAGE plpgsql AS $$
DECLARE
  v_msg        messages%ROWTYPE;
  v_x          jsonb;
  v_day        date;
  v_reasons    text[] := '{}';
  v_logged     text[] := '{}';
  v_item       jsonb;
  v_f          foods%ROWTYPE;
  v_serv       numeric;
  v_n_food     int := 0;
  v_n_sets     int := 0;
  v_n_supp     int := 0;
  v_n_body     int := 0;
  v_ex_name    text;
  v_ex_id      bigint;
  v_workout_id bigint;
  v_created_workout boolean := false;
  v_idx        int;
  v_new_id     bigint;
  v_set_ids    bigint[] := '{}';
  v_supp_id    bigint;
  v_name       text;
  v_set_txt    jsonb := '{}';
  r            record;
  v_e1rm       text := '';
  v_status     text;
  v_reply      text;
  v_food_ids   bigint[] := '{}';
  v_match      jsonb := '{}';   -- new food id -> USDA description, shown once so a bad match is visible
  v_bw         numeric;
  v_load       numeric;
BEGIN
  -- Two messages parsed at once must not both create today's workout.
  PERFORM pg_advisory_xact_lock(8250);
  SELECT * INTO v_msg FROM messages WHERE id = p_message_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'message % not found', p_message_id; END IF;

  v_x   := coalesce(v_msg.parsed_data->'extracted', '{}'::jsonb);
  v_day := (coalesce(v_msg.received_at, now()) AT TIME ZONE 'America/Toronto')::date;

  -- Re-run safety: remove every child row this message wrote before.
  PERFORM gym_delete_children(p_message_id);

  -- Lookup problems reported by the nutrition step.
  IF coalesce((p_lookup->>'over_cap')::int, 0) > 0 THEN
    v_reasons := v_reasons || format('%s more new foods than the 10-per-message cap', p_lookup->>'over_cap');
  END IF;
  FOR v_name IN SELECT jsonb_array_elements_text(coalesce(p_lookup->'not_found', '[]'::jsonb)) LOOP
    v_reasons := v_reasons || format('no nutrition data found for "%s"', v_name);
  END LOOP;

  -- New foods from the nutrition source.
  FOR v_item IN SELECT jsonb_array_elements(coalesce(p_new_foods, '[]'::jsonb)) LOOP
    INSERT INTO foods (name, brand, serving_size, serving_unit, calories, protein_g, carbs_g, fat_g, source_url)
    VALUES (lower(trim(v_item->>'name')), lower(trim(coalesce(v_item->>'brand', ''))),
            (v_item->>'serving_size')::numeric, lower(v_item->>'serving_unit'),
            (v_item->>'calories')::numeric, (v_item->>'protein_g')::numeric,
            (v_item->>'carbs_g')::numeric, (v_item->>'fat_g')::numeric, v_item->>'source_url')
    ON CONFLICT (name, brand, serving_size, serving_unit) DO NOTHING
    RETURNING id INTO v_new_id;
    IF v_new_id IS NOT NULL THEN
      v_food_ids := v_food_ids || v_new_id;
      v_match := v_match || jsonb_build_object(v_new_id::text, v_item->>'description');
    END IF;
  END LOOP;

  -- Body metrics first, so a weigh-in in this message counts as "latest" for the workout.
  FOR v_item IN SELECT jsonb_array_elements(coalesce(v_x->'body', '[]'::jsonb)) LOOP
    IF coalesce(v_item->>'weight_lbs', v_item->>'bodyfat_pct', v_item->>'waist_in', v_item->>'resting_hr') IS NULL THEN
      CONTINUE;
    END IF;
    INSERT INTO body_metrics (weight_lbs, bodyfat_pct, waist_in, resting_hr, recorded_at, message_id)
    VALUES ((v_item->>'weight_lbs')::numeric, (v_item->>'bodyfat_pct')::numeric,
            (v_item->>'waist_in')::numeric, round((v_item->>'resting_hr')::numeric)::int,
            v_msg.received_at, p_message_id);
    v_n_body := v_n_body + 1;
    v_logged := v_logged || concat_ws(', ',
      CASE WHEN v_item->>'weight_lbs'  IS NOT NULL THEN format('weight %s lb', v_item->>'weight_lbs') END,
      CASE WHEN v_item->>'bodyfat_pct' IS NOT NULL THEN format('body fat %s%%', v_item->>'bodyfat_pct') END,
      CASE WHEN v_item->>'waist_in'    IS NOT NULL THEN format('waist %s in', v_item->>'waist_in') END,
      CASE WHEN v_item->>'resting_hr'  IS NOT NULL THEN format('resting HR %s', v_item->>'resting_hr') END);
  END LOOP;

  -- Foods -> food_log with macros computed and stored now.
  FOR v_item IN SELECT jsonb_array_elements(coalesce(v_x->'foods', '[]'::jsonb)) LOOP
    v_name := lower(trim(coalesce(v_item->>'name', '')));
    IF v_name = '' THEN CONTINUE; END IF;
    IF v_item->>'quantity' IS NULL THEN
      v_reasons := v_reasons || format('how much %s? Resend just that item with an amount', v_name);
      CONTINUE;
    END IF;
    -- Prefer a row this amount converts into; "2 eggs" and "100 g egg" use different rows.
    SELECT * INTO v_f FROM foods
     WHERE lower(name) = v_name
       AND lower(coalesce(brand, '')) = lower(trim(coalesce(v_item->>'brand', '')))
     ORDER BY gym_servings((v_item->>'quantity')::numeric, v_item->>'unit', serving_size, serving_unit) IS NULL, id
     LIMIT 1;
    IF NOT FOUND THEN CONTINUE; END IF;   -- reason already recorded by the lookup flags
    v_serv := gym_servings((v_item->>'quantity')::numeric, v_item->>'unit', v_f.serving_size, v_f.serving_unit);
    IF v_serv IS NULL THEN
      v_reasons := v_reasons || format('no weight known for %s %s of "%s". Resend just that item in %s',
                    v_item->>'quantity', coalesce(v_item->>'unit', '(no unit)'), v_name, v_f.serving_unit);
      CONTINUE;
    END IF;
    INSERT INTO food_log (food_id, quantity, calories, protein_g, carbs_g, fat_g, consumed_at, message_id)
    VALUES (v_f.id, round(v_serv, 4),
            round(v_f.calories  * v_serv, 2), round(v_f.protein_g * v_serv, 2),
            round(v_f.carbs_g   * v_serv, 2), round(v_f.fat_g     * v_serv, 2),
            v_msg.received_at, p_message_id);
    v_n_food := v_n_food + 1;
    v_logged := v_logged || (format('%s: %s kcal, P %s / C %s / F %s g',
                  concat_ws(' ', v_item->>'quantity', nullif(v_item->>'unit', v_name), v_name),
                  round(v_f.calories * v_serv), round(v_f.protein_g * v_serv),
                  round(v_f.carbs_g * v_serv), round(v_f.fat_g * v_serv))
                || coalesce(' (new food, USDA match: ' || (v_match->>v_f.id::text) || ')', ''));
  END LOOP;

  -- Sets -> exercises / workouts / workout_sets (e1rm is generated by the database).
  IF jsonb_array_length(coalesce(v_x->'sets', '[]'::jsonb)) > 0 THEN
    SELECT id INTO v_workout_id FROM workouts WHERE session_date = v_day ORDER BY id LIMIT 1;
    IF v_workout_id IS NULL THEN
      INSERT INTO workouts (session_date, bodyweight_lbs, message_id)
      VALUES (v_day,
              (SELECT weight_lbs FROM body_metrics
                WHERE weight_lbs IS NOT NULL AND recorded_at <= coalesce(v_msg.received_at, now())
                ORDER BY recorded_at DESC, id DESC LIMIT 1),
              p_message_id)
      RETURNING id INTO v_workout_id;
      v_created_workout := true;
    END IF;
    SELECT weight_lbs INTO v_bw FROM body_metrics
     WHERE weight_lbs IS NOT NULL AND recorded_at <= coalesce(v_msg.received_at, now())
     ORDER BY recorded_at DESC, id DESC LIMIT 1;
    SELECT coalesce(max(set_index), 0) INTO v_idx FROM workout_sets WHERE workout_id = v_workout_id;

    FOR v_item IN
      SELECT a.e FROM jsonb_array_elements(v_x->'sets') WITH ORDINALITY a(e, o) ORDER BY a.o
    LOOP
      v_ex_name := lower(trim(coalesce(v_item->>'exercise', '')));
      IF v_ex_name = '' THEN
        v_reasons := v_reasons || 'a set had no exercise name'::text;
        CONTINUE;
      END IF;
      INSERT INTO exercises (name, pattern) VALUES (v_ex_name, gym_pattern(v_ex_name))
      ON CONFLICT (name) DO NOTHING;
      SELECT id INTO v_ex_id FROM exercises WHERE name = v_ex_name;

      -- Bodyweight lifts: load = bodyweight + added weight (minus the help on assisted ones).
      v_load := (v_item->>'weight_lbs')::numeric;
      IF gym_is_bodyweight(v_ex_name) THEN
        v_load := v_bw + coalesce(v_load, 0) * CASE WHEN v_ex_name ~ 'assist' THEN -1 ELSE 1 END;
      END IF;

      v_idx := v_idx + 1;
      INSERT INTO workout_sets (workout_id, exercise_id, set_index, weight_lbs, reps, rir)
      VALUES (v_workout_id, v_ex_id, v_idx,
              v_load,
              round((v_item->>'reps')::numeric)::int,
              round((v_item->>'rir')::numeric)::int)
      RETURNING id INTO v_new_id;
      v_set_ids := v_set_ids || v_new_id;
      v_n_sets  := v_n_sets + 1;
      v_set_txt := jsonb_set(v_set_txt, ARRAY[v_ex_name],
                     coalesce(v_set_txt->v_ex_name, '[]'::jsonb) ||
                     to_jsonb(concat(
                       CASE WHEN NOT gym_is_bodyweight(v_ex_name) THEN coalesce(v_item->>'weight_lbs', '?')
                            WHEN v_item->>'weight_lbs' IS NULL THEN 'BW'
                            ELSE 'BW' || CASE WHEN v_ex_name ~ 'assist' THEN '-' ELSE '+' END || (v_item->>'weight_lbs') END,
                       'x', coalesce(v_item->>'reps', '?'))));
    END LOOP;

    IF v_created_workout AND v_n_sets = 0 THEN
      DELETE FROM workouts WHERE id = v_workout_id;
    END IF;
    FOR r IN SELECT key, value FROM jsonb_each(v_set_txt) LOOP
      v_logged := v_logged || format('%s: %s', r.key,
                    (SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(r.value) x));
    END LOOP;
  END IF;

  -- Supplements -> supplement_log.
  FOR v_item IN SELECT jsonb_array_elements(coalesce(v_x->'supplements', '[]'::jsonb)) LOOP
    v_name := lower(trim(coalesce(v_item->>'name', '')));
    IF v_name = '' THEN CONTINUE; END IF;
    v_supp_id := NULL;
    SELECT id INTO v_supp_id FROM supplements WHERE lower(name) = v_name ORDER BY id LIMIT 1;
    IF v_supp_id IS NULL THEN
      INSERT INTO supplements (name) VALUES (v_name) RETURNING id INTO v_supp_id;
    END IF;
    INSERT INTO supplement_log (supplement_id, quantity, taken_at, message_id)
    VALUES (v_supp_id, (v_item->>'quantity')::numeric, v_msg.received_at, p_message_id);
    v_n_supp := v_n_supp + 1;
    v_logged := v_logged || format('%s%s', v_name,
                  CASE WHEN v_item->>'quantity' IS NOT NULL THEN ' x' || (v_item->>'quantity') ELSE '' END);
  END LOOP;

  -- Mentioned-but-nothing-written checks.
  IF coalesce((v_x->>'mentioned_food')::boolean, false) AND v_n_food = 0 THEN
    v_reasons := v_reasons || 'food was mentioned but nothing was logged'::text;
  END IF;
  IF coalesce((v_x->>'mentioned_lifting')::boolean, false) AND v_n_sets = 0 THEN
    v_reasons := v_reasons || 'lifting was mentioned but no sets were logged'::text;
  END IF;

  v_status := CASE WHEN cardinality(v_reasons) > 0 THEN 'needs_review' ELSE 'parsed' END;

  UPDATE messages
     SET status = v_status,
         parsed_data = coalesce(parsed_data, '{}'::jsonb) || jsonb_build_object(
           'written', jsonb_build_object('workout_set_ids', to_jsonb(v_set_ids),
                                         'new_food_ids', to_jsonb(v_food_ids),
                                         'food_log', v_n_food, 'workout_sets', v_n_sets,
                                         'supplement_log', v_n_supp, 'body_metrics', v_n_body),
           'review_reasons', to_jsonb(v_reasons))
   WHERE id = p_message_id;

  -- e1rm: every exercise logged on this day vs the 7 days before it.
  FOR r IN
    WITH t AS (
      SELECT e.name, max(ws.e1rm) AS best
      FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
      WHERE w.session_date = v_day GROUP BY e.name),
    p AS (
      SELECT e.name, max(ws.e1rm) AS best
      FROM workout_sets ws JOIN workouts w ON w.id = ws.workout_id JOIN exercises e ON e.id = ws.exercise_id
      WHERE w.session_date >= v_day - 7 AND w.session_date < v_day GROUP BY e.name)
    SELECT t.name, t.best AS tb, p.best AS pb FROM t LEFT JOIN p USING (name) ORDER BY t.name
  LOOP
    v_e1rm := v_e1rm || E'\n- ' || r.name || ': ' ||
      CASE
        WHEN r.tb IS NULL THEN 'no e1rm today (' ||
          CASE WHEN gym_is_bodyweight(r.name) THEN 'send me your bodyweight first' ELSE 'weight or reps missing' END || ')'
        WHEN r.pb IS NULL THEN format('%s lb today - first time logged', round(r.tb, 1))
        ELSE format('%s lb today vs %s lb in the previous 7 days (%s%s lb)',
                    round(r.tb, 1), round(r.pb, 1),
                    CASE WHEN r.tb >= r.pb THEN '+' ELSE '' END, round(r.tb - r.pb, 1))
      END;
  END LOOP;

  v_reply := CASE WHEN cardinality(v_logged) > 0
                  THEN E'Logged:\n- ' || array_to_string(v_logged, E'\n- ')
                  ELSE 'Nothing to log in that message.' END
          || CASE WHEN v_e1rm <> '' THEN E'\n\nBest e1rm today:' || v_e1rm ELSE '' END
          || CASE WHEN v_status = 'needs_review'
                  THEN E'\n\nFlagged for review:\n- ' || array_to_string(v_reasons, E'\n- ') ELSE '' END;

  RETURN QUERY SELECT v_status, v_msg.chat_id, v_reply;
END $$;

-- 7. Failure path: mark a message for review and tell the flow where to reply.
CREATE OR REPLACE FUNCTION gym_mark_review(p_message_id bigint, p_reason text)
RETURNS TABLE(out_chat_id bigint)
LANGUAGE sql AS $$
  UPDATE messages
     SET status = 'needs_review',
         parsed_data = coalesce(parsed_data, '{}'::jsonb)
                       || jsonb_build_object('review_reasons', jsonb_build_array(p_reason))
   WHERE id = p_message_id
  RETURNING chat_id;
$$;

-- Supabase exposes public functions over its API: keep these to the database connection only.
DO $$
DECLARE f regprocedure;
BEGIN
  FOR f IN SELECT oid::regprocedure FROM pg_proc
            WHERE pronamespace = 'public'::regnamespace AND proname LIKE 'gym\_%' LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('ALTER FUNCTION %s SET search_path = public, pg_temp', f);
  END LOOP;
END $$;
