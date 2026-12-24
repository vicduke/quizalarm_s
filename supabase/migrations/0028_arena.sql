-- BrainWake database, part 28: Arena — live rooms and squads.
--
-- Two social features share one hidden side of the database:
--
--   * Live rooms (Challenge): a paid host opens a room with a short code,
--     up to 10 people join while it is a lobby, and the server runs one
--     question at a time with a shared countdown. Answers are marked and
--     timed by the server; points are 1000 for a correct answer plus up to
--     500 for speed.
--   * Squads: a persistent group with an owner, an invite code, an async
--     challenge queue (members propose, the owner approves or posts) and
--     a board built from stats the app already syncs.
--
-- Privacy and anti-leakage:
--   * Every Arena table has RLS enabled and NO client policies. The API
--     server (service key) is the only reader/writer; display names come
--     from profiles, never emails.
--   * Premium questions reach members only through the API, one at a
--     time, without the answer key until it is allowed. They are never
--     exposed through PostgREST, Realtime payloads or the app's local bank.
--   * Clients may subscribe to private Realtime channels for their rooms,
--     squads and themselves, but may not broadcast on them.
--
-- Realtime budgets on the Supabase Free plan (200 peak connections,
-- 2M messages a month, 100 messages a second) are protected by settings:
-- arena_max_live_rooms = 15 (<= 150 player connections) and room cap 10.

-- ------------------------------------------------------------- settings
-- Values the owner can change without shipping a new app build.
insert into public.app_config (key, value, note) values
  ('arena_room_max_players', '10', 'Most players allowed in one live Arena room'),
  ('arena_max_live_rooms', '15', 'Most live Arena rooms at once (keeps the Free Realtime plan under 200 connections)'),
  ('arena_lobby_minutes', '30', 'Minutes a lobby waits for the host to start before it expires'),
  ('arena_retention_minutes', '30', 'Minutes finished Arena rooms stay viewable before cleanup'),
  ('arena_max_questions', '20', 'Most questions in one Arena room or squad challenge'),
  ('arena_min_seconds', '5', 'Fewest seconds per question in a live room'),
  ('arena_max_seconds', '120', 'Most seconds per question in a live room'),
  ('squad_max_members', '30', 'Most members in one squad'),
  ('squad_min_answers', '10', 'Fewest answers before accuracy and average speed show on a squad board'),
  ('arena_timezone', '"Africa/Nairobi"', 'Time zone for squad weekly and monthly boards')
on conflict (key) do nothing;

-- --------------------------------------------------------- shared helpers

-- True while an account has a running paid plan of any tier.
create function public.account_is_paid(who uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles p
    where p.id = who
      and p.plan = 'premium'
      and (p.plan_expires_at is null or p.plan_expires_at > now())
  );
$$;

-- True while an account has a running paid plan whose tier opens premium
-- units (the same rule as has_premium(), for any user id).
create function public.account_has_premium_units(who uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles p
    left join public.tiers t on t.id = p.tier
    where p.id = who
      and p.plan = 'premium'
      and (p.plan_expires_at is null or p.plan_expires_at > now())
      and coalesce(t.premium_units, true)
  );
$$;
revoke all on function public.account_is_paid(uuid) from public, anon, authenticated;
revoke all on function public.account_has_premium_units(uuid) from public, anon, authenticated;
grant execute on function public.account_is_paid(uuid) to service_role;
grant execute on function public.account_has_premium_units(uuid) to service_role;

-- ------------------------------------------------------------- live rooms

