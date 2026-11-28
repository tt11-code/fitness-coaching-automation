# Activepieces flows

Both flows live in Activepieces Cloud and are saved as drafts (never published, so inactive).
This file is the reference for rebuilding them; the step code and LLM config sit next to it.

Connections each flow needs: **Telegram Bot** (bot token), **Postgres** (the Supabase database),
and for Ingest an **OpenAI** key for Whisper.

---

## Gym - Ingest

Telegram message → one `messages` row (`pending`, or `needs_review` if transcription fails) → reply.
No parsing.

```
trigger  Telegram - New Message           Telegram Bot · New Update · Update Types: Message
step_1   Router: Is it an audio attachment?
│        Branch "Audio": {{trigger['output'].message.voice.mime_type}} starts with "audio/"
│                     OR {{trigger['output'].message.audio.mime_type}} starts with "audio/"
├─ Audio
│  step_2  Pick audio file id               Code: code/ingest_pick_audio_file_id.js
│  step_3  Download voice note              Telegram Get File · file_id={{step_2['output'].file_id}} · download=on
│  │                                        continue on failure, retry on
│  ├─ ok → step_4  Transcribe voice note    OpenAI Transcribe Audio · audio={{step_3['output'].file_content_base64}}
│  │       │                                continue on failure, retry on
│  │       ├─ ok   → step_5  Run Query (A)  args [chat.id, {{step_4['output'].text}}]
│  │       │         step_6  Reply "Got it - logging now."
│  │       └─ fail → step_7  Run Query (B)  args [chat.id]
│  │                 step_10 Reply "Got it - but I couldn't transcribe that voice note, so I've saved it for review instead of logging it."
│  └─ fail → step_8  Run Query (B)          args [chat.id]
│            step_11 Reply (same as step_10)
└─ Otherwise (text, photos, documents, everything else)
   step_9   Run Query (C)                   args [chat.id, {{trigger['output'].message.text}}]
   step_12  Reply "Got it - logging now."
```

All replies: Telegram Send Message · chat_id = `{{trigger['output'].message.chat.id}}` · format Plain Text.

```sql
-- (A) voice, transcribed
INSERT INTO messages (source, chat_id, kind, raw_text, transcript, status, received_at)
VALUES ('telegram', $1::bigint, 'voice', NULL, NULLIF($2, ''), 'pending', now()) RETURNING id;

-- (B) voice, transcription or download failed
INSERT INTO messages (source, chat_id, kind, raw_text, transcript, status, received_at)
VALUES ('telegram', $1::bigint, 'voice', NULL, NULL, 'needs_review', now()) RETURNING id;

-- (C) everything else
INSERT INTO messages (source, chat_id, kind, raw_text, transcript, status, received_at)
VALUES ('telegram', $1::bigint, 'text', NULLIF($2, ''), NULLIF($2, ''), 'pending', now()) RETURNING id;
```

Notes
- Activepieces' Telegram trigger has no "download files" switch; the file is fetched in step_3, only on the audio branch.
- Telegram allows one webhook per bot token, so this must be the only flow listening to the bot.
- If Postgres itself is down, the insert retries and then the run fails (visible in run history).

---

## Gym - Parse

Every 15 minutes: claim pending messages, extract with an LLM, write all child rows in one
database transaction, reply with what was logged and e1rm vs the previous 7 days.

```
trigger  Schedule: every 15 minutes
step_1   Claim up to 10 pending messages     Postgres Call Routine · public.gym_claim_pending · args []
step_2   Loop: for each claimed message      items = {{step_1['output'].rows}}
│ step_3   LLM extract                       AI · Extract Structured Data · advanced mode
│ │                                          model {"provider":"activepieces","model":"anthropic/claude-sonnet-5.5"}
│ │                                          text = {{step_2['output'].item.transcript}}
│ │                                          prompt = llm_extract_prompt.txt · schema = llm_extract_schema.json
│ │                                          max tokens 2000 · continue on failure, retry on
│ ├─ ok
│ │  step_4  Save LLM output, list missing foods   Call Routine public.gym_missing_foods
│ │                                                args [{{step_2['output'].item.id}}, {{step_3['output']}}]
│ │  step_6  USDA lookup (max 10)                  Code: code/parse_usda_lookup.js
│ │                                                missing = {{step_4['output'].rows[0].missing_foods}}
│ │                                                fdc_api_key = <your key>
│ │  step_7  Write all rows + set status           Call Routine public.gym_apply_parse
│ │  │                                             args [item.id, {{step_6['output'].new_foods}}, {{step_6['output'].lookup}}]
│ │  │                                             continue on failure
│ │  ├─ ok   → step_8  Telegram Send Message  chat_id={{step_7['output'].rows[0].out_chat_id}}
│ │  │                                       message={{step_7['output'].rows[0].out_reply}}
│ │  └─ fail → step_9  Call Routine public.gym_mark_review [item.id, "Database write failed: {{step_7['error'].message}}"]
│ │            step_11 Telegram "I read that message but couldn't save it, so nothing was logged. It's flagged for review."
│ └─ fail
│    step_5  Call Routine public.gym_mark_review [item.id, "LLM extraction failed: {{step_3['error'].message}}"]
│    step_10 Telegram "I couldn't read that message, so nothing was logged. It's flagged for review."
```

Telegram steps are set to continue on failure so one bad chat_id can't stop the loop.

Recovery if a run dies before any failure branch fires:
```sql
UPDATE messages SET status = 'pending' WHERE status = 'parsing';
```
