-- BrainWake database, part 30: the server side of Arena live rooms
-- (Challenge).
--
-- Like 0029_arena_squads.sql these functions are called ONLY by the API
-- server with the secret key. They check membership/ownership, do the
-- whole change in one transaction and return display names only.
--
-- The API server marks typed answers using arena_room_answer_key(); the
-- database measures elapsed time, applies the one-second network grace
-- and awards points. A question is handed out one at a time while it is
-- live and the answer key is never part of a question payload.

-- ------------------------------------------------------------- helpers

-- One room with everything a current member may see. Never includes an
-- answer key for an unanswered (or not-yet-revealed) question.
create function public.arena_room_state(viewer uuid, room uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  mine public.arena_room_players%rowtype;
  answer_row public.arena_room_answers%rowtype;
  q public.questions%rowtype;
  ended boolean;
  show_scores boolean;
  answered_current boolean := false;
  players_json jsonb;
  question_json jsonb := null;
  answer_json jsonb := null;
  results_json jsonb := '[]'::jsonb;
begin
  select * into r from public.arena_rooms where id = room;
  if not found then
    return null;
  end if;
  ended := r.status in ('finished', 'cancelled', 'expired');
  show_scores := ended or r.reveal_mode = 'each';

  select * into mine from public.arena_room_players p
    where p.room_id = room and p.user_id = viewer;
  if mine.user_id is not null and r.status = 'playing' then
    answered_current := exists (
      select 1 from public.arena_room_answers a
      where a.room_id = room and a.user_id = viewer
        and a.position = r.current_index);
  end if;

  select coalesce(jsonb_agg(
      jsonb_build_object(
        'user_id', p.user_id,
        'display_name', coalesce(public.arena_display_name(p.user_id), 'Learner'),
        'is_host', p.user_id = r.host_id,
        'is_you', p.user_id = viewer,
        'joined_at', p.joined_at,
        'left', p.left_at is not null,
        'answered_current', case when r.status = 'playing' then exists (
          select 1 from public.arena_room_answers a
          where a.room_id = room and a.user_id = p.user_id
            and a.position = r.current_index)
          else false end
      ) || case when show_scores then jsonb_build_object(
        'score', p.score,
        'correct_count', p.correct_count,
        'answered_count', p.answered_count,
        'total_time_ms', p.total_time_ms
      ) else '{}'::jsonb end
      order by (p.user_id = r.host_id) desc, p.joined_at, p.user_id
    ), '[]'::jsonb)
    into players_json
  from public.arena_room_players p
  where p.room_id = room;

  if r.status = 'playing' and mine.user_id is not null
     and mine.left_at is null and not answered_current then
    select qq.* into q
      from public.arena_room_questions rq
      join public.questions qq on qq.id = rq.question_id
      where rq.room_id = room and rq.position = r.current_index;
    if found then
      question_json := jsonb_build_object(
        'position', r.current_index,
        'id', q.id,
        'type', q.type,
        'text', q.text,
        'options', q.options,
        'image_path', q.image_path
      );
    end if;
  elsif r.status = 'playing' and mine.user_id is not null and answered_current then
    select a.* into answer_row from public.arena_room_answers a
      where a.room_id = room and a.user_id = viewer
        and a.position = r.current_index;
    if found then
      answer_json := jsonb_build_object(
        'position', answer_row.position,
        'question_id', answer_row.question_id,
        'answered_at', answer_row.answered_at,
        'submitted', true
      );
      if show_scores then
        select qq.* into q from public.questions qq where qq.id = answer_row.question_id;
        answer_json := answer_json || jsonb_build_object(
          'answer', answer_row.answer,
          'correct', answer_row.correct,
          'elapsed_ms', answer_row.elapsed_ms,
          'points', answer_row.points,
          'correct_answer', q.answer,
          'alt_answers', q.alt_answers,
          'explanation', q.explanation
        );
      end if;
    end if;
  end if;

  if ended then
    select coalesce(jsonb_agg(row_json
        order by sort_score desc, sort_time asc, sort_name asc, sort_id asc), '[]'::jsonb)
      into results_json
    from (
      select p.score as sort_score,
             p.total_time_ms as sort_time,
             lower(coalesce(public.arena_display_name(p.user_id), 'Learner')) as sort_name,
             p.user_id as sort_id,
             jsonb_build_object(
               'rank', rank() over (order by p.score desc),
               'user_id', p.user_id,
               'display_name', coalesce(public.arena_display_name(p.user_id), 'Learner'),
               'is_you', p.user_id = viewer,
               'score', p.score,
               'correct_count', p.correct_count,
               'answered_count', p.answered_count,
               'total_time_ms', p.total_time_ms,
               'left', p.left_at is not null
             ) as row_json
      from public.arena_room_players p
      where p.room_id = room
    ) ranked;
  end if;

  return jsonb_build_object(
    'room', jsonb_build_object(
      'id', r.id,
      'code', r.code,
      'host_id', r.host_id,
      'host_name', coalesce(public.arena_display_name(r.host_id), 'Learner'),
      'status', r.status,
      'question_count', r.question_count,
      'seconds_per_question', r.seconds_per_question,
      'reveal_mode', r.reveal_mode,
      'uses_premium', r.uses_premium,
      'current_index', r.current_index,
      'question_started_at', r.question_started_at,
      'question_deadline', r.question_deadline,
      'expires_at', r.expires_at,
      'started_at', r.started_at,
      'finished_at', r.finished_at,
      'created_at', r.created_at,
      'is_host', r.host_id = viewer,
      'server_time', now()
    ),
    'players', players_json,
    'you', case when mine.user_id is null then null else
      jsonb_build_object(
        'user_id', mine.user_id,
        'left', mine.left_at is not null,
        'answered_current', answered_current
      ) || case when show_scores then jsonb_build_object(
        'score', mine.score,
        'correct_count', mine.correct_count,
        'answered_count', mine.answered_count,
        'total_time_ms', mine.total_time_ms
      ) else '{}'::jsonb end
    end,
    'question', question_json,
    'your_answer', answer_json,
    'results', results_json
  );
end $$;
revoke all on function public.arena_room_state(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_room_state(uuid, uuid) to service_role;

-- Move a room along its timeline: expire a stale lobby, follow the live
-- countdown (holding each question for one second of network grace), or
-- finish a game that has run out of questions. Locks the room row.
create function public.arena_sync_room(room_id uuid) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  total_secs integer;
  elapsed numeric;
  next_index integer;
  next_open timestamptz;
  next_close timestamptz;
begin
  select * into r from public.arena_rooms where id = room_id for update;
  if not found then
    return;
  end if;

  if r.status = 'lobby' then
    if r.expires_at <= now() then
      update public.arena_rooms
        set status = 'expired', finished_at = coalesce(finished_at, expires_at)
        where id = r.id;
    end if;
    return;
  end if;

  if r.status <> 'playing' or r.started_at is null then
    return;
  end if;

  total_secs := r.question_count * r.seconds_per_question;
  elapsed := extract(epoch from (now() - r.started_at));
  if elapsed < 0 then
    elapsed := 0;
  end if;

  if elapsed >= total_secs + 1 or r.expires_at <= now() then
    update public.arena_rooms
      set status = 'finished',
          question_started_at = coalesce(question_started_at, r.started_at),
          question_deadline = coalesce(question_deadline,
            r.started_at + make_interval(secs => total_secs)),
          finished_at = coalesce(finished_at,
            least(now(), r.started_at + make_interval(secs => total_secs) + interval '1 second'))
      where id = r.id and status = 'playing';
    return;
  end if;

  -- Hold the previous question for one second after its deadline so a
  -- slow answer inside the grace window still targets the live position.
  next_index := greatest(1,
    floor((elapsed - 1) / r.seconds_per_question)::integer + 1);
  if next_index > r.question_count then
    next_index := r.question_count;
  end if;
  next_open := r.started_at + make_interval(secs => (next_index - 1) * r.seconds_per_question);
  next_close := r.started_at + make_interval(secs => next_index * r.seconds_per_question);

  update public.arena_rooms
    set current_index = next_index,
        question_started_at = next_open,
        question_deadline = next_close
    where id = r.id
      and (current_index <> next_index
        or question_started_at is distinct from next_open
        or question_deadline is distinct from next_close);
end $$;
revoke all on function public.arena_sync_room(uuid) from public, anon, authenticated;
grant execute on function public.arena_sync_room(uuid) to service_role;

-- ------------------------------------------------------------------ rooms

create function public.arena_create_room(
  actor uuid,
  topics text[] default null,
  units text[] default null,
  question_count integer default null,
  seconds_per_question integer default null,
  reveal_mode text default 'each'
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  given_topics text[];
  given_units text[];
  clean_topics text[];
  max_q integer := least(greatest(public.arena_config_int('arena_max_questions', 20), 1), 50);
  min_sec integer := least(greatest(public.arena_config_int('arena_min_seconds', 5), 1), 120);
  max_sec integer := least(greatest(public.arena_config_int('arena_max_seconds', 120), 1), 300);
  max_rooms integer := least(greatest(public.arena_config_int('arena_max_live_rooms', 15), 1), 100);
  lobby_min integer := least(greatest(public.arena_config_int('arena_lobby_minutes', 30), 1), 1440);
  available integer;
  live_rooms integer;
  new_id uuid;
  new_code text;
  attempt integer;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  -- Checked on every create call, not just when the app showed the form.
  if not public.account_is_paid(actor) then
    raise exception 'Live rooms need a paid plan.' using errcode = '42501';
  end if;
  if question_count is null or question_count < 1 or question_count > max_q then
    raise exception 'Choose between 1 and % questions.', max_q using errcode = '23514';
  end if;
  if max_sec < min_sec then
    max_sec := min_sec;
  end if;
  if seconds_per_question is null
     or seconds_per_question < min_sec or seconds_per_question > max_sec then
    raise exception 'Choose % to % seconds per question.', min_sec, max_sec
      using errcode = '23514';
  end if;
  if reveal_mode is null or reveal_mode not in ('each', 'end') then
    raise exception 'Choose to reveal each answer or at the end.' using errcode = '23514';
  end if;

  select coalesce(array_agg(distinct x order by x), '{}'::text[]) into given_topics
    from (select trim(coalesce(t, '')) as x
          from unnest(coalesce(arena_create_room.topics, '{}'::text[])) t
          where trim(coalesce(t, '')) <> '') s;
  select coalesce(array_agg(distinct x order by x), '{}'::text[]) into given_units
    from (select trim(coalesce(u, '')) as x
          from unnest(coalesce(arena_create_room.units, '{}'::text[])) u
          where trim(coalesce(u, '')) <> '') s;
  if cardinality(given_topics) = 0 and cardinality(given_units) = 0 then
    raise exception 'Choose at least one topic.' using errcode = '23514';
  end if;
  if exists (select 1 from unnest(given_topics) x
             where not exists (
               select 1 from public.topics t where t.id = x and t.deleted_at is null)) then
    raise exception 'One of the chosen topics is not available.' using errcode = '23514';
  end if;
  if exists (select 1 from unnest(given_units) x
             where not exists (
               select 1 from public.units u where u.id = x and u.deleted_at is null)) then
    raise exception 'One of the chosen units is not available.' using errcode = '23514';
  end if;

  select coalesce(array_agg(distinct t.id order by t.id), '{}'::text[]) into clean_topics
    from public.topics t
    where t.deleted_at is null
      and (t.id = any(given_topics) or t.unit_id = any(given_units));
  if cardinality(clean_topics) < 1 then
    raise exception 'Those topics have no questions ready for Arena.' using errcode = '23514';
  end if;
  if cardinality(clean_topics) > 50 then
    raise exception 'Choose at most 50 topics per room.' using errcode = '23514';
  end if;

  select count(*) into available
    from public.questions q
    where q.topic_id = any(clean_topics)
      and q.status = 'published' and q.deleted_at is null and not q.long_answer;
  if available < question_count then
    raise exception 'Those topics have only % questions ready for Arena.', available
      using errcode = '23514';
  end if;

  -- Drop stale rooms before counting against the live-room budget.
  perform public.arena_cleanup();
  select count(*) into live_rooms
    from public.arena_rooms
    where status in ('lobby', 'playing') and expires_at > now();
  if live_rooms >= max_rooms then
    raise exception 'There are too many live rooms right now. Try again shortly.'
      using errcode = '55000';
  end if;

  for attempt in 1..20 loop
    new_code := public.arena_new_code();
    begin
      insert into public.arena_rooms
        (code, host_id, question_count, seconds_per_question, reveal_mode,
         uses_premium, expires_at)
      values
        (new_code, actor, question_count, seconds_per_question, reveal_mode,
         false, now() + make_interval(mins => lobby_min))
      returning id into new_id;
      exit;
    exception when unique_violation then
      if attempt = 20 then
        raise exception 'Could not make a new room code. Try again.' using errcode = '55000';
      end if;
    end;
  end loop;

  insert into public.arena_room_topics (room_id, topic_id)
  select new_id, t from unnest(clean_topics) t;

  insert into public.arena_room_questions (room_id, position, question_id)
  select new_id, (row_number() over ())::smallint, picked.id
    from (
      select q.id
      from public.questions q
      where q.topic_id = any(clean_topics)
        and q.status = 'published' and q.deleted_at is null and not q.long_answer
      order by random()
      limit question_count
    ) picked;

  update public.arena_rooms r
    set uses_premium = exists (
      select 1
      from public.arena_room_questions rq
      join public.questions q on q.id = rq.question_id
      join public.topics t on t.id = q.topic_id
      where rq.room_id = r.id and t.access = 'paid')
    where r.id = new_id;

  insert into public.arena_room_players (room_id, user_id)
  values (new_id, actor);

  return public.arena_room_state(actor, new_id);
end $$;
revoke all on function public.arena_create_room(uuid, text[], text[], integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.arena_create_room(uuid, text[], text[], integer, integer, text)
  to service_role;

create function public.arena_join_room(actor uuid, code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  clean_code text := upper(regexp_replace(coalesce(code, ''), '[^A-Za-z0-9]', '', 'g'));
  r public.arena_rooms%rowtype;
  mine public.arena_room_players%rowtype;
  cap integer;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  if clean_code !~ '^[ACDEFHJKMNPRTUVWXY34679]{6}$' then
    raise exception 'Enter the 6-character room code.' using errcode = '23514';
  end if;

  select * into r from public.arena_rooms where public.arena_rooms.code = clean_code;
  if not found then
    raise exception 'No room has that code.' using errcode = 'P0002';
  end if;
  perform public.arena_sync_room(r.id);
  select * into r from public.arena_rooms where id = r.id for update;

  select * into mine from public.arena_room_players p
    where p.room_id = r.id and p.user_id = actor;
  if mine.user_id is not null and mine.left_at is null then
    return public.arena_room_state(actor, r.id);
  end if;

  if r.status = 'lobby' and r.expires_at <= now() then
    update public.arena_rooms
      set status = 'expired', finished_at = coalesce(finished_at, expires_at)
      where id = r.id;
    r.status := 'expired';
  end if;

  if mine.user_id is not null then
    if r.status <> 'lobby' then
      raise exception 'You already left this game.' using errcode = '23514';
    end if;
    if exists (
      select 1
      from public.arena_room_players p
      join public.user_blocks b
        on (b.blocker_id = p.user_id and b.blocked_id = actor)
        or (b.blocker_id = actor and b.blocked_id = p.user_id)
      where p.room_id = r.id and p.left_at is null and p.user_id <> actor
    ) then
      raise exception 'Someone in this room has blocked you.' using errcode = '23514';
    end if;
    cap := least(greatest(public.arena_config_int('arena_room_max_players', 10), 1), 100);
    if (select count(*) from public.arena_room_players p
        where p.room_id = r.id and p.left_at is null) >= cap then
      raise exception 'This room is full (at most % players).', cap using errcode = '23514';
    end if;
    update public.arena_room_players
      set left_at = null, joined_at = now(), last_seen_at = now()
      where room_id = r.id and user_id = actor;
    return public.arena_room_state(actor, r.id);
  end if;

  if r.status = 'playing' then
    raise exception 'This game has already started.' using errcode = '23514';
  elsif r.status = 'finished' then
    raise exception 'This room has ended.' using errcode = '23514';
  elsif r.status = 'cancelled' then
    raise exception 'This room was cancelled.' using errcode = '23514';
  elsif r.status = 'expired' then
    raise exception 'This room has expired.' using errcode = '23514';
  end if;

  insert into public.arena_room_players (room_id, user_id)
  values (r.id, actor);
  return public.arena_room_state(actor, r.id);
end $$;
revoke all on function public.arena_join_room(uuid, text) from public, anon, authenticated;
grant execute on function public.arena_join_room(uuid, text) to service_role;

create function public.arena_get_room(actor uuid, room uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
begin
  select * into r from public.arena_rooms where id = room;
  if not found then
    raise exception 'No such room.' using errcode = 'P0002';
  end if;
  perform public.arena_sync_room(r.id);
  if not exists (
    select 1 from public.arena_room_players p
    where p.room_id = room and p.user_id = actor and p.left_at is null
  ) then
    raise exception 'You are not in this room.' using errcode = '42501';
  end if;
  update public.arena_room_players
    set last_seen_at = now()
    where room_id = room and user_id = actor;
  return public.arena_room_state(actor, room);
end $$;
revoke all on function public.arena_get_room(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_get_room(uuid, uuid) to service_role;

create function public.arena_list_rooms(actor uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  result jsonb;
  rid uuid;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  for rid in
    select r.id
    from public.arena_room_players p
    join public.arena_rooms r on r.id = p.room_id
    where p.user_id = actor and p.left_at is null
    order by r.created_at desc, r.id
    limit 20
  loop
    perform public.arena_sync_room(rid);
  end loop;

  select coalesce(jsonb_agg(row_json order by created_at desc, room_id), '[]'::jsonb)
    into result
  from (
    select r.created_at, r.id as room_id,
      jsonb_build_object(
        'id', r.id,
        'code', r.code,
        'host_id', r.host_id,
        'host_name', coalesce(public.arena_display_name(r.host_id), 'Learner'),
        'status', r.status,
        'question_count', r.question_count,
        'seconds_per_question', r.seconds_per_question,
        'reveal_mode', r.reveal_mode,
        'uses_premium', r.uses_premium,
        'current_index', r.current_index,
        'expires_at', r.expires_at,
        'started_at', r.started_at,
        'finished_at', r.finished_at,
        'created_at', r.created_at,
        'is_host', r.host_id = actor,
        'is_member', true,
        'player_count', (
          select count(*) from public.arena_room_players x
          where x.room_id = r.id and x.left_at is null),
        'your_score', p.score,
        'your_answered', p.answered_count
      ) as row_json
    from public.arena_room_players p
    join public.arena_rooms r on r.id = p.room_id
    where p.user_id = actor and p.left_at is null
    order by r.created_at desc
    limit 20
  ) rows;
  return jsonb_build_object('rooms', result);
end $$;
revoke all on function public.arena_list_rooms(uuid) from public, anon, authenticated;
grant execute on function public.arena_list_rooms(uuid) to service_role;

create function public.arena_start_room(actor uuid, room uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  started timestamptz := now();
  total_secs integer;
begin
  select * into r from public.arena_rooms where id = room for update;
  if not found then
    raise exception 'No such room.' using errcode = 'P0002';
  end if;
  if not exists (
    select 1 from public.arena_room_players p
    where p.room_id = room and p.user_id = actor and p.left_at is null
  ) then
    raise exception 'You are not in this room.' using errcode = '42501';
  end if;
  if r.host_id <> actor then
    raise exception 'Only the host can start the room.' using errcode = '42501';
  end if;
  if r.status = 'lobby' and r.expires_at <= now() then
    update public.arena_rooms
      set status = 'expired', finished_at = coalesce(finished_at, expires_at)
      where id = r.id;
    raise exception 'This room has expired.' using errcode = '23514';
  end if;
  if r.status = 'playing' then
    raise exception 'This game has already started.' using errcode = '55000';
  end if;
  if r.status <> 'lobby' then
    raise exception 'This room has ended.' using errcode = '23514';
  end if;

  total_secs := r.question_count * r.seconds_per_question;
  update public.arena_rooms
    set status = 'playing',
        current_index = 1,
        started_at = started,
        question_started_at = started,
        question_deadline = started + make_interval(secs => r.seconds_per_question),
        finished_at = null,
        expires_at = started + make_interval(secs => total_secs) + interval '1 second'
    where id = r.id;
  return public.arena_room_state(actor, r.id);
end $$;
revoke all on function public.arena_start_room(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_start_room(uuid, uuid) to service_role;

create function public.arena_leave_room(actor uuid, room uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  mine public.arena_room_players%rowtype;
  ended boolean := false;
begin
  select * into r from public.arena_rooms where id = room for update;
  if not found then
    raise exception 'No such room.' using errcode = 'P0002';
  end if;
  select * into mine from public.arena_room_players p
    where p.room_id = room and p.user_id = actor for update;
  if not found or mine.left_at is not null then
    raise exception 'You are not in this room.' using errcode = '42501';
  end if;

  -- A room never runs without its host: leaving ends it.
  if r.host_id = actor and r.status in ('lobby', 'playing') then
    update public.arena_rooms
      set status = 'cancelled', finished_at = coalesce(finished_at, now())
      where id = r.id;
    r.status := 'cancelled';
    ended := true;
  end if;
  update public.arena_room_players
    set left_at = now()
    where room_id = r.id and user_id = actor;
  return jsonb_build_object(
    'left', true,
    'room_ended', ended,
    'status', r.status
  );
end $$;
revoke all on function public.arena_leave_room(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_leave_room(uuid, uuid) to service_role;

-- ------------------------------------------------ live question delivery

create function public.arena_room_question(actor uuid, room uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  q public.questions%rowtype;
  has_answered boolean := false;
  has_question boolean := false;
begin
  select * into r from public.arena_rooms where id = room;
  if not found then
    raise exception 'No such room.' using errcode = 'P0002';
  end if;
  perform public.arena_sync_room(r.id);
  if not exists (
    select 1 from public.arena_room_players p
    where p.room_id = room and p.user_id = actor and p.left_at is null
  ) then
    raise exception 'You are not in this room.' using errcode = '42501';
  end if;
  select * into r from public.arena_rooms where id = room;

  if r.status = 'playing' then
    has_answered := exists (
      select 1 from public.arena_room_answers a
      where a.room_id = room and a.user_id = actor
        and a.position = r.current_index);
    if not has_answered then
      select qq.* into q
        from public.arena_room_questions rq
        join public.questions qq on qq.id = rq.question_id
        where rq.room_id = room and rq.position = r.current_index;
      has_question := found;
    end if;
  end if;

  return jsonb_build_object(
    'status', r.status,
    'finished', r.status in ('finished', 'cancelled', 'expired'),
    'started', r.status = 'playing',
    'question_count', r.question_count,
    'position', r.current_index,
    'answered', has_answered,
    'question_started_at', r.question_started_at,
    'deadline', r.question_deadline,
    'server_time', now(),
    'question', case when has_question then jsonb_build_object(
      'position', r.current_index,
      'id', q.id,
      'type', q.type,
      'text', q.text,
      'options', q.options,
      'image_path', q.image_path
    ) else null end
  );
end $$;
revoke all on function public.arena_room_question(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_room_question(uuid, uuid) to service_role;

-- API-only answer key for the live question (or for an idempotent retry
-- by client_answer_id). Refused after the player leaves.
create function public.arena_room_answer_key(
  actor uuid,
  room uuid,
  client_answer_id uuid default null
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  saved public.arena_room_answers%rowtype;
  q public.questions%rowtype;
begin
  select * into r from public.arena_rooms where id = room;
  if not found then
    raise exception 'No such room.' using errcode = 'P0002';
  end if;
  if not exists (
    select 1 from public.arena_room_players p
    where p.room_id = room and p.user_id = actor and p.left_at is null
  ) then
    raise exception 'You are not in this room.' using errcode = '42501';
  end if;

  if client_answer_id is not null then
    select a.* into saved from public.arena_room_answers a
      where a.room_id = room and a.user_id = actor
        and a.client_answer_id = arena_room_answer_key.client_answer_id;
    if found then
      select qq.* into q from public.questions qq where qq.id = saved.question_id;
      if not found then
        raise exception 'That question is unavailable.' using errcode = '55000';
      end if;
      return jsonb_build_object(
        'question_id', q.id, 'type', q.type, 'answer', q.answer,
        'alt_answers', q.alt_answers, 'explanation', q.explanation
      );
    end if;
  end if;

  perform public.arena_sync_room(r.id);
  select * into r from public.arena_rooms where id = room;
  if r.status <> 'playing' then
    raise exception 'This game is not running.' using errcode = '23514';
  end if;
  if exists (
    select 1 from public.arena_room_answers a
    where a.room_id = room and a.user_id = actor
      and a.position = r.current_index
  ) then
    raise exception 'You have already answered that question.' using errcode = '23514';
  end if;
  select qq.* into q
    from public.arena_room_questions rq
    join public.questions qq on qq.id = rq.question_id
    where rq.room_id = room and rq.position = r.current_index;
  if not found then
    raise exception 'That question is unavailable.' using errcode = '55000';
  end if;
  return jsonb_build_object(
    'question_id', q.id,
    'type', q.type,
    'answer', q.answer,
    'alt_answers', q.alt_answers,
    'explanation', q.explanation
  );
end $$;
revoke all on function public.arena_room_answer_key(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_room_answer_key(uuid, uuid, uuid) to service_role;

create function public.arena_answer_room_question(
  actor uuid,
  room uuid,
  question_id text,
  answer text,
  correct boolean,
  client_answer_id uuid
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.arena_rooms%rowtype;
  answered public.arena_room_answers%rowtype;
  q public.questions%rowtype;
begin
  if client_answer_id is null then
    raise exception 'The answer needs an id.' using errcode = '23514';
  end if;
  if char_length(coalesce(answer, '')) > 1000 then
    raise exception 'Keep the answer to 1000 characters.' using errcode = '23514';
  end if;
  select * into r from public.arena_rooms where id = room;
  if not found then
    raise exception 'No such room.' using errcode = 'P0002';
  end if;
  if not exists (
    select 1 from public.arena_room_players p
    where p.room_id = room and p.user_id = actor and p.left_at is null
  ) then
    raise exception 'You are not in this room.' using errcode = '42501';
  end if;

  -- A retry after a dropped connection returns the saved result, even if
  -- the question closed or the room finished since.
  select ar.* into answered from public.arena_room_answers ar
    where ar.room_id = room and ar.user_id = actor
      and ar.client_answer_id = arena_answer_room_question.client_answer_id;
  if not found then
    perform public.arena_sync_room(r.id);
    select * into r from public.arena_rooms where id = room for update;
    if r.status <> 'playing' then
      raise exception 'This game is not running.' using errcode = '23514';
    end if;
    if not exists (
      select 1 from public.arena_room_questions rq
      where rq.room_id = room and rq.position = r.current_index
        and rq.question_id = arena_answer_room_question.question_id
    ) then
      raise exception 'That is not the live question.' using errcode = '23514';
    end if;
    insert into public.arena_room_answers
      (room_id, user_id, position, question_id, client_answer_id,
       answer, correct)
    values
      (room, actor, r.current_index, question_id, client_answer_id,
       coalesce(answer, ''), coalesce(correct, false))
    returning * into answered;
    select * into r from public.arena_rooms where id = room;
  else
    select * into r from public.arena_rooms where id = room;
  end if;

  select qq.* into q from public.questions qq where qq.id = answered.question_id;
  return jsonb_build_object(
    'reveal_mode', r.reveal_mode,
    'room_status', r.status,
    'finished', r.status in ('finished', 'cancelled', 'expired'),
    'answer', jsonb_build_object(
      'position', answered.position,
      'question_id', answered.question_id,
      'answered_at', answered.answered_at,
      'submitted', true,
      'answer', answered.answer,
      'correct', answered.correct,
      'elapsed_ms', answered.elapsed_ms,
      'points', answered.points,
      'correct_answer', q.answer,
      'alt_answers', q.alt_answers,
      'explanation', q.explanation
    )
  );
end $$;
revoke all on function public.arena_answer_room_question(uuid, uuid, text, text, boolean, uuid)
  from public, anon, authenticated;
grant execute on function public.arena_answer_room_question(uuid, uuid, text, text, boolean, uuid)
  to service_role;