create table public.arena_rooms (
  id                     uuid primary key default gen_random_uuid(),
  -- 6 characters from an alphabet without look-alike letters or digits.
  code                   text not null unique
                         check (code ~ '^[ACDEFHJKMNPRTUVWXY34679]{6}$'),
  host_id                uuid not null references auth.users (id) on delete cascade,
  status                 text not null default 'lobby'
                         check (status in ('lobby', 'playing', 'finished', 'cancelled', 'expired')),
  question_count         smallint not null check (question_count between 1 and 50),
  seconds_per_question   smallint not null check (seconds_per_question between 5 and 120),
  reveal_mode            text not null default 'each'
                         check (reveal_mode in ('each', 'end')),
  -- True when any selected question is from a topic that needs a paid plan.
  -- Fixed when the room is made; members play the room as created.
  uses_premium           boolean not null default false,
  -- 0 while in the lobby; 1-based position of the live question after start.
  current_index          smallint not null default 0 check (current_index >= 0),
  question_started_at    timestamptz,
  question_deadline      timestamptz,
  -- For a lobby: when it stops accepting players. For a game: hard stop.
  expires_at             timestamptz not null,
  started_at             timestamptz,
  finished_at            timestamptz,
  created_at             timestamptz not null default now(),
  check (expires_at > created_at)
);
create index arena_rooms_host_idx   on public.arena_rooms (host_id);
create index arena_rooms_status_idx on public.arena_rooms (status, expires_at);

create table public.arena_room_topics (
  room_id  uuid not null references public.arena_rooms (id) on delete cascade,
  topic_id text not null references public.topics (id) on delete cascade,
  primary key (room_id, topic_id)
);
create index arena_room_topics_topic_idx on public.arena_room_topics (topic_id);

create table public.arena_room_questions (
  room_id     uuid not null references public.arena_rooms (id) on delete cascade,
  -- 1-based, in the order the room asks them.
  position    smallint not null check (position >= 1),
  question_id text not null references public.questions (id) on delete cascade,
  primary key (room_id, position),
  unique (room_id, question_id)
);
create index arena_room_questions_question_idx on public.arena_room_questions (question_id);

create table public.arena_room_players (
  room_id        uuid not null references public.arena_rooms (id) on delete cascade,
  user_id        uuid not null references auth.users (id) on delete cascade,
  joined_at      timestamptz not null default now(),
  last_seen_at   timestamptz not null default now(),
  -- Set when the player explicitly leaves a game in progress. A NULL row
  -- means they are still a member and may reconnect.
  left_at        timestamptz,
  score          integer not null default 0 check (score >= 0),
  correct_count  integer not null default 0 check (correct_count >= 0),
  answered_count integer not null default 0 check (answered_count >= 0),
  -- Milliseconds spent on correct answers (used to break score ties).
  total_time_ms  bigint not null default 0 check (total_time_ms >= 0),
  primary key (room_id, user_id)
);
create index arena_room_players_user_idx on public.arena_room_players (user_id, joined_at desc);

create table public.arena_room_answers (
  room_id          uuid not null,
  user_id          uuid not null,
  position         smallint not null check (position >= 1),
  question_id      text not null references public.questions (id) on delete cascade,
  -- Idempotency key made by the app; a retry uses the same one.
  client_answer_id uuid not null,
  answer           text not null default '' check (length(answer) <= 1000),
  correct          boolean not null,
  elapsed_ms       integer not null default 0 check (elapsed_ms >= 0),
  points           integer not null default 0 check (points >= 0),
  answered_at      timestamptz not null default now(),
  primary key (room_id, user_id, position),
  unique (room_id, user_id, client_answer_id),
  foreign key (room_id, user_id)
    references public.arena_room_players (room_id, user_id) on delete cascade,
  foreign key (room_id, position)
    references public.arena_room_questions (room_id, position) on delete cascade
);

-- A fixed room question must be within the room's count and belong to one
-- of the room's chosen topics, and must still be a published question.
create function public.arena_room_question_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  q_topic text;
begin
  select * into r from public.arena_rooms where id = new.room_id;
  if not found then
    raise exception 'No such room.' using errcode = 'check_violation';
  end if;
  if new.position > r.question_count then
    raise exception 'That question is outside the room''s question count.' using errcode = 'check_violation';
  end if;
  select topic_id into q_topic
    from public.questions
    where id = new.question_id and status = 'published'
      and deleted_at is null and not long_answer;
  if not found then
    raise exception 'That question is not available.' using errcode = 'check_violation';
  end if;
  if not exists (
    select 1 from public.arena_room_topics
    where room_id = new.room_id and topic_id = q_topic
  ) then
    raise exception 'That question is not from the chosen topics.' using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger arena_room_question_guard
  before insert or update on public.arena_room_questions
  for each row execute function public.arena_room_question_guard();

