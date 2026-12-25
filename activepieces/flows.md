# Activepieces flows

Six flows in Activepieces Cloud. This file is the reference for rebuilding them; step code, prompts
and JSON Schemas sit next to it. All logic and arithmetic lives in Postgres functions (`sql/`), so
the flows only move data.

Connections: **Telegram Bot**, **Postgres** (the Supabase database), **Groq** (Ingest only).
AI steps use Activepieces credits. All Telegram messages are sent as Plain Text (`format: None`).
"Routine" below means Postgres · Call Routine; `rows[0]` is short for `{{step['output'].rows[0]}}`.

Switch on in this order: Parse, Sweep, Ingest, then the coaches. "Run Gym - Parse" only works while Parse is on.

## One-time setup: the owner

The bot ignores every chat except one. Until this row exists it ignores everybody:
```sql
INSERT INTO gym_state (key, value) VALUES ('owner_chat_id', '<your Telegram chat id>')
ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = now();
```

## Gym - Ingest

```
trigger  Telegram New Update · Message
step_13  Is this the owner?                Routine public.gym_is_owner [message.chat.id]
step_1   Router: owner only
├─ Owner sent audio     is_owner AND (voice.mime_type OR audio.mime_type starts with "audio/")
│  step_2  Pick audio file id              code/ingest_pick_audio_file_id.js
│  step_3  Download voice note             Telegram Get File, download on · continue on failure
│  ├─ ok → step_4  Make audio file         code/ingest_make_audio_file.js
│  │       step_6  Transcribe              Groq whisper-large-v3-turbo, en · continue on failure
│  │       ├─ ok   → step_7 Routine public.gym_receive [chat.id, "voice", step_6.text]
│  │       │         step_9 Reply rows[0].out_reply · step_10 Call Flow: Gym - Parse
│  │       └─ fail → step_12 Routine public.gym_receive [chat.id, "voice", "", "true"] · step_14 Reply
│  └─ fail → step_8 same as step_12 · step_11 Reply
├─ Owner sent anything else     is_owner
│  step_5  Routine public.gym_receive [chat.id, "text", message.text]
│  step_15 Reply rows[0].out_reply · step_16 Call Flow: Gym - Parse
└─ Otherwise (a stranger): nothing
```

`gym_receive` stores the message, or handles "undo". Telegram allows one webhook per bot token, so
this must be the only flow listening to the bot.

## Gym - Parse

```
trigger  Callable Flow (called by Ingest and Sweep)
step_1   Routine public.gym_claim_pending []
step_2   Loop over step_1 rows
│ step_3   LLM extract                     AI Extract Structured Data, advanced · anthropic/claude-haiku-4.5
│ │                                        llm_extract_prompt.txt + llm_extract_schema.json · continue on failure
│ ├─ ok   step_4  Routine public.gym_missing_foods [item.id, step_3 output]
│ │       step_6  USDA lookup              code/parse_usda_lookup.js · fdc_api_key = <your key>
│ │       step_7  Routine public.gym_apply_parse [item.id, step_6.new_foods, step_6.lookup] · continue on failure
│ │       ├─ ok   → step_8 Telegram rows[0].out_reply
│ │       └─ fail → step_9 Routine public.gym_mark_review · step_11 Telegram "couldn't save it"
│ └─ fail step_5  Routine public.gym_mark_review · step_10 Telegram "couldn't read that message"
```

## Gym - Sweep

Every hour: Routine `public.gym_sweep []` (requeues messages stuck for 30 minutes, gives up after 3
tries) → if `out_pending > 0`, Call Flow: Gym - Parse. It also keeps a free Supabase project awake.

## Gym - Nutrition coach / Gym - Training coach

Daily 21:00 / cron `15 21 * * *`, America/Toronto: Routine `public.gym_nutrition_message []` /
`public.gym_training_message []` → loop over its 0 or 1 rows → Telegram `out_message`.

## Gym - Head coach

```
trigger  Sundays 18:00 America/Toronto
step_1   Routine public.gym_head_prepare []
step_2   Router
├─ out_message exists → step_3 Telegram (not enough data yet; said once)
├─ out_data exists
│  step_4  AI Extract Structured Data · anthropic/claude-sonnet-5.5 · text = out_data
│          llm_head_prompt.txt + llm_head_schema.json
│  step_5  Routine public.gym_head_compose [step_4 output]
│  step_6  Telegram out_message · step_7 Telegram out_sql (silent)
│  step_8  If out_proposal_id exists:
│          step_9  Telegram Request Approval Message, out_approval (waits for the button)
│          step_10 Routine public.gym_head_decide [out_proposal_id, step_9.approved] · step_11 Telegram out_message
└─ Otherwise: nothing
```

## Dry runs

These show what a coach would say without marking anything as sent:
```sql
SELECT * FROM gym_nutrition_message(true);
SELECT * FROM gym_training_message(true);
SELECT * FROM gym_head_prepare(true);
```
