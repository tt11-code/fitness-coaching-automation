# fitness-coaching-automation

A Telegram coach: send it what you ate, lifted, took or weighed (text or voice note) and it logs
everything to Postgres and replies with what was logged and how your lifts compare to last week.
Text "undo" to remove your last entry. Three coaches read the log back: nutrition and training every
night, and a head coach on Sundays that can propose (never make) changes to your plan.

```
Telegram ──► Gym - Ingest ──► messages (pending) ──► Gym - Parse ──► foods / food_log / exercises /
            (Activepieces)                           (Activepieces)   workouts / workout_sets /
                                                                       supplement_log / body_metrics
```

## Layout

| Path | What it is |
|---|---|
| `sql/01_schema.sql` | Timezone, the 10 tables plus `gym_state` and `plan_proposals`, goal rows, `v_adherence` view. Values for this setup: America/Toronto, maintaining (0 lb/week), 2400 kcal. |
| `sql/02_parse_functions.sql` | Postgres functions for logging: owner check, undo, sweep, claiming, unit conversion, movement patterns, and the one-transaction writer `gym_apply_parse`. |
| `sql/03_coaches.sql` | The three coaches. Every number they send is computed here. |
| `tests/` | `npm install && npm test` runs all the SQL in an in-process Postgres, no network. |
| `activepieces/flows.md` | Step-by-step definition of all six flows. |
| `activepieces/code/` | Source of the three Code steps. |
| `activepieces/llm_extract_prompt.txt`, `llm_extract_schema.json` | Prompt and JSON Schema for the extraction step (`llm_head_*` for the head coach). |
| `skills/gymcoach-schema/SKILL.md` | The Claude skill that sets up the schema. |

## Setting up from scratch

1. Run `sql/01_schema.sql`, `sql/02_parse_functions.sql`, then `sql/03_coaches.sql`, against your Postgres database.
   All are safe to re-run. First change the goal values in `01_schema.sql`, and `America/Toronto` in all three files, if they differ.
2. Rebuild the flows from `activepieces/flows.md`, attach Telegram, Postgres and Groq connections, and set your chat id as the owner.
3. Put a free USDA FoodData Central key (fdc.nal.usda.gov) in the Parse lookup step instead of `DEMO_KEY`.
4. Test with one text message and one voice note, and dry-run each coach, before switching the flows on.

## Rules the data follows

- `foods.name`, `supplements.name`, `exercises.name` and `daily_plan.target_ref` are lower-case (enforced by CHECK constraints).
- `workout_sets.e1rm` is generated: `weight_lbs * (1 + reps / 30.0)`. `30.0`, not `30`, so it is never integer division.
- `food_log.quantity` is the number of servings of the linked food, and its macros are stored, already multiplied.
- A "day" is a Toronto day (database timezone is America/Toronto).
- Parsing a message again first deletes that message's child rows, so re-runs never duplicate.
- For pull-ups, chin-ups, dips and muscle-ups, `weight_lbs` is bodyweight plus added weight.
- The same food can have several `foods` rows, one per unit (100 g, 1 egg). Foods come from USDA; the reply names the match the first time.
- Anything ambiguous goes to `status = 'needs_review'` with reasons in `messages.parsed_data->'review_reasons'`.

## Secrets

Nothing secret is in this repo. Bot tokens, database credentials and API keys live in the
Activepieces connections. Don't commit a real FoodData Central key.
