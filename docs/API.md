# The API server

A small Python (FastAPI) program in `api/`. It is the only thing that talks
to AI providers. The app sends it a signed-in user's request; it checks who
is asking, applies the daily limit, picks the next provider in turn and
returns the result. AI keys never reach a phone.

## What it answers

Every `/v1` call needs the header `Authorization: Bearer <token>`, where
the token is the one Supabase gives the app when the user signs in.

| Call | Body | Reply |
|---|---|---|
| `GET /health` | - | `{"ok": true}` (no sign-in) |
| `GET /confirmed` | - | a small page shown after the emailed confirmation link |
| `GET /v1/ai/status` | - | `{"enabled", "plan", "limit", "used", "remaining"}` |
| `POST /v1/ai/generate` | `{"subject", "count" (1-10), "avoid": [existing question texts]}` | `{"questions": [{"type", "text", "options", "answer", "alt_answers", "explanation"}], "remaining"}` |
| `POST /v1/ai/feedback` | `{"question", "options", "correct_answer", "explanation", "user_answer", "known_verdict"}` | `{"correct", "feedback", "explanation", "remaining"}` |
| `POST /v1/ai/grade` | `{"question", "correct_answer", "user_answer"}` | `{"correct"}` |
| `GET /v1/pay/plans` | - | `{"enabled", "currency", "methods", "tiers": [{"id", "name", "description", "features", "options": [{"period", "days", "price"}]}], "premium", "tier", "tier_name", "expires"}` |
| `POST /v1/pay/quote` | `{"tier", "period", "code"}` | `{"price", "full_price", "percent_off", "currency", "code", "code_message"}` |
| `POST /v1/pay/start` | `{"tier", "period", "code", "method": "mpesa" or "card", "phone"}` | M-Pesa: `{"reference", "status": "pending", "message"}`; card: `{"reference", "status": "pending", "url", "done_url"}`; free with a code: `{"reference", "status": "paid", ...}` |
| `GET /v1/pay/verify?reference=...` | - | `{"status": "pending", "paid" or "failed", "premium", "tier", "tier_name", "expires"}` |
| `POST /v1/pay/webhook` | Paystack's message, signed | `{"ok": true}` (no sign-in) |
| `GET /v1/arena/status` | - | `{"can_host", "premium_questions", "room_max_players", "max_live_rooms", "lobby_minutes", "retention_minutes", "max_questions", "min_seconds", "max_seconds", "squad_max_members", "squad_min_answers", "timezone", "code_alphabet"}` |
| `GET /v1/arena/rooms` | - | `{"rooms": [{"id", "code", "host_name", "status", "question_count", "seconds_per_question", "reveal_mode", "uses_premium", "current_index", "is_host", "player_count", "your_score", ...}]}` (my active/recent rooms) |
| `POST /v1/arena/rooms` | `{"topics"?: [ids], "units"?: [ids], "question_count", "seconds_per_question", "reveal_mode": "each" or "end"}` | room state (host only; checks `account_is_paid()` on every call) |
| `POST /v1/arena/rooms/join` | `{"code"}` (6 characters, case-insensitive) | room state; lobby only |
| `GET /v1/arena/rooms/{id}` | - | `{"room", "players", "you", "question", "your_answer", "results"}`; `question` is the current live question only, `results` fills once finished |
| `GET /v1/arena/rooms/{id}/question` | - | `{"status", "finished", "started", "question_count", "position", "answered", "question_started_at", "deadline", "server_time", "question"}` (lightweight live question; null once answered/ended) |
| `POST /v1/arena/rooms/{id}/start` | - | room state (host starts the countdown) |
| `POST /v1/arena/rooms/{id}/answer` | `{"question_id", "answer", "client_answer_id"}` | `{"reveal_mode", "room_status", "finished", "answer": {"position", "question_id", "submitted", "correct", "elapsed_ms", "points", "correct_answer", "alt_answers", "explanation"}}`; in reveal-at-end rooms the verdict/key fields are withheld until the room ends |
| `POST /v1/arena/rooms/{id}/leave` | - | `{"left", "room_ended", "status"}` (host leaving ends the room) |
| `GET /v1/arena/squads` | - | `{"squads": [squad summaries]}` |
| `POST /v1/arena/squads` | `{"name", "ranking_stats": ["correct_answers", ...]}` | `{"squad", "members", "pending_proposals", "my_pending", "open_challenges", "unread_notices"}` |
| `POST /v1/arena/squads/join` | `{"code"}` | the same squad detail |
| `GET /v1/arena/squads/{id}` | - | the squad detail |
| `POST /v1/arena/squads/{id}/update` | `{"name"?, "ranking_stats"?}` | the squad detail (owner only) |
| `POST /v1/arena/squads/{id}/leave` | - | `{"left", "deleted", "new_owner_id"?}` |
| `GET /v1/arena/squads/{id}/board?period=week\|month\|all` | - | `{"period", "timezone", "ranking_stats", "min_answers", "rows": [{"rank", "display_name", "is_you", stats...}]}` |
| `GET /v1/arena/squads/{id}/challenges` | - | `{"open", "pending", "is_owner", "squad_id"}` |
| `POST /v1/arena/squads/{id}/challenges` | `{"topics": [ids], "question_count", "deadline" (ISO with timezone)}` | challenge JSON (pending for a member, open when the owner posts) |
| `POST /v1/arena/challenges/{id}/decide` | `{"approve": bool}` | challenge JSON (owner only) |
| `GET /v1/arena/challenges/{id}` | - | `{"challenge", "board"}` |
| `POST /v1/arena/challenges/{id}/start` | - | `{"challenge", "play"}` |
| `GET /v1/arena/challenges/{id}/question` | - | `{"finished", "play", "question": {"id", "type", "text", "options", "image_path", "position"}}` (one at a time, no answer key) |
| `POST /v1/arena/challenges/{id}/answer` | `{"question_id", "answer", "client_answer_id"}` | `{"play", "answer": {"correct", "points", "elapsed_ms", "correct_answer", "alt_answers", "explanation"}, "finished"}` |
| `GET /v1/arena/notices` | - | `{"unread", "notices"}` |
| `POST /v1/arena/notices/read` | `{"ids": [uuid]?}` (omit `ids` to mark all) | `{"marked", "unread"}` |
| `GET /v1/arena/blocks` | - | `{"blocks": [{"user_id", "display_name", "created_at"}]}` |
| `POST /v1/arena/blocks` | `{"user_id"}` | `{"blocked": true, "user_id"}` |
| `POST /v1/arena/blocks/remove` | `{"user_id"}` | `{"blocked": false, "user_id"}` |
| `POST /v1/arena/reports` | `{"source": "room"\|"squad"\|"challenge", "source_id", "user_id", "reason", "note"?}` | `{"id", "status": "open"}` |