-- Joining a live room enforces the server setting, lobby window, room
-- status and blocks, and serialises on the room row so 11 people cannot
-- slip into a 10-player room at the same moment.
create function public.arena_room_players_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  cap integer;
begin
  select * into r from public.arena_rooms where id = new.room_id for update;
  if not found then
    raise exception 'No such room.' using errcode = 'check_violation';
  end if;
  if r.status <> 'lobby' then
    raise exception 'This game has already started.' using errcode = 'check_violation';
  end if;
  if r.expires_at <= now() then
    raise exception 'This room has expired.' using errcode = 'check_violation';
  end if;
  if exists (
    select 1
    from public.arena_room_players p
    join public.user_blocks b
      on (b.blocker_id = p.user_id and b.blocked_id = new.user_id)
      or (b.blocker_id = new.user_id and b.blocked_id = p.user_id)
    where p.room_id = new.room_id and p.left_at is null
  ) then
    raise exception 'Someone in this room has blocked you.' using errcode = 'check_violation';
  end if;
  cap := coalesce(
    (select (value #>> '{}')::integer from public.app_config
      where key = 'arena_room_max_players'), 10);
  cap := least(greatest(cap, 1), 100);
  if (select count(*) from public.arena_room_players
      where room_id = new.room_id and left_at is null) >= cap then
    raise exception 'This room is full (at most % players).', cap using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger arena_room_players_guard
  before insert on public.arena_room_players
  for each row execute function public.arena_room_players_guard();

-- Answers are accepted only for the live question, within its deadline plus
-- one second of network grace, from a player still in the room. The server
-- measures elapsed time and computes points; the caller cannot supply them.
create function public.arena_room_answer_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  expected text;
begin
  select * into r from public.arena_rooms where id = new.room_id;
  if not found then
    raise exception 'No such room.' using errcode = 'check_violation';
  end if;
  if r.status <> 'playing' then
    raise exception 'This game is not running.' using errcode = 'check_violation';
  end if;
  if new.position <> r.current_index then
    raise exception 'That question is not live.' using errcode = 'check_violation';
  end if;
  if r.question_started_at is null or r.question_deadline is null then
    raise exception 'That question has not started.' using errcode = 'check_violation';
  end if;
  if now() > r.question_deadline + interval '1 second' then
    raise exception 'Time is up for that question.' using errcode = 'check_violation';
  end if;
  select question_id into expected
    from public.arena_room_questions
    where room_id = new.room_id and position = new.position;
  if expected is null or expected <> new.question_id then
    raise exception 'That is not the live question.' using errcode = 'check_violation';
  end if;
  if not exists (
    select 1 from public.arena_room_players
    where room_id = new.room_id and user_id = new.user_id and left_at is null
  ) then
    raise exception 'You are not in this room.' using errcode = 'check_violation';
  end if;

  new.elapsed_ms := greatest(0,
    floor(extract(epoch from (now() - r.question_started_at)) * 1000)::integer);
  new.points := case when new.correct then
    1000 + round(500 * greatest(0, 1 - new.elapsed_ms::numeric / (r.seconds_per_question * 1000)))::integer
  else 0 end;
  new.answered_at := now();
  return new;
end $$;
create trigger arena_room_answer_guard
  before insert on public.arena_room_answers
  for each row execute function public.arena_room_answer_guard();

-- Keep the room player's running totals in step with the answers.
create function public.arena_room_answer_totals() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.arena_room_players
    set score = score + new.points,
        correct_count = correct_count + case when new.correct then 1 else 0 end,
        answered_count = answered_count + 1,
        total_time_ms = total_time_ms + case when new.correct then new.elapsed_ms else 0 end
    where room_id = new.room_id and user_id = new.user_id;
  return new;
end $$;
create trigger arena_room_answer_totals
  after insert on public.arena_room_answers
  for each row execute function public.arena_room_answer_totals();

-- ----------------------------------------------------------------- squads

create table public.squads (
  id            uuid primary key default gen_random_uuid(),
  name          text not null check (length(trim(name)) between 1 and 60),
  owner_id      uuid not null references auth.users (id) on delete cascade,
  invite_code   text not null unique
                check (invite_code ~ '^[ACDEFHJKMNPRTUVWXY34679]{6}$'),
  -- Which stats the owner wants ranked, in display order. The API knows
  -- each stat's query and whether higher or lower is better.
  ranking_stats text[] not null default array['correct_answers']::text[]
                check (
                  cardinality(ranking_stats) between 1 and 4
                  and ranking_stats <@ array[
                    'correct_answers', 'questions_answered', 'accuracy',
                    'practice_time_ms', 'average_answer_ms',
                    'alarms_dismissed', 'active_days'
                  ]::text[]
                ),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index squads_owner_idx on public.squads (owner_id);
create trigger squads_touch before update on public.squads
  for each row execute function public.touch_updated_at();

create table public.squad_members (
  squad_id   uuid not null references public.squads (id) on delete cascade,
  user_id    uuid not null references auth.users (id) on delete cascade,
  role       text not null default 'member' check (role in ('owner', 'member')),
  joined_at  timestamptz not null default now(),
  primary key (squad_id, user_id)
);
create index squad_members_user_idx on public.squad_members (user_id, joined_at desc);
-- At most one owner row per squad; the API moves both rows in one call.
create unique index squad_members_one_owner
  on public.squad_members (squad_id) where role = 'owner';

-- Joining a squad enforces the member cap and blocks.
create function public.squad_members_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s public.squads%rowtype;
  cap integer;
begin
  select * into s from public.squads where id = new.squad_id for update;
  if not found then
    raise exception 'No such squad.' using errcode = 'check_violation';
  end if;
  if exists (
    select 1
    from public.squad_members m
    join public.user_blocks b
      on (b.blocker_id = m.user_id and b.blocked_id = new.user_id)
      or (b.blocker_id = new.user_id and b.blocked_id = m.user_id)
    where m.squad_id = new.squad_id
  ) then
    raise exception 'Someone in this squad has blocked you.' using errcode = 'check_violation';
  end if;
  cap := coalesce(
    (select (value #>> '{}')::integer from public.app_config
      where key = 'squad_max_members'), 30);
  cap := least(greatest(cap, 2), 100);
  if (select count(*) from public.squad_members where squad_id = new.squad_id) >= cap then
    raise exception 'This squad is full (at most % members).', cap using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger squad_members_guard
  before insert on public.squad_members
  for each row execute function public.squad_members_guard();

create table public.squad_challenges (
  id             uuid primary key default gen_random_uuid(),
  squad_id       uuid not null references public.squads (id) on delete cascade,
  proposed_by    uuid references auth.users (id) on delete set null,
  approved_by    uuid references auth.users (id) on delete set null,
  status         text not null default 'pending'
                 check (status in ('pending', 'open', 'rejected', 'closed', 'expired')),
  question_count smallint not null check (question_count between 1 and 50),
  deadline       timestamptz not null,
  -- Fixed when posted; a posted premium challenge stays playable until
  -- its deadline even if the owner's plan later ends.
  uses_premium   boolean not null default false,
  created_at     timestamptz not null default now(),
  decided_at     timestamptz,
  closed_at      timestamptz
);
create index squad_challenges_squad_idx on public.squad_challenges (squad_id, created_at desc);
create index squad_challenges_open_idx
  on public.squad_challenges (squad_id, deadline) where status = 'open';

create table public.squad_challenge_topics (
  challenge_id uuid not null references public.squad_challenges (id) on delete cascade,
  topic_id     text not null references public.topics (id) on delete cascade,
  primary key (challenge_id, topic_id)
);
create index squad_challenge_topics_topic_idx on public.squad_challenge_topics (topic_id);

create table public.squad_challenge_questions (
  challenge_id uuid not null references public.squad_challenges (id) on delete cascade,
  position     smallint not null check (position >= 1),
  question_id  text not null references public.questions (id) on delete cascade,
  primary key (challenge_id, position),
  unique (challenge_id, question_id)
);
create index squad_challenge_questions_question_idx on public.squad_challenge_questions (question_id);

create function public.squad_challenge_question_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  c public.squad_challenges%rowtype;
  q_topic text;
begin
  select * into c from public.squad_challenges where id = new.challenge_id;
  if not found then
    raise exception 'No such challenge.' using errcode = 'check_violation';
  end if;
  if new.position > c.question_count then
    raise exception 'That question is outside the challenge''s question count.' using errcode = 'check_violation';
  end if;
  select topic_id into q_topic
    from public.questions
    where id = new.question_id and status = 'published'
      and deleted_at is null and not long_answer;
  if not found then
    raise exception 'That question is not available.' using errcode = 'check_violation';
  end if;
  if not exists (
    select 1 from public.squad_challenge_topics
    where challenge_id = new.challenge_id and topic_id = q_topic
  ) then
    raise exception 'That question is not from the chosen topics.' using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger squad_challenge_question_guard
  before insert or update on public.squad_challenge_questions
  for each row execute function public.squad_challenge_question_guard();

create table public.squad_challenge_plays (
  id                 uuid primary key default gen_random_uuid(),
  challenge_id       uuid not null references public.squad_challenges (id) on delete cascade,
  user_id            uuid not null references auth.users (id) on delete cascade,
  status             text not null default 'playing'
                     check (status in ('playing', 'finished', 'expired')),
  score              integer not null default 0 check (score >= 0),
  correct_count      integer not null default 0 check (correct_count >= 0),
  answered_count     integer not null default 0 check (answered_count >= 0),
  total_time_ms      bigint not null default 0 check (total_time_ms >= 0),
  -- Set by the API when a question is handed out; cleared after its answer.
  question_opened_at timestamptz,
  started_at         timestamptz not null default now(),
  finished_at        timestamptz,
  unique (challenge_id, user_id)
);
create index squad_challenge_plays_user_idx on public.squad_challenge_plays (user_id, started_at desc);

create table public.squad_play_answers (
  play_id          uuid not null references public.squad_challenge_plays (id) on delete cascade,
  position         smallint not null check (position >= 1),
  question_id      text not null references public.questions (id) on delete cascade,
  client_answer_id uuid not null,
  answer           text not null default '' check (length(answer) <= 1000),
  correct          boolean not null,
  elapsed_ms       integer not null default 0 check (elapsed_ms >= 0),
  points           integer not null default 0 check (points >= 0),
  answered_at      timestamptz not null default now(),
  primary key (play_id, position),
  unique (play_id, client_answer_id)
);

-- Async answers follow the same anti-leakage timing: the challenge must be
-- open and unexpired, the play must still be going, questions are answered
-- in order, and the server measures the time from when the question was
-- opened. Each correct answer is worth 1000 points.
create function public.squad_play_answer_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  p public.squad_challenge_plays%rowtype;
  c public.squad_challenges%rowtype;
  expected text;
begin
  select * into p from public.squad_challenge_plays where id = new.play_id;
  if not found then
    raise exception 'No such play.' using errcode = 'check_violation';
  end if;
  select * into c from public.squad_challenges where id = p.challenge_id;
  if not found then
    raise exception 'No such challenge.' using errcode = 'check_violation';
  end if;
  if c.status <> 'open' then
    raise exception 'This challenge is not open.' using errcode = 'check_violation';
  end if;
  if c.deadline <= now() then
    raise exception 'This challenge has ended.' using errcode = 'check_violation';
  end if;
  if p.status <> 'playing' then
    raise exception 'This play is not running.' using errcode = 'check_violation';
  end if;
  if p.question_opened_at is null then
    raise exception 'Open the question before answering.' using errcode = 'check_violation';
  end if;
  if new.position <> p.answered_count + 1 then
    raise exception 'Answer the questions in order.' using errcode = 'check_violation';
  end if;
  select question_id into expected
    from public.squad_challenge_questions
    where challenge_id = p.challenge_id and position = new.position;
  if expected is null or expected <> new.question_id then
    raise exception 'That is not the next question.' using errcode = 'check_violation';
  end if;

  new.elapsed_ms := greatest(0,
    floor(extract(epoch from (now() - p.question_opened_at)) * 1000)::integer);
  new.points := case when new.correct then 1000 else 0 end;
  new.answered_at := now();
  return new;
end $$;
create trigger squad_play_answer_guard
  before insert on public.squad_play_answers
  for each row execute function public.squad_play_answer_guard();

-- Update the play's totals and finish it when the last question is answered.
create function public.squad_play_answer_totals() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  last_question boolean;
begin
  select (p.answered_count + 1 >= c.question_count)
    into last_question
    from public.squad_challenge_plays p
    join public.squad_challenges c on c.id = p.challenge_id
    where p.id = new.play_id;
  update public.squad_challenge_plays
    set score = score + new.points,
        correct_count = correct_count + case when new.correct then 1 else 0 end,
        answered_count = answered_count + 1,
        total_time_ms = total_time_ms + new.elapsed_ms,
        question_opened_at = null,
        status = case when last_question then 'finished' else status end,
        finished_at = case when last_question then now() else finished_at end
    where id = new.play_id;
  return new;
end $$;
create trigger squad_play_answer_totals
  after insert on public.squad_play_answers
  for each row execute function public.squad_play_answer_totals();

-- A member is told about a posted or rejected proposal in the app even if
-- they were offline when the owner decided.
create table public.squad_notices (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references auth.users (id) on delete cascade,
  squad_id     uuid not null references public.squads (id) on delete cascade,
  challenge_id uuid references public.squad_challenges (id) on delete cascade,
  kind         text not null check (kind in ('challenge_posted', 'challenge_rejected')),
  created_at   timestamptz not null default now(),
  read_at      timestamptz
);
create index squad_notices_user_idx on public.squad_notices (user_id, created_at desc);

-- ------------------------------------------------------------- moderation

create table public.user_blocks (
  blocker_id uuid not null references auth.users (id) on delete cascade,
  blocked_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index user_blocks_blocked_idx on public.user_blocks (blocked_id);

create table public.user_reports (
  id          uuid primary key default gen_random_uuid(),
  reporter_id uuid references auth.users (id) on delete set null,
  reported_id uuid references auth.users (id) on delete set null,
  source      text not null check (source in ('room', 'squad', 'challenge')),
  source_id   uuid not null,
  reason      text not null check (reason in ('cheating', 'abuse', 'spam', 'impersonation', 'other')),
  note        text not null default '' check (length(note) <= 500),
  status      text not null default 'open' check (status in ('open', 'resolved', 'dismissed')),
  created_at  timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by uuid references auth.users (id) on delete set null
);
create index user_reports_open_idx on public.user_reports (created_at desc) where status = 'open';
-- One open report per person/source; a second attempt is refused.
create unique index user_reports_open_once
  on public.user_reports (reporter_id, reported_id, source, source_id)
  where status = 'open';

-- At most 30 reports a day per person, so the queue cannot be flooded.
create function public.limit_user_reports() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.reporter_id is not null and (
    select count(*) from public.user_reports
    where reporter_id = new.reporter_id
      and created_at > now() - interval '1 day'
  ) >= 30 then
    raise exception 'You have sent many reports today. Try again tomorrow.'
      using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger user_reports_limit before insert on public.user_reports
  for each row execute function public.limit_user_reports();

-- ADMIN. The report queue, newest first, with display names only (no emails).
create function public.admin_list_reports(only_open boolean default true, max_rows integer default 100)
returns table (
  id uuid, created_at timestamptz, source text, source_id uuid, reason text, note text,
  status text, reporter_id uuid, reporter_name text, reported_id uuid, reported_name text
)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Admins only' using errcode = 'insufficient_privilege';
  end if;
  return query
    select r.id, r.created_at, r.source, r.source_id, r.reason, r.note, r.status,
           r.reporter_id, coalesce(rp.display_name, ''),
           r.reported_id, coalesce(tp.display_name, '')
    from public.user_reports r
    left join public.profiles rp on rp.id = r.reporter_id
    left join public.profiles tp on tp.id = r.reported_id
    where not only_open or r.status = 'open'
    order by r.created_at desc
    limit least(greatest(coalesce(max_rows, 100), 1), 500);
end $$;
revoke all on function public.admin_list_reports(boolean, integer) from public, anon;
grant execute on function public.admin_list_reports(boolean, integer) to authenticated;

-- ADMIN. Marks a report resolved or dismissed (or opens it again).
create function public.admin_resolve_report(report_id uuid, decision text default 'resolved')
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Admins only' using errcode = 'insufficient_privilege';
  end if;
  if decision not in ('open', 'resolved', 'dismissed') then
    raise exception 'Unknown report decision %', decision;
  end if;
  update public.user_reports
    set status = decision,
        resolved_at = case when decision = 'open' then null else now() end,
        resolved_by = case when decision = 'open' then null else auth.uid() end
    where id = report_id;
  if not found then
    raise exception 'No such report.';
  end if;
end $$;
revoke all on function public.admin_resolve_report(uuid, text) from public, anon;
grant execute on function public.admin_resolve_report(uuid, text) to authenticated;

-- ---------------------------------------------- Realtime channel permission

-- True while the signed-in caller is an active member of the room.
create function public.arena_is_room_member(room uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.arena_room_players p
    where p.room_id = room and p.user_id = auth.uid() and p.left_at is null
  );
$$;
revoke all on function public.arena_is_room_member(uuid) from public, anon;
grant execute on function public.arena_is_room_member(uuid) to authenticated, service_role;

create function public.arena_is_squad_member(squad uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.squad_members m
    where m.squad_id = squad and m.user_id = auth.uid()
  );
$$;
revoke all on function public.arena_is_squad_member(uuid) from public, anon;
grant execute on function public.arena_is_squad_member(uuid) to authenticated, service_role;

-- Private Realtime channel names:
--   arena:room:<uuid>    members of that room
--   arena:squad:<uuid>   members of that squad
--   arena:user:<uuid>    that user only
-- Broadcast payloads carry no question text or answers; clients fetch
-- state over HTTPS when a signal arrives or after reconnecting.
create function public.arena_realtime_can_read(channel text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  ident text;
  uuid_pattern constant text :=
    '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
begin
  if me is null or channel is null then
    return false;
  end if;
  if channel like 'arena:room:%' then
    ident := substr(channel, length('arena:room:') + 1);
    if ident ~* uuid_pattern then
      return public.arena_is_room_member(ident::uuid);
    end if;
  elsif channel like 'arena:squad:%' then
    ident := substr(channel, length('arena:squad:') + 1);
    if ident ~* uuid_pattern then
      return public.arena_is_squad_member(ident::uuid);
    end if;
  elsif channel like 'arena:user:%' then
    ident := substr(channel, length('arena:user:') + 1);
    if ident ~* uuid_pattern then
      return ident::uuid = me;
    end if;
  end if;
  return false;
end $$;
revoke all on function public.arena_realtime_can_read(text) from public, anon;
grant execute on function public.arena_realtime_can_read(text) to authenticated, service_role;

-- Only the server sends broadcasts (no INSERT policy for clients); signed-in
-- users may receive broadcasts on channels they belong to. Supabase's
-- realtime.messages table already has RLS enabled, so never ALTER it here.
create policy "arena members receive private broadcasts"
  on realtime.messages
  for select
  to authenticated
  using (
    extension = 'broadcast'
    and public.arena_realtime_can_read(realtime.topic())
  );

-- --------------------------------------------------- account leaving & cleanup

-- Deleting an account hands each owned squad to the earliest remaining
-- member, or removes the squad when nobody is left.
create function public.arena_account_leaving() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s record;
  next_owner uuid;
begin
  for s in select id from public.squads where owner_id = old.id loop
    select m.user_id into next_owner
      from public.squad_members m
      where m.squad_id = s.id and m.user_id <> old.id
      order by m.joined_at, m.user_id
      limit 1;
    if next_owner is null then
      delete from public.squads where id = s.id;
    else
      update public.squad_members set role = 'member'
        where squad_id = s.id and user_id = old.id;
      update public.squad_members set role = 'owner'
        where squad_id = s.id and user_id = next_owner;
      update public.squads set owner_id = next_owner
        where id = s.id;
    end if;
  end loop;
  return old;
end $$;
create trigger arena_account_leaving
  before delete on auth.users
  for each row execute function public.arena_account_leaving();

-- SERVER ONLY. Expires stale lobbies/games/challenges and deletes finished
-- rooms after the retention window. Safe to call on a schedule or lazily.
create function public.arena_cleanup() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  lobby_expired integer;
  live_expired integer;
  challenges_expired integer;
  rooms_deleted integer;
  retention interval;
begin
  retention := make_interval(mins => greatest(coalesce(
    (select (value #>> '{}')::integer from public.app_config
      where key = 'arena_retention_minutes'), 30), 1));

  update public.arena_rooms
    set status = 'expired', finished_at = coalesce(finished_at, expires_at)
    where status = 'lobby' and expires_at <= now();
  get diagnostics lobby_expired = row_count;

  update public.arena_rooms
    set status = 'expired', finished_at = coalesce(finished_at, expires_at)
    where status = 'playing' and expires_at <= now();
  get diagnostics live_expired = row_count;

  update public.squad_challenges
    set status = 'expired', closed_at = coalesce(closed_at, deadline)
    where status in ('pending', 'open') and deadline <= now();
  get diagnostics challenges_expired = row_count;

  delete from public.arena_rooms
    where status in ('finished', 'cancelled', 'expired')
      and coalesce(finished_at, expires_at) <= now() - retention;
  get diagnostics rooms_deleted = row_count;

  return jsonb_build_object(
    'lobby_expired', lobby_expired,
    'live_expired', live_expired,
    'challenges_expired', challenges_expired,
    'rooms_deleted', rooms_deleted
  );
end $$;
revoke all on function public.arena_cleanup() from public, anon, authenticated;
grant execute on function public.arena_cleanup() to service_role;

-- ------------------------------------------------------------- RLS & grants
-- No direct client access to any Arena table: the API server is the only
-- reader/writer. The realtime policy above only checks channel membership
-- through the narrow security-definer helpers.

alter table public.arena_rooms             enable row level security;
alter table public.arena_room_topics       enable row level security;
alter table public.arena_room_questions    enable row level security;
alter table public.arena_room_players      enable row level security;
alter table public.arena_room_answers      enable row level security;
alter table public.squads                  enable row level security;
alter table public.squad_members           enable row level security;
alter table public.squad_challenges        enable row level security;
alter table public.squad_challenge_topics  enable row level security;
alter table public.squad_challenge_questions enable row level security;
alter table public.squad_challenge_plays   enable row level security;
alter table public.squad_play_answers      enable row level security;
alter table public.squad_notices           enable row level security;
alter table public.user_blocks             enable row level security;
alter table public.user_reports            enable row level security;

revoke all on
  public.arena_rooms, public.arena_room_topics, public.arena_room_questions,
  public.arena_room_players, public.arena_room_answers,
  public.squads, public.squad_members, public.squad_challenges,
  public.squad_challenge_topics, public.squad_challenge_questions,
  public.squad_challenge_plays, public.squad_play_answers,
  public.squad_notices, public.user_blocks, public.user_reports
  from public, anon, authenticated;

grant select, insert, update, delete on
  public.arena_rooms, public.arena_room_topics, public.arena_room_questions,
  public.arena_room_players, public.arena_room_answers,
  public.squads, public.squad_members, public.squad_challenges,
  public.squad_challenge_topics, public.squad_challenge_questions,
  public.squad_challenge_plays, public.squad_play_answers,
  public.squad_notices, public.user_blocks, public.user_reports
  to service_role;
