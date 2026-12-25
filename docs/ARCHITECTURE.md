# Brain O' Clock architecture

## The pieces

```
  Phone app  ───────────────►  Supabase
  (Flutter)   sign in,          accounts (email + Google)
              download banks,   database (question bank, user data)
              back up progress  storage  (question pictures)
      │                              ▲
      │ "write questions",           │ service key
      │ "explain my answer"          │ (server only)
      ▼                              │
  Brain O' Clock API  ────────────────────┘
  (Azure VM)      checks who is asking, enforces the daily AI limit,
      │           picks the next AI provider in turn (keys only the server
      │           can read) and falls through to another if one fails
      ▼
   Gemini / Groq / OpenAI / Anthropic / ...

  Admin website (Azure VM) ──► Supabase, signed in as an admin
```

- **The app works offline.** Alarms, saved questions and explanations never
  need the network. The server adds: fresh question banks, AI, and backup.
- **Supabase holds all data.** The Azure side stores nothing, so it can be
  moved to another host without migrating anything.
- **No key is ever in the app.** The app only has Supabase's public
  ("anon") key, which is safe to ship because the database rules decide
  what it can do.

## Database

| Table | What it holds | Who can read | Who can write |
|---|---|---|---|
| `profiles` | One row per account; `role` (`user`/`admin`) and `plan` (`free`/`premium`) | Yourself; admins | Yourself (not your role or plan); admins |
| `units`, `topics` | The structure of the question bank | Everyone | Admins |
| `questions` | Text, 5 options or none, answer, accepted alternatives, explanation, picture, `draft`/`published` | By plan (see "Who gets what"); admins (all) | Admins |
| `user_sessions` | Each alarm ring or practice session | Its owner | Its owner |
| `user_attempts` | Every answer given | Its owner | Its owner |
| `user_questions` | Questions the AI wrote for that user | Its owner | Its owner |
| `user_backups` | A user's alarms and settings, for restoring on a new phone | Its owner | Its owner |
| `ai_usage` | One row per AI call, for daily limits | Its owner | The server only |

Design choices:

- **Reading the bank needs no account**, so the app can download questions
  before anyone signs in.
- **Nothing in the bank is truly deleted.** Rows get a `deleted_at` time
  instead, and every change moves `updated_at` forward. The app asks "what
  changed since my last download?" and so also learns about removals.
- **Uploads from the phone are repeat-safe.** Sessions and answers carry an
  id made on the phone, so sending the same one twice stores it once.
- **AI-written questions go straight to the user who asked.** They are
  private to that user and saved to their account, so they follow them to
  a new phone. They are not added to the shared bank. (Drafts exist only
  for questions an admin is still writing.)
- **A multiple-choice question must have exactly 5 options and its answer
  must be one of them**; the database itself refuses anything else.
- **Deleting an account deletes its data** (answers, sessions, backup, AI
  usage).
- **Two levels of admin.** An *admin* manages the question bank only and
  cannot read other users' answers. An *owner* can do everything: manage
  accounts, roles and plans, read usage, and change server settings and
  keys. The first owner claims the role on the admin site; after that only
  an owner can make another.
- **Keys are write-only.** AI provider keys are saved through the admin
  site into a table (`ai_providers`) nobody can read through the app or
  the site; the site only ever sees the last four characters. Only the API
  server (service key) reads them, through `pick_ai_provider()`, which
  hands out the switched-on providers in weighted round-robin order.
  `report_ai_provider_error()` records a failure so the owner sees it.

## Who gets what (plans)

| Level | Who | Questions the database hands out | Other limits |
|-------|-----|----------------------------------|--------------|
| Guest | No account | First 10 questions of topics marked **Starter** (`access = 'guest'`) | 3 alarms (in the app) |
| Free | Account, no running plan | The same, plus the first 10 of topics marked **Free** | No AI; trends locked; alarms at full volume |
| Pro / Ultra | A running paid plan | Every published question | AI calls per day set on the plan (100 / 500) |

- Each topic has `access` (`guest`, `free` or `paid`; new topics are
  `paid`), set in the topic's dialog on the admin site. Topic NAMES are
  readable by everyone, so the app shows locked topics with a padlock.
- The rule lives in the database (`can_sample()` and the read policy on
  `questions`, migration 0012), not in the app: a free account cannot
  download a paid question. The sample size is `app_config.sample_questions`.
- A free account's AI limit is 0, and the API answers 403 "AI is part of
  Pro" for it (also for marking typed answers).
- The app remembers when the plan ends and when it last heard from the
  server. At the end it asks the server; offline, the paid features stay
  open three more days and then lock until it is online again
  (`lib/services/entitlements.dart` in the app).
- `question_flags`: questions people flagged from their history; admins
  read them with `admin_list_flags()` and close them with
  `admin_resolve_flag()` (page "Flagged questions").

