# fitness-coaching-automation

A Telegram coach: send it what you ate, lifted, took or weighed (text or voice note) and it logs
everything to Postgres and replies with what was logged and how your lifts compare to last week.

```
Telegram ──► Gym - Ingest ──► messages (pending) ──► Gym - Parse ──► foods / food_log / exercises /
            (Activepieces)                           (Activepieces)   workouts / workout_sets /
                                                                       supplement_log / body_metrics
```

## Layout

| Path | What it is |
|---|---|
| `sql/01_schema.sql` | Timezone, the 10 tables, goal rows, `v_adherence` view. Values for this setup: America/Toronto, maintaining (0 lb/week), 2400 kcal. |
| `sql/02_parse_functions.sql` | Postgres functions used by Gym - Parse: claiming, unit conversion, movement patterns, and the one-transaction writer `gym_apply_parse`. |
| `activepieces/flows.md` | Step-by-step definition of both flows, including every query and template reference. |
| `activepieces/code/` | Source of the two Code steps. |
| `activepieces/llm_extract_prompt.txt`, `llm_extract_schema.json` | Prompt and JSON Schema for the extraction step. |
| `skills/gymcoach-schema/SKILL.md` | The Claude skill that sets up the schema. |

## Setting up from scratch

1. Run `sql/01_schema.sql`, then `sql/02_parse_functions.sql`, against your Postgres database.
   Both are safe to re-run. Change the timezone and goal values in `01_schema.sql` first if they differ.
2. Rebuild the two flows from `activepieces/flows.md` and attach Telegram, Postgres and OpenAI connections.
3. Put a free USDA FoodData Central key (fdc.nal.usda.gov) in the Parse lookup step instead of `DEMO_KEY`.
4. Test with one text message and one voice note before switching the flows on.

## Rules the data follows

- `foods.name`, `supplements.name`, `exercises.name` and `daily_plan.target_ref` are lower-case (enforced by CHECK constraints).
- `workout_sets.e1rm` is generated: `weight_lbs * (1 + reps / 30.0)`. `30.0`, not `30`, so it is never integer division.
- `food_log.quantity` is the number of servings of the linked food, and its macros are stored, already multiplied.
- A "day" is a Toronto day (database timezone is America/Toronto).
- Parsing a message again first deletes that message's child rows, so re-runs never duplicate.
- Anything ambiguous goes to `status = 'needs_review'` with reasons in `messages.parsed_data->'review_reasons'`.

## Secrets

Nothing secret is in this repo. Bot tokens, database credentials and API keys live in the
Activepieces connections. Don't commit a real FoodData Central key.