Errors come back as `{"detail": "a sentence the app can show"}`:
`400` a rule refused the change (for example squad full, room full, lobby
expired, deadline passed, question out of order), `401` not signed in,
`403` not allowed (not the owner, not a member, not paid to host, blocked),
`404` unknown squad/challenge/room, `409` already decided, room already
started/ended, or not the live/next question, `422` request too big or
malformed, `429` daily limit reached or too many requests in a minute,
`503` AI switched off, Arena unavailable, or the database unreachable.

Arena responses contain display names only, never email addresses or
account plans. The server marks answers; the phone never receives a
question's answer key until it has answered that question.

After a successful Arena change the API also queues best-effort private
Realtime Broadcast refresh hints (`{"kind", "at"}` only, never question,
answer, score or account data) on the relevant `arena:room:<id>`,
`arena:squad:<id>` and/or `arena:user:<id>` channel(s). A broadcast
timeout or failure only logs a warning and never fails the request; the
Flutter client treats hints as fetch triggers and keeps polling as a
fallback.

## Rules it applies

- **Sign-in.** The token is checked with Supabase (remembered for a minute).
- **Daily limit.** `generate` and `feedback` count towards the limit set on
  the admin site (free and premium separately; resets at midnight UTC).
  `grade` is recorded but never blocked: it is tiny and runs while an alarm
  is ringing. A failed request does not use up the allowance.
- **Brake.** At most 30 requests a minute per user on the AI and payment
  calls (180 a minute on Arena calls, because a challenge opens and answers
  one question at a time).
- **Providers in turn.** It asks the database for the next switched-on
  provider (weighted round robin). If that one fails, or writes something
  unusable, the failure is noted for the admin site and the next provider
  is tried, up to three per request.
- **Fixed prompts.** The prompts live on the server and everything the
  student typed is passed as quoted data, so the API cannot be used as a
  general chatbot. Generated questions are checked (multiple choice has
  exactly 5 different options and the answer is one of them) before they
  are returned.

## Run it on your own computer

```
cd api
pip install -r requirements-dev.txt
python -m pytest                 # 73 tests, no network needed
copy .env.example .env           # then fill in the three values
uvicorn app.main:app --factory --env-file .env --port 8100
```

Arena's real-service smoke test (creates three disposable accounts and
removes everything afterwards; needs `SUPABASE_URL`,
`SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_SECRET_KEY` and `websockets`):

```
python tools/arena_live_e2e.py
```

## Run it on the server

The API shares the Azure server with JARVIS but runs in its own container
with its own settings. JARVIS's Caddy (the HTTPS front door) forwards
`https://<server name>/brainwake/...` to it. Neither project's deploy
restarts the other: if the API is down, only `/brainwake/...` fails.

1. Copy `api\.env.example` to `api\.env` and fill in the three values.
   The secret key is created in the Supabase dashboard (Project settings >
   API keys > Secret keys). `api\.env` is ignored by git and must stay so.
2. From this repository on the laptop:

```
.\deploy\push.ps1 -Server 68.210.230.92 -WithEnv    # first time
.\deploy\push.ps1 -Server 68.210.230.92             # later updates
```

3. Open `https://jarvis-norys.austriaeast.cloudapp.azure.com/brainwake/health`.
   It should show `{"ok":true}`.

The route in Caddy lives in the JARVIS repository (`deploy/Caddyfile`), so
JARVIS must have been deployed once with that route.