Payments are described in [PAYMENTS.md](PAYMENTS.md).

## Arena (Arena tab: Challenge + Squads)

Arena adds one bottom-navigation tab with two inner tabs:

- **Challenge**: paid hosts open live multiplayer rooms; anyone can join
  by code and play every question (including premium-unit questions).
- **Squads**: persistent asynchronous friend groups with invite codes,
  ranked study boards and member-proposed challenges.

### Database and access

- Migrations `0028_arena.sql`, `0029_arena_squads.sql` and
  `0030_arena_live_rooms.sql` add the Arena tables: rooms (`arena_rooms`,
  questions, players, answers), squads (`squads`, members, challenges,
  topics, questions, plays, play answers, notices), blocks and reports.
- **All Arena tables have RLS enabled and no client policies.** Every read
  and write goes through the API server's `service_role` key. The SQL
  functions in `0029`/`0030` take the acting account id explicitly and do
  each operation in one transaction (create/join/leave, handover, approve,
  start/answer/finish, notices, blocks, reports; live-room create, join,
  start, answer, leave and deterministic timeline sync). `anon`/`authenticated`
  cannot execute them or read the tables.
- Answers are marked by the server, not trusted from a phone: the API
  fetches the key through the service-only RPC, grades locally
  (`arena.py`), and sends only the boolean verdict to the database. The
  database measures elapsed time and computes points.
- Only `display_name` is shown. Email addresses, plans and raw answers are
  never returned in Arena payloads. Members can report/block others; admins
  review reports in the Soma admin site's **Arena reports** page (open/all
  filter, Resolve, Dismiss, Reopen) using `admin_list_reports()` /
  `admin_resolve_report()`; the page shows display names, never emails.

### Scoring and limits (all from `app_config`, not hard-coded in the app)

- Live room: `1000 + round(500 × max(0, 1 − elapsed_ms / (seconds × 1000)))`
  per correct answer; wrong/unanswered = 0. One-second network grace.
- Async squad challenge: `1000` per correct answer, elapsed measured by the
  server while the question is open.
- Ties share rank (`rank()`, e.g. 1, 1, 3); rows are ordered by score, then
  time, then display name. `squad_min_answers` hides accuracy/average speed
  until enough answers exist.
- Defaults: 10 players per room, 15 live rooms at once, 30-minute lobby and
  post-game retention, 20 questions max, 5–120 seconds/question, 30 squad
  members, 10 minimum answers, timezone `Africa/Nairobi`.
- A room takes 6-character codes from `ACDEFHJKMNPRTUVWXY34679`.

### Premium and play rules

- Hosting a live room checks `account_is_paid()` on **every** create call.
  A room records whether any selected question is from a paid topic; once
  created, free members play it as-is, including those questions.
- A squad challenge uses premium questions only when the squad **owner** has
  a running plan with `premium_units`; a posted premium challenge remains
  playable until its deadline if the plan later ends, but no new premium
  challenge can be posted.
- Members propose challenges; only the owner can approve/reject, and the
  owner can post directly. Notices are in-app only (no push). Leaving a
  squad removes that member's challenge results and notices; when the owner
  leaves, ownership passes to the earliest remaining member; the last member
  leaving deletes the squad. Deleting an account does the same handover.

### Anti-leakage

- Arena questions never enter the phone's local question bank or offline
  download. The API hands out one question at a time, only while that room
  question is live or that async play is open, and returns the answer key
  only in the answer response after the server has recorded the reply.
- Realtime payloads carry identifiers/refresh hints only, never question
  text or answer keys. Clients fetch state through the signed-in API.

### Realtime and cost

- Clients subscribe to Supabase private Broadcast channels
  `arena:room:<uuid>`, `arena:squad:<uuid>` and `arena:user:<uuid>`.
  `arena_realtime_can_read()` authorizes a channel only for a current room
  member, squad member or the same user; there is no client broadcast
  policy, so only the server can broadcast.
- The Supabase Free plan allows 200 peak Realtime connections, 2M messages
  a month and 100 messages/second. `arena_max_live_rooms = 15` with at most
  10 players per room bounds live-room connections at roughly 150, leaving
  headroom. A live question mostly produces 2–3 events per player
  (question, answer acknowledgement, reveal) and async squads only need
  occasional notice/board pings, so normal usage stays far under the
  message quota. Cost is effectively KES 0 on the Free plan (existing API
  container on the shared Azure VM); if the app grows past the connection
  or message limits, Supabase Pro is a flat monthly upgrade rather than
  per-message billing. Check current Supabase pricing before launch.
- After each successful Arena mutation the API queues a best-effort hint
  broadcast (`Store.broadcast_hints()` as a FastAPI background task). It
  posts private Broadcast message(s) to `/realtime/v1/api/broadcast` with
  the API server's service-role key. Message payloads are only
  `{"kind", "at"}` refresh hints on `arena:room:<id>`, `arena:squad:<id>`
  and/or `arena:user:<id>`; they never contain question text, answers,
  scores or account details. Delivery uses a short timeout and a failed
  broadcast only logs a warning: the saved Arena change still succeeds and
  screens still refresh through polling.
- Lazy cleanup (`arena_cleanup()`, plus deadline checks in the API RPCs)
  expires stale lobbies, live games and challenges and deletes retained
  rooms so unused data does not accumulate.

### Edge-case designs

- **Room expiry:** a lobby expires after `arena_lobby_minutes` (30); a live
  game hard-stops at `expires_at`; finished rooms survive for
  `arena_retention_minutes` (30) and then `arena_cleanup()` deletes them.
- **Host leaving:** the host can end/cancel the room; a room never runs
  without a live host process. Finished results remain readable until
  retention cleanup.
- **Late joiners:** joins are accepted only while `status = 'lobby'` and
  before `expires_at`; once `playing`, the join trigger refuses newcomers.
- **Capacity races:** joining serializes on the room row and reads
  `arena_room_max_players` from `app_config`, so simultaneous joins cannot
  exceed the cap and the owner can raise the limit without an app update.
- **Disconnect/reconnect:** a player stays a member while `left_at` is null
  and may reconnect, rejoin the private channel and fetch the live
  question/score; event payloads are refresh hints, never the source of
  truth. Answers carry a `client_answer_id`, so retries are idempotent.
- **Slow connections:** timing starts at the server's `question_started_at`
  (or `question_opened_at` for async) and allows 1 second of network grace;
  the server still computes elapsed time and points, so a slow client
  cannot gain time.
- **Free player leaving a premium room:** `uses_premium` is fixed for the
  room; leaving sets `left_at`, which immediately ends Realtime channel
  authorization and API question access. Questions were never written to
  the phone's local bank; recorded answers remain on the server for the
  room leaderboard until retention cleanup.
- **Plan lapse:** posting checks the plan at that moment; an already-open
  premium challenge keeps working until its deadline. Live rooms check
  `account_is_paid()` on every create call.
- **Squad ownership:** deleting or leaving the owner hands ownership to the
  earliest remaining member; an empty squad is removed.

### Screens and status

- Flutter screens (`quiz_alarm/lib/screens/tabs/arena_tab.dart` and
  `lib/screens/arena/`): Arena bottom-nav tab with **Challenge** (status
  gating, host setup using local bank topic/unit metadata only, join by
  6-character code, lobby, live question with server-synced countdown and
  reveal-each/end handling, leaderboard, leave) and **Squads**
  (list/create/join, invite code, members, owner approval/reject, propose
  or post challenge, week/month/all-time board with "you" row, squad
  challenge play with one-question-at-a-time delivery, notices, blocks,
  report and block actions). The client subscribes to private Realtime
  hints and also polls as a fallback.
- Arena questions live only in screen state; `ArenaClient` never writes to
  `QuestionRepository` or SQLite. Tests cover this exclusion.
- Implemented and tested locally: schema, RLS, Realtime authorization,
  scoring/timing guards, live-room and squad service RPCs, all Arena API
  endpoints, Flutter `ArenaClient`/`ArenaRealtime`, Arena UI widget flows,
  and local-bank exclusion.
- Verified against the live Supabase project with
  `tools/arena_live_e2e.py` (56 checks, disposable accounts cleaned up
  afterwards): password sign-in/JWTs, app_config status and plan gating,
  live room create/join/start/timed answers/scoring/ranking/reveal-end/
  leave/cancel, squads/join/blocks/boards/proposals/approval/rejection/
  notices/async challenge play/premium plan lapse/expiry/handover,
  reports, display-name privacy (no email leaks), and private Realtime
  channel authorization plus Broadcast delivery for `arena:user`,
  `arena:room` and `arena:squad`. It also verifies that API mutations
  themselves broadcast private `{"kind", "at"}` hints on those channels
  and that authorized subscribers receive them.

## Naming

"Brain O' Clock" is a working name. Nothing in the database carries it: tables,
the storage bucket and policies have neutral names, so renaming the product
needs no database change.

## Question pictures

One public storage bucket, `question-images`. Anyone can view a picture;
only admins can upload, replace or delete. A question stores the picture's
path inside the bucket (`image_path`). The 10 placeholder spotter drawings
are expected at `seed/<name>.png`.

## Still to build

1. Apply the migrations to the Supabase project and upload the seed pictures.
2. Admin website: sign in, manage units / topics / questions, upload
   pictures, review AI drafts.
3. API: `generate questions`, `explain my answer`, `grade my answer`, each
   checking the caller's Supabase sign-in and their daily limit.
4. App: sign-in (email and Google), bank download, progress upload and
   restore, AI through the API, and removal of the API-key screen.
