-- BrainWake database, part 29: the server side of Arena squads.
--
-- These functions are called by the API server with the secret key. Like
-- the Arena tables, they are NOT granted to anon or authenticated: a phone
-- cannot call them directly. Each takes the acting account's id, checks
-- membership/ownership, and does the whole change in one transaction.
--
-- Nothing here returns emails or typed answers. Boards return display names
-- and aggregate study figures only. A member who leaves has their squad
-- challenge results and squad notices removed.

-- A random 6-character code from the easy-to-read-aloud alphabet.
create function public.arena_new_code() returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  alphabet constant text := 'ACDEFHJKMNPRTUVWXY34679';
  bytes bytea := uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid());
  result text := '';
  i integer;
begin
  for i in 0..5 loop
    result := result || substr(alphabet, 1 + (get_byte(bytes, i) % length(alphabet)), 1);
  end loop;
  return result;
end $$;
revoke all on function public.arena_new_code() from public, anon, authenticated;
grant execute on function public.arena_new_code() to service_role;

-- A whole-number server setting, or the fallback if missing/unreadable.
create function public.arena_config_int(setting text, fallback integer) returns integer
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select case
        when (value #>> '{}') ~ '^-?[0-9]+$' then (value #>> '{}')::integer
      end
      from public.app_config where key = setting),
    fallback);
$$;
revoke all on function public.arena_config_int(text, integer) from public, anon, authenticated;
grant execute on function public.arena_config_int(text, integer) to service_role;

-- What the caller may do and the limits the app should show. Limits come
-- from app_config so the owner can change them without a new app build.
create function public.arena_status(actor uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  paid boolean;
  units boolean;
  tz text;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  paid := public.account_is_paid(actor);
  units := public.account_has_premium_units(actor);
  tz := coalesce(nullif((
    select value #>> '{}' from public.app_config where key = 'arena_timezone'), ''),
    'Africa/Nairobi');
  return jsonb_build_object(
    'can_host', paid,
    'premium_questions', units,
    'room_max_players', least(greatest(public.arena_config_int('arena_room_max_players', 10), 1), 100),
    'max_live_rooms', least(greatest(public.arena_config_int('arena_max_live_rooms', 15), 1), 100),
    'lobby_minutes', least(greatest(public.arena_config_int('arena_lobby_minutes', 30), 1), 1440),
    'retention_minutes', least(greatest(public.arena_config_int('arena_retention_minutes', 30), 1), 1440),
    'max_questions', least(greatest(public.arena_config_int('arena_max_questions', 20), 1), 50),
    'min_seconds', least(greatest(public.arena_config_int('arena_min_seconds', 5), 1), 120),
    'max_seconds', least(greatest(public.arena_config_int('arena_max_seconds', 120), 1), 300),
    'squad_max_members', least(greatest(public.arena_config_int('squad_max_members', 30), 2), 100),
    'squad_min_answers', least(greatest(public.arena_config_int('squad_min_answers', 10), 1), 1000),
    'timezone', tz,
    'code_alphabet', 'ACDEFHJKMNPRTUVWXY34679'
  );
end $$;
revoke all on function public.arena_status(uuid) from public, anon, authenticated;
grant execute on function public.arena_status(uuid) to service_role;

-- --------------------------------------------------------- shared helpers

-- A member's display name, never their email.
create function public.arena_display_name(who uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(nullif(trim(display_name), ''), 'Learner')
  from public.profiles where id = who;
$$;
revoke all on function public.arena_display_name(uuid) from public, anon, authenticated;
grant execute on function public.arena_display_name(uuid) to service_role;

-- One challenge with the fields every member may see. The answer key and
-- the per-question list are never part of this.
create function public.arena_challenge_json(challenge uuid, viewer uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', c.id,
    'squad_id', c.squad_id,
    'status', case
      when c.status = 'open' and c.deadline <= now() then 'expired'
      else c.status end,
    'question_count', c.question_count,
    'deadline', c.deadline,
    'uses_premium', c.uses_premium,
    'created_at', c.created_at,
    'decided_at', c.decided_at,
    'closed_at', case when c.status = 'open' and c.deadline <= now()
                      then coalesce(c.closed_at, c.deadline) else c.closed_at end,
    'proposed_by', c.proposed_by,
    'proposed_by_name', case when c.proposed_by is null then ''
      else coalesce(public.arena_display_name(c.proposed_by), '') end,
    'approved_by', c.approved_by,
    'approved_by_name', case when c.approved_by is null then ''
      else coalesce(public.arena_display_name(c.approved_by), '') end,
    'playable', c.status = 'open' and c.deadline > now(),
    'topics', coalesce((
      select jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name)
                       order by t.sort_order, t.name)
      from public.squad_challenge_topics ct
      join public.topics t on t.id = ct.topic_id
      where ct.challenge_id = c.id), '[]'::jsonb),
    'play', (
      select jsonb_build_object(
        'status', p.status,
        'score', p.score,
        'correct_count', p.correct_count,
        'answered_count', p.answered_count,
        'total_time_ms', p.total_time_ms,
        'started_at', p.started_at,
        'finished_at', p.finished_at)
      from public.squad_challenge_plays p
      where p.challenge_id = c.id and p.user_id = viewer),
    'finished_players', (
      select count(*) from public.squad_challenge_plays p
      where p.challenge_id = c.id and p.status = 'finished')
  )
  from public.squad_challenges c
  where c.id = challenge;
$$;
revoke all on function public.arena_challenge_json(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_challenge_json(uuid, uuid) to service_role;

-- The whole detail screen of a squad for one member.
create function public.arena_squad_json(viewer uuid, squad uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'squad', jsonb_build_object(
      'id', s.id,
      'name', s.name,
      'owner_id', s.owner_id,
      'owner_name', coalesce(public.arena_display_name(s.owner_id), 'Learner'),
      'invite_code', s.invite_code,
      'ranking_stats', to_jsonb(s.ranking_stats),
      'is_owner', s.owner_id = viewer,
      'your_role', m.role,
      'member_count', (select count(*) from public.squad_members x where x.squad_id = s.id),
      'created_at', s.created_at,
      'updated_at', s.updated_at
    ),
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
        'user_id', mm.user_id,
        'display_name', coalesce(public.arena_display_name(mm.user_id), 'Learner'),
        'role', mm.role,
        'joined_at', mm.joined_at,
        'is_you', mm.user_id = viewer
      ) order by (mm.role = 'owner') desc, mm.joined_at, mm.user_id)
      from public.squad_members mm
      where mm.squad_id = s.id), '[]'::jsonb),
    'pending_proposals', coalesce((
      select jsonb_agg(public.arena_challenge_json(c.id, viewer)
                       order by c.created_at desc)
      from public.squad_challenges c
      where c.squad_id = s.id and c.status = 'pending'
        and s.owner_id = viewer
        and c.deadline > now()), '[]'::jsonb),
    'my_pending', coalesce((
      select jsonb_agg(public.arena_challenge_json(c.id, viewer)
                       order by c.created_at desc)
      from public.squad_challenges c
      where c.squad_id = s.id and c.status = 'pending'
        and c.proposed_by = viewer and c.deadline > now()), '[]'::jsonb),
    'open_challenges', (
      select count(*) from public.squad_challenges c
      where c.squad_id = s.id and c.status = 'open' and c.deadline > now()),
    'unread_notices', (
      select count(*) from public.squad_notices n
      where n.squad_id = s.id and n.user_id = viewer and n.read_at is null)
  )
  from public.squads s
  join public.squad_members m on m.squad_id = s.id and m.user_id = viewer
  where s.id = squad;
$$;
revoke all on function public.arena_squad_json(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_squad_json(uuid, uuid) to service_role;

-- ------------------------------------------------------------------- squads

create function public.arena_list_squads(actor uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  result jsonb;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  select coalesce(jsonb_agg(row_json order by joined_at desc, squad_id), '[]'::jsonb)
    into result
  from (
    select m.joined_at, s.id as squad_id, jsonb_build_object(
      'id', s.id,
      'name', s.name,
      'owner_id', s.owner_id,
      'owner_name', coalesce(public.arena_display_name(s.owner_id), 'Learner'),
      'invite_code', s.invite_code,
      'ranking_stats', to_jsonb(s.ranking_stats),
      'your_role', m.role,
      'is_owner', s.owner_id = actor,
      'member_count', (select count(*) from public.squad_members x where x.squad_id = s.id),
      'pending_count', case when s.owner_id = actor then (
        select count(*) from public.squad_challenges c
        where c.squad_id = s.id and c.status = 'pending' and c.deadline > now()
      ) else 0 end,
      'open_challenges', (
        select count(*) from public.squad_challenges c
        where c.squad_id = s.id and c.status = 'open' and c.deadline > now()),
      'unread_notices', (
        select count(*) from public.squad_notices n
        where n.squad_id = s.id and n.user_id = actor and n.read_at is null),
      'created_at', s.created_at,
      'updated_at', s.updated_at
    ) as row_json
    from public.squad_members m
    join public.squads s on s.id = m.squad_id
    where m.user_id = actor
  ) rows;
  return jsonb_build_object('squads', result);
end $$;
revoke all on function public.arena_list_squads(uuid) from public, anon, authenticated;
grant execute on function public.arena_list_squads(uuid) to service_role;

create function public.arena_create_squad(
  actor uuid,
  squad_name text,
  code text default null,
  stats text[] default array['correct_answers']
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  clean_name text := trim(coalesce(squad_name, ''));
  clean_stats text[] := coalesce(stats, array['correct_answers']);
  new_id uuid;
  new_code text;
  attempt integer;
  allowed constant text[] := array[
    'correct_answers', 'questions_answered', 'accuracy',
    'practice_time_ms', 'average_answer_ms',
    'alarms_dismissed', 'active_days'];
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  if char_length(clean_name) < 1 or char_length(clean_name) > 60 then
    raise exception 'Choose a squad name of 1 to 60 characters.' using errcode = '23514';
  end if;
  if cardinality(clean_stats) < 1 or cardinality(clean_stats) > 4 then
    raise exception 'Choose between 1 and 4 stats to rank.' using errcode = '23514';
  end if;
  if exists (select 1 from unnest(clean_stats) x where x is null or x <> all(allowed)) then
    raise exception 'That is not a squad stat.' using errcode = '23514';
  end if;
  if (select count(distinct x) from unnest(clean_stats) x) <> cardinality(clean_stats) then
    raise exception 'Choose each stat once.' using errcode = '23514';
  end if;

  for attempt in 1..20 loop
    new_code := upper(coalesce(nullif(trim(code), ''), public.arena_new_code()));
    if new_code !~ '^[ACDEFHJKMNPRTUVWXY34679]{6}$' then
      raise exception 'The invite code must be 6 easy-to-read characters.' using errcode = '23514';
    end if;
    begin
      insert into public.squads (name, owner_id, invite_code, ranking_stats)
      values (clean_name, actor, new_code, clean_stats)
      returning id into new_id;
      exit;
    exception when unique_violation then
      if attempt = 20 then
        raise exception 'Could not make a new invite code. Try again.' using errcode = '55000';
      end if;
      code := null;  -- make a fresh random code next time
    end;
  end loop;

  insert into public.squad_members (squad_id, user_id, role)
  values (new_id, actor, 'owner');

  return public.arena_squad_json(actor, new_id);
end $$;
revoke all on function public.arena_create_squad(uuid, text, text, text[]) from public, anon, authenticated;
grant execute on function public.arena_create_squad(uuid, text, text, text[]) to service_role;

create function public.arena_join_squad(actor uuid, code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  clean_code text := upper(regexp_replace(coalesce(code, ''), '[^A-Za-z0-9]', '', 'g'));
  target public.squads%rowtype;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  select * into target from public.squads where invite_code = clean_code;
  if not found then
    raise exception 'No squad has that invite code.' using errcode = 'P0002';
  end if;
  if exists (select 1 from public.squad_members
             where squad_id = target.id and user_id = actor) then
    return public.arena_squad_json(actor, target.id);
  end if;
  insert into public.squad_members (squad_id, user_id, role)
  values (target.id, actor, 'member');
  return public.arena_squad_json(actor, target.id);
end $$;
revoke all on function public.arena_join_squad(uuid, text) from public, anon, authenticated;
grant execute on function public.arena_join_squad(uuid, text) to service_role;

create function public.arena_get_squad(actor uuid, squad_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  result jsonb;
begin
  if not exists (select 1 from public.squads where id = squad_id) then
    raise exception 'No such squad.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where public.squad_members.squad_id = arena_get_squad.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  result := public.arena_squad_json(actor, squad_id);
  return result;
end $$;
revoke all on function public.arena_get_squad(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_get_squad(uuid, uuid) to service_role;

create function public.arena_update_squad(
  actor uuid,
  squad_id uuid,
  new_name text default null,
  new_stats text[] default null
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  target public.squads%rowtype;
  clean_name text;
  clean_stats text[];
  allowed constant text[] := array[
    'correct_answers', 'questions_answered', 'accuracy',
    'practice_time_ms', 'average_answer_ms',
    'alarms_dismissed', 'active_days'];
begin
  select * into target from public.squads where id = squad_id for update;
  if not found then
    raise exception 'No such squad.' using errcode = 'P0002';
  end if;
  if target.owner_id <> actor then
    raise exception 'Only the squad owner can change it.' using errcode = '42501';
  end if;
  if new_name is null and new_stats is null then
    raise exception 'Nothing to change.' using errcode = '23514';
  end if;
  if new_name is not null then
    clean_name := trim(new_name);
    if char_length(clean_name) < 1 or char_length(clean_name) > 60 then
      raise exception 'Choose a squad name of 1 to 60 characters.' using errcode = '23514';
    end if;
  end if;
  if new_stats is not null then
    clean_stats := new_stats;
    if cardinality(clean_stats) < 1 or cardinality(clean_stats) > 4 then
      raise exception 'Choose between 1 and 4 stats to rank.' using errcode = '23514';
    end if;
    if exists (select 1 from unnest(clean_stats) x where x is null or x <> all(allowed)) then
      raise exception 'That is not a squad stat.' using errcode = '23514';
    end if;
    if (select count(distinct x) from unnest(clean_stats) x) <> cardinality(clean_stats) then
      raise exception 'Choose each stat once.' using errcode = '23514';
    end if;
  end if;
  update public.squads
    set name = coalesce(clean_name, name),
        ranking_stats = coalesce(clean_stats, ranking_stats)
    where id = squad_id;
  return public.arena_squad_json(actor, squad_id);
end $$;
revoke all on function public.arena_update_squad(uuid, uuid, text, text[]) from public, anon, authenticated;
grant execute on function public.arena_update_squad(uuid, uuid, text, text[]) to service_role;

create function public.arena_leave_squad(actor uuid, squad_id uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  target public.squads%rowtype;
  next_owner uuid;
begin
  select * into target from public.squads where id = squad_id for update;
  if not found then
    raise exception 'No such squad.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where public.squad_members.squad_id = arena_leave_squad.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;

  if target.owner_id = actor then
    select m.user_id into next_owner
      from public.squad_members m
      where m.squad_id = arena_leave_squad.squad_id and m.user_id <> actor
      order by m.joined_at, m.user_id
      limit 1;
    if next_owner is null then
      delete from public.squads where id = squad_id;
      return jsonb_build_object('left', true, 'deleted', true);
    end if;
    update public.squad_members set role = 'member'
      where public.squad_members.squad_id = arena_leave_squad.squad_id and user_id = actor;
    update public.squad_members set role = 'owner'
      where public.squad_members.squad_id = arena_leave_squad.squad_id and user_id = next_owner;
    update public.squads set owner_id = next_owner where id = squad_id;
  end if;

  -- Leaving takes their squad challenge results and notices with them.
  delete from public.squad_challenge_plays p
    using public.squad_challenges c
    where p.challenge_id = c.id and c.squad_id = arena_leave_squad.squad_id and p.user_id = actor;
  delete from public.squad_notices
    where public.squad_notices.squad_id = arena_leave_squad.squad_id and user_id = actor;
  delete from public.squad_members
    where public.squad_members.squad_id = arena_leave_squad.squad_id and user_id = actor;
  return jsonb_build_object(
    'left', true,
    'deleted', false,
    'new_owner_id', next_owner
  );
end $$;
revoke all on function public.arena_leave_squad(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_leave_squad(uuid, uuid) to service_role;

-- --------------------------------------------------------------- challenges

create function public.arena_propose_challenge(
  actor uuid,
  squad_id uuid,
  topics text[],
  question_count integer,
  deadline timestamptz
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  target public.squads%rowtype;
  clean_topics text[];
  max_q integer := least(greatest(public.arena_config_int('arena_max_questions', 20), 1), 50);
  available integer;
  is_owner boolean;
  challenge public.squad_challenges%rowtype;
begin
  select * into target from public.squads where id = squad_id for update;
  if not found then
    raise exception 'No such squad.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where public.squad_members.squad_id = arena_propose_challenge.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  if question_count is null or question_count < 1 or question_count > max_q then
    raise exception 'Choose between 1 and % questions.', max_q using errcode = '23514';
  end if;
  if deadline is null or deadline <= now() then
    raise exception 'Choose a deadline in the future.' using errcode = '23514';
  end if;
  select array_agg(x order by x) into clean_topics
    from (select distinct trim(t) as x from unnest(coalesce(topics, '{}'::text[])) t
          where trim(coalesce(t, '')) <> '') s;
  if coalesce(cardinality(clean_topics), 0) < 1 or cardinality(clean_topics) > 20 then
    raise exception 'Choose between 1 and 20 topics.' using errcode = '23514';
  end if;
  if (select count(*) from public.topics
      where id = any(clean_topics) and deleted_at is null) <> cardinality(clean_topics) then
    raise exception 'One of the chosen topics is not available.' using errcode = '23514';
  end if;
  select count(*) into available
    from public.questions q
    where q.topic_id = any(clean_topics)
      and q.status = 'published' and q.deleted_at is null and not q.long_answer;
  if available < question_count then
    raise exception 'Those topics have only % questions ready for Arena.', available
      using errcode = '23514';
  end if;
  -- A challenge that names a paid topic needs the owner's plan to include
  -- premium questions. Once posted, it stays playable until its deadline.
  if exists (select 1 from public.topics
             where id = any(clean_topics) and access = 'paid')
     and not public.account_has_premium_units(target.owner_id) then
    raise exception 'The squad owner''s plan does not include premium questions.'
      using errcode = '42501';
  end if;

  is_owner := target.owner_id = actor;
  insert into public.squad_challenges
    (squad_id, proposed_by, approved_by, status, question_count, deadline,
     uses_premium, decided_at)
  values
    (squad_id, actor, case when is_owner then actor else null end,
     case when is_owner then 'open' else 'pending' end,
     question_count, deadline, false, case when is_owner then now() else null end)
  returning * into challenge;

  insert into public.squad_challenge_topics (challenge_id, topic_id)
  select challenge.id, t from unnest(clean_topics) t;

  insert into public.squad_challenge_questions (challenge_id, position, question_id)
  select challenge.id, row_number() over ()::smallint, picked.id
  from (
    select q.id
    from public.questions q
    where q.topic_id = any(clean_topics)
      and q.status = 'published' and q.deleted_at is null and not q.long_answer
    order by random()
    limit question_count
  ) picked;

  update public.squad_challenges c
    set uses_premium = exists (
      select 1
      from public.squad_challenge_questions cq
      join public.questions q on q.id = cq.question_id
      join public.topics t on t.id = q.topic_id
      where cq.challenge_id = c.id and t.access = 'paid')
    where c.id = challenge.id;

  if is_owner then
    insert into public.squad_notices (user_id, squad_id, challenge_id, kind)
    select m.user_id, arena_propose_challenge.squad_id, challenge.id, 'challenge_posted'
    from public.squad_members m
    where m.squad_id = arena_propose_challenge.squad_id and m.user_id <> actor;
  end if;

  return public.arena_challenge_json(challenge.id, actor);
end $$;
revoke all on function public.arena_propose_challenge(uuid, uuid, text[], integer, timestamptz) from public, anon, authenticated;
grant execute on function public.arena_propose_challenge(uuid, uuid, text[], integer, timestamptz) to service_role;

create function public.arena_decide_challenge(
  actor uuid,
  challenge_id uuid,
  approve boolean
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  challenge public.squad_challenges%rowtype;
  target public.squads%rowtype;
begin
  select * into challenge from public.squad_challenges
    where id = challenge_id for update;
  if not found then
    raise exception 'No such challenge.' using errcode = 'P0002';
  end if;
  select * into target from public.squads where id = challenge.squad_id for update;
  if target.owner_id <> actor then
    raise exception 'Only the squad owner can approve or reject proposals.'
      using errcode = '42501';
  end if;
  if challenge.status <> 'pending' then
    raise exception 'That proposal has already been decided.' using errcode = '55000';
  end if;

  if coalesce(approve, false) then
    if challenge.deadline <= now() then
      raise exception 'That proposal''s deadline has passed.' using errcode = '23514';
    end if;
    if challenge.uses_premium and not public.account_has_premium_units(target.owner_id) then
      raise exception 'Your plan does not include premium questions, so this proposal cannot be posted.'
        using errcode = '42501';
    end if;
    update public.squad_challenges
      set status = 'open', approved_by = actor, decided_at = now()
      where id = challenge_id;
    insert into public.squad_notices (user_id, squad_id, challenge_id, kind)
    select m.user_id, challenge.squad_id, challenge_id, 'challenge_posted'
    from public.squad_members m
    where m.squad_id = challenge.squad_id and m.user_id <> actor;
  else
    update public.squad_challenges
      set status = 'rejected', approved_by = actor, decided_at = now()
      where id = challenge_id;
    if challenge.proposed_by is not null and challenge.proposed_by <> actor
       and exists (select 1 from public.squad_members
                   where squad_id = challenge.squad_id and user_id = challenge.proposed_by) then
      insert into public.squad_notices (user_id, squad_id, challenge_id, kind)
      values (challenge.proposed_by, challenge.squad_id, challenge_id, 'challenge_rejected');
    end if;
  end if;

  return public.arena_challenge_json(challenge_id, actor);
end $$;
revoke all on function public.arena_decide_challenge(uuid, uuid, boolean) from public, anon, authenticated;
grant execute on function public.arena_decide_challenge(uuid, uuid, boolean) to service_role;

create function public.arena_list_challenges(actor uuid, squad_id uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  target public.squads%rowtype;
  open_json jsonb;
  pending_json jsonb;
begin
  select * into target from public.squads where id = squad_id;
  if not found then
    raise exception 'No such squad.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where public.squad_members.squad_id = arena_list_challenges.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;

  -- Lazy expiry: a deadline that has passed stops accepting proposals/plays.
  update public.squad_challenges
    set status = 'expired', closed_at = coalesce(closed_at, deadline)
    where public.squad_challenges.squad_id = arena_list_challenges.squad_id
      and status in ('pending', 'open') and deadline <= now();
  update public.squad_challenge_plays p
    set status = 'expired', finished_at = coalesce(p.finished_at, now())
    from public.squad_challenges c
    where p.challenge_id = c.id and c.squad_id = arena_list_challenges.squad_id
      and p.status = 'playing' and c.deadline <= now();

  select coalesce(jsonb_agg(public.arena_challenge_json(c.id, actor)
                            order by c.deadline, c.created_at desc), '[]'::jsonb)
    into open_json
  from public.squad_challenges c
  where c.squad_id = arena_list_challenges.squad_id and c.status = 'open' and c.deadline > now();

  select coalesce(jsonb_agg(public.arena_challenge_json(c.id, actor)
                            order by c.created_at desc), '[]'::jsonb)
    into pending_json
  from public.squad_challenges c
  where c.squad_id = arena_list_challenges.squad_id and c.status = 'pending' and c.deadline > now()
    and (target.owner_id = actor or c.proposed_by = actor);

  return jsonb_build_object(
    'squad_id', squad_id,
    'is_owner', target.owner_id = actor,
    'open', open_json,
    'pending', pending_json
  );
end $$;
revoke all on function public.arena_list_challenges(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_list_challenges(uuid, uuid) to service_role;

-- ------------------------------------------------------------------- boards

create function public.arena_squad_board(
  actor uuid,
  squad_id uuid,
  period text default 'week'
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  target public.squads%rowtype;
  tz text;
  min_answers integer;
  since timestamptz;
  metric_order text := '';
  row_order text;
  stat text;
  rows jsonb;
  sql_text text;
begin
  select * into target from public.squads where id = squad_id;
  if not found then
    raise exception 'No such squad.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where public.squad_members.squad_id = arena_squad_board.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  if period is null or period not in ('week', 'month', 'all') then
    raise exception 'Choose week, month or all time.' using errcode = '23514';
  end if;
  tz := coalesce(nullif((
    select value #>> '{}' from public.app_config where key = 'arena_timezone'), ''),
    'Africa/Nairobi');
  min_answers := least(greatest(public.arena_config_int('squad_min_answers', 10), 1), 1000);
  if period = 'week' then
    since := (date_trunc('week', now() at time zone tz) at time zone tz);
  elsif period = 'month' then
    since := (date_trunc('month', now() at time zone tz) at time zone tz);
  else
    since := null;
  end if;

  foreach stat in array target.ranking_stats loop
    if metric_order <> '' then metric_order := metric_order || ', '; end if;
    metric_order := metric_order || quote_ident(stat) ||
      case when stat = 'average_answer_ms' then ' asc nulls last' else ' desc nulls last' end;
  end loop;
  row_order := metric_order || ', lower(display_name) asc, user_id asc';

  sql_text := $q$
    with picked as (
      select m.user_id, coalesce(nullif(trim(p.display_name), ''), 'Learner') as display_name
      from public.squad_members m
      join public.profiles p on p.id = m.user_id
      where m.squad_id = $SQUAD$
    ),
    win as (
      select a.user_id, a.correct, a.duration_ms, a.answered_at
      from public.user_attempts a
      join picked p on p.user_id = a.user_id
      where $SINCE$::timestamptz is null or a.answered_at >= $SINCE$::timestamptz
    ),
    att as (
      select user_id,
             count(*) as questions_answered,
             count(*) filter (where correct) as correct_answers,
             coalesce(sum(duration_ms), 0) as practice_time_ms,
             avg(duration_ms)::numeric as raw_avg_ms,
             count(distinct (answered_at at time zone $TZ$)::date) as active_days
      from win group by user_id
    ),
    ses as (
      select s.user_id, count(*) as alarms_dismissed
      from public.user_sessions s
      join picked p on p.user_id = s.user_id
      where s.kind = 'alarm' and s.outcome = 'dismissed'
        and ($SINCE$::timestamptz is null or coalesce(s.ended_at, s.started_at) >= $SINCE$::timestamptz)
      group by s.user_id
    ),
    calc as (
      select picked.user_id, picked.display_name,
             coalesce(att.correct_answers, 0) as correct_answers,
             coalesce(att.questions_answered, 0) as questions_answered,
             case when coalesce(att.questions_answered, 0) >= $MIN$
                       and coalesce(att.questions_answered, 0) > 0
                  then round(100.0 * att.correct_answers / att.questions_answered, 1)
                  else null end as accuracy,
             coalesce(att.practice_time_ms, 0) as practice_time_ms,
             case when coalesce(att.questions_answered, 0) >= $MIN$
                       and att.raw_avg_ms is not null
                  then round(att.raw_avg_ms, 1)
                  else null end as average_answer_ms,
             coalesce(ses.alarms_dismissed, 0) as alarms_dismissed,
             coalesce(att.active_days, 0) as active_days
      from picked
      left join att on att.user_id = picked.user_id
      left join ses on ses.user_id = picked.user_id
    ),
    ranked as (
      select calc.*, rank() over (order by $ORDER$) as rank
      from calc
    )
    select coalesce(jsonb_agg(jsonb_build_object(
      'user_id', user_id,
      'display_name', display_name,
      'is_you', user_id = $ACTOR$,
      'rank', rank,
      'correct_answers', correct_answers,
      'questions_answered', questions_answered,
      'accuracy', accuracy,
      'practice_time_ms', practice_time_ms,
      'average_answer_ms', average_answer_ms,
      'alarms_dismissed', alarms_dismissed,
      'active_days', active_days
    ) order by $ROW_ORDER$), '[]'::jsonb)
    from ranked
  $q$;
  sql_text := replace(sql_text, '$SQUAD$', quote_literal(squad_id::text));
  sql_text := replace(sql_text, '$SINCE$', case when since is null then 'null'
                                                else quote_literal(since::text) end);
  sql_text := replace(sql_text, '$TZ$', quote_literal(tz));
  sql_text := replace(sql_text, '$MIN$', min_answers::text);
  sql_text := replace(sql_text, '$ORDER$', metric_order);
  sql_text := replace(sql_text, '$ROW_ORDER$', row_order);
  sql_text := replace(sql_text, '$ACTOR$', quote_literal(actor::text));
  execute sql_text into rows;

  return jsonb_build_object(
    'squad_id', squad_id,
    'squad_name', target.name,
    'period', period,
    'timezone', tz,
    'starts_at', since,
    'ranking_stats', to_jsonb(target.ranking_stats),
    'min_answers', min_answers,
    'rows', rows
  );
end $$;
revoke all on function public.arena_squad_board(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.arena_squad_board(uuid, uuid, text) to service_role;

create function public.arena_challenge_board(actor uuid, challenge_id uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  challenge public.squad_challenges%rowtype;
  board jsonb;
begin
  select * into challenge from public.squad_challenges where id = challenge_id;
  if not found then
    raise exception 'No such challenge.' using errcode = 'P0002';
  end if;
  if not exists (
    select 1 from public.squad_members
    where squad_id = challenge.squad_id and user_id = actor
  ) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  if challenge.status = 'open' and challenge.deadline <= now() then
    update public.squad_challenges
      set status = 'expired', closed_at = coalesce(closed_at, deadline)
      where id = challenge_id;
    update public.squad_challenge_plays
      set status = 'expired', finished_at = coalesce(finished_at, now())
      where public.squad_challenge_plays.challenge_id = arena_challenge_board.challenge_id
        and status = 'playing';
  end if;

  select coalesce(jsonb_agg(row_json order by rank, total_time_ms, display_name, user_id), '[]'::jsonb)
    into board
  from (
    select p.user_id, p.score, p.total_time_ms, p.correct_count, p.answered_count,
           p.status, p.started_at, p.finished_at,
           coalesce(nullif(trim(pr.display_name), ''), 'Learner') as display_name,
           rank() over (order by p.score desc) as rank,
           jsonb_build_object(
             'user_id', p.user_id,
             'display_name', coalesce(nullif(trim(pr.display_name), ''), 'Learner'),
             'is_you', p.user_id = actor,
             'rank', rank() over (order by p.score desc),
             'status', p.status,
             'score', p.score,
             'correct_count', p.correct_count,
             'answered_count', p.answered_count,
             'question_count', challenge.question_count,
             'total_time_ms', p.total_time_ms,
             'started_at', p.started_at,
             'finished_at', p.finished_at
           ) as row_json
    from public.squad_challenge_plays p
    join public.profiles pr on pr.id = p.user_id
    where p.challenge_id = arena_challenge_board.challenge_id
  ) rows;
  return jsonb_build_object(
    'challenge', public.arena_challenge_json(challenge_id, actor),
    'board', board
  );
end $$;
revoke all on function public.arena_challenge_board(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_challenge_board(uuid, uuid) to service_role;

-- ------------------------------------------------------------------ notices

create function public.arena_list_notices(actor uuid, max_rows integer default 50)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  cap integer := least(greatest(coalesce(max_rows, 50), 1), 100);
  listed jsonb;
  unread integer;
begin
  select count(*) into unread
    from public.squad_notices where user_id = actor and read_at is null;
  select coalesce(jsonb_agg(row_json order by created_at desc, id), '[]'::jsonb)
    into listed
  from (
    select n.id, n.created_at, jsonb_build_object(
      'id', n.id,
      'squad_id', n.squad_id,
      'squad_name', s.name,
      'challenge_id', n.challenge_id,
      'challenge_deadline', c.deadline,
      'challenge_status', c.status,
      'kind', n.kind,
      'created_at', n.created_at,
      'read_at', n.read_at,
      'is_read', n.read_at is not null
    ) as row_json
    from public.squad_notices n
    join public.squads s on s.id = n.squad_id
    left join public.squad_challenges c on c.id = n.challenge_id
    where n.user_id = actor
    order by n.created_at desc, n.id
    limit cap
  ) rows;
  return jsonb_build_object('unread', unread, 'notices', listed);
end $$;
revoke all on function public.arena_list_notices(uuid, integer) from public, anon, authenticated;
grant execute on function public.arena_list_notices(uuid, integer) to service_role;

create function public.arena_read_notices(actor uuid, notice_ids uuid[] default null)
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  marked integer;
  unread integer;
begin
  if notice_ids is null then
    update public.squad_notices set read_at = now()
      where user_id = actor and read_at is null;
  else
    update public.squad_notices set read_at = now()
      where user_id = actor and read_at is null and id = any(notice_ids);
  end if;
  get diagnostics marked = row_count;
  select count(*) into unread
    from public.squad_notices where user_id = actor and read_at is null;
  return jsonb_build_object('marked', marked, 'unread', unread);
end $$;
revoke all on function public.arena_read_notices(uuid, uuid[]) from public, anon, authenticated;
grant execute on function public.arena_read_notices(uuid, uuid[]) to service_role;

-- -------------------------------------------------------- blocks and reports

create function public.arena_block_user(actor uuid, target uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  if target = actor then
    raise exception 'You cannot block yourself.' using errcode = '23514';
  end if;
  if not exists (select 1 from public.profiles where id = actor)
     or not exists (select 1 from public.profiles where id = target) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  insert into public.user_blocks (blocker_id, blocked_id)
  values (actor, target)
  on conflict (blocker_id, blocked_id) do nothing;
  return jsonb_build_object('blocked', true, 'user_id', target);
end $$;
revoke all on function public.arena_block_user(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_block_user(uuid, uuid) to service_role;

create function public.arena_unblock_user(actor uuid, target uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  delete from public.user_blocks where blocker_id = actor and blocked_id = target;
  return jsonb_build_object('blocked', false, 'user_id', target);
end $$;
revoke all on function public.arena_unblock_user(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_unblock_user(uuid, uuid) to service_role;

create function public.arena_list_blocks(actor uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  listed jsonb;
begin
  select coalesce(jsonb_agg(jsonb_build_object(
      'user_id', b.blocked_id,
      'display_name', coalesce(public.arena_display_name(b.blocked_id), 'Learner'),
      'created_at', b.created_at
    ) order by b.created_at desc, b.blocked_id), '[]'::jsonb)
    into listed
  from public.user_blocks b
  where b.blocker_id = actor;
  return jsonb_build_object('blocks', listed);
end $$;
revoke all on function public.arena_list_blocks(uuid) from public, anon, authenticated;
grant execute on function public.arena_list_blocks(uuid) to service_role;

create function public.arena_report_user(
  actor uuid,
  source text,
  source_id uuid,
  reported uuid,
  reason text,
  note text default ''
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  report_id uuid;
  clean_note text := trim(coalesce(note, ''));
  v_source text := arena_report_user.source;
  v_source_id uuid := arena_report_user.source_id;
  v_reason text := arena_report_user.reason;
begin
  if not exists (select 1 from public.profiles where id = actor) then
    raise exception 'No such account.' using errcode = 'P0002';
  end if;
  if reported is null or reported = actor
     or not exists (select 1 from public.profiles where id = reported) then
    raise exception 'Choose someone else to report.' using errcode = '23514';
  end if;
  if v_reason is null or v_reason not in ('cheating', 'abuse', 'spam', 'impersonation', 'other') then
    raise exception 'Choose a reason for the report.' using errcode = '23514';
  end if;
  if char_length(clean_note) > 500 then
    raise exception 'Keep the note to 500 characters.' using errcode = '23514';
  end if;
  if v_source is null or v_source not in ('room', 'squad', 'challenge') or v_source_id is null then
    raise exception 'Choose what you are reporting.' using errcode = '23514';
  end if;

  if v_source = 'room' then
    if not exists (select 1 from public.arena_rooms where id = v_source_id)
       or not exists (select 1 from public.arena_room_players
                      where room_id = v_source_id and user_id = actor and left_at is null)
       or not exists (select 1 from public.arena_room_players
                      where room_id = v_source_id and user_id = reported and left_at is null) then
      raise exception 'You can only report someone in your room.' using errcode = '42501';
    end if;
  elsif v_source = 'squad' then
    if not exists (select 1 from public.squads where id = v_source_id)
       or not exists (select 1 from public.squad_members
                      where squad_id = v_source_id and user_id = actor)
       or not exists (select 1 from public.squad_members
                      where squad_id = v_source_id and user_id = reported) then
      raise exception 'You can only report someone in your squad.' using errcode = '42501';
    end if;
  else
    if not exists (
      select 1 from public.squad_challenges c
      join public.squad_members a on a.squad_id = c.squad_id and a.user_id = actor
      join public.squad_members r on r.squad_id = c.squad_id and r.user_id = reported
      where c.id = v_source_id) then
      raise exception 'You can only report someone in your squad.' using errcode = '42501';
    end if;
  end if;

  insert into public.user_reports (reporter_id, reported_id, source, source_id, reason, note)
  values (actor, reported, v_source, v_source_id, v_reason, clean_note)
  on conflict do nothing
  returning id into report_id;
  if report_id is null then
    raise exception 'You have already reported this.' using errcode = '55000';
  end if;
  return jsonb_build_object('id', report_id, 'status', 'open');
end $$;
revoke all on function public.arena_report_user(uuid, text, uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.arena_report_user(uuid, text, uuid, uuid, text, text) to service_role;

-- ------------------------------------------------------- playing a challenge
-- The app never sees a question or its answer key except through these
-- calls. A question is handed out one at a time, only while the play is
-- open and before the deadline; the key is returned to the API alone so it
-- can mark the reply. Nothing here inserts into the question bank.

create function public.arena_play_json(p public.squad_challenge_plays)
returns jsonb
language sql immutable set search_path = public as $$
  select jsonb_build_object(
    'id', p.id,
    'challenge_id', p.challenge_id,
    'status', p.status,
    'score', p.score,
    'correct_count', p.correct_count,
    'answered_count', p.answered_count,
    'total_time_ms', p.total_time_ms,
    'started_at', p.started_at,
    'finished_at', p.finished_at
  );
$$;
revoke all on function public.arena_play_json(public.squad_challenge_plays) from public, anon, authenticated;
grant execute on function public.arena_play_json(public.squad_challenge_plays) to service_role;

-- Stop a play that has run past its challenge's deadline.
create function public.arena_expire_challenge(challenge_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.squad_challenges
    set status = 'expired', closed_at = coalesce(closed_at, deadline)
    where id = challenge_id and status in ('pending', 'open') and deadline <= now();
  if not found then
    -- It may already be expired; still stop any play left running.
    update public.squad_challenges
      set closed_at = coalesce(closed_at, deadline)
      where id = challenge_id and status = 'expired';
  end if;
  update public.squad_challenge_plays
    set status = 'expired', finished_at = coalesce(finished_at, now())
    where public.squad_challenge_plays.challenge_id = arena_expire_challenge.challenge_id
      and status = 'playing'
      and exists (select 1 from public.squad_challenges c
                  where c.id = arena_expire_challenge.challenge_id
                    and (c.deadline <= now() or c.status <> 'open'));
end $$;
revoke all on function public.arena_expire_challenge(uuid) from public, anon, authenticated;
grant execute on function public.arena_expire_challenge(uuid) to service_role;

create function public.arena_start_challenge_play(actor uuid, challenge uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  c public.squad_challenges%rowtype;
  p public.squad_challenge_plays%rowtype;
begin
  select * into c from public.squad_challenges where id = challenge for update;
  if not found then
    raise exception 'No such challenge.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where squad_id = c.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  if c.status = 'open' and c.deadline <= now() then
    perform public.arena_expire_challenge(c.id);
    c.status := 'expired';
  end if;
  if c.status <> 'open' or c.deadline <= now() then
    raise exception 'This challenge is not open.' using errcode = '23514';
  end if;

  insert into public.squad_challenge_plays (challenge_id, user_id)
  values (challenge, actor)
  on conflict (challenge_id, user_id) do nothing;
  select * into p from public.squad_challenge_plays
    where challenge_id = challenge and user_id = actor for update;
  if p.status = 'expired' then
    raise exception 'This challenge has ended.' using errcode = '23514';
  end if;
  return jsonb_build_object(
    'challenge', public.arena_challenge_json(challenge, actor),
    'play', public.arena_play_json(p)
  );
end $$;
revoke all on function public.arena_start_challenge_play(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_start_challenge_play(uuid, uuid) to service_role;

-- Hand out the next question (or the same one if the phone asks again).
create function public.arena_next_challenge_question(actor uuid, challenge uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  c public.squad_challenges%rowtype;
  p public.squad_challenge_plays%rowtype;
  pos integer;
  q public.questions%rowtype;
  opened timestamptz;
begin
  select * into c from public.squad_challenges where id = challenge;
  if not found then
    raise exception 'No such challenge.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where squad_id = c.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  if c.status = 'open' and c.deadline <= now() then
    perform public.arena_expire_challenge(c.id);
  end if;
  select * into p from public.squad_challenge_plays
    where challenge_id = challenge and user_id = actor for update;
  if not found then
    raise exception 'Start the challenge first.' using errcode = '23514';
  end if;
  if p.status <> 'playing' then
    return jsonb_build_object(
      'finished', true,
      'expired', p.status = 'expired',
      'play', public.arena_play_json(p),
      'question_count', c.question_count
    );
  end if;
  if c.status <> 'open' or c.deadline <= now() then
    perform public.arena_expire_challenge(c.id);
    select * into p from public.squad_challenge_plays where id = p.id;
    return jsonb_build_object(
      'finished', true, 'expired', true,
      'play', public.arena_play_json(p), 'question_count', c.question_count
    );
  end if;

  pos := p.answered_count + 1;
  if pos > c.question_count then
    return jsonb_build_object(
      'finished', true, 'expired', false,
      'play', public.arena_play_json(p), 'question_count', c.question_count
    );
  end if;
  select qq.* into q
    from public.squad_challenge_questions cq
    join public.questions qq on qq.id = cq.question_id
    where cq.challenge_id = challenge and cq.position = pos;
  if not found then
    raise exception 'That question is unavailable.' using errcode = '55000';
  end if;

  update public.squad_challenge_plays
    set question_opened_at = coalesce(question_opened_at, now())
    where id = p.id
    returning question_opened_at into opened;

  return jsonb_build_object(
    'finished', false,
    'play', public.arena_play_json(p),
    'question_count', c.question_count,
    'question', jsonb_build_object(
      'position', pos,
      'id', q.id,
      'type', q.type,
      'text', q.text,
      'options', q.options,
      'image_path', q.image_path
    ),
    'opened_at', opened
  );
end $$;
revoke all on function public.arena_next_challenge_question(uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_next_challenge_question(uuid, uuid) to service_role;

-- The answer key for the question this member currently has open. Used by
-- the API server to mark the reply; never sent to the phone. It is refused
-- if the question has not been handed out or the challenge has ended.
create function public.arena_challenge_answer_key(
  actor uuid,
  challenge uuid,
  client_answer_id uuid default null
) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  p public.squad_challenge_plays%rowtype;
  c public.squad_challenges%rowtype;
  pos integer;
  q public.questions%rowtype;
  saved public.squad_play_answers%rowtype;
begin
  select * into c from public.squad_challenges where id = challenge;
  if not found then
    raise exception 'No such challenge.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where squad_id = c.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  select * into p from public.squad_challenge_plays
    where challenge_id = challenge and user_id = actor;
  if not found then
    raise exception 'Start the challenge first.' using errcode = '23514';
  end if;

  -- A retry of an answer already stored (even after the play finished)
  -- gets the same question's key so the first verdict is reproduced.
  if client_answer_id is not null then
    select * into saved from public.squad_play_answers
      where play_id = p.id
      and squad_play_answers.client_answer_id = arena_challenge_answer_key.client_answer_id;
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

  if p.status <> 'playing' or p.question_opened_at is null then
    raise exception 'Open the question before answering.' using errcode = '23514';
  end if;
  if c.status <> 'open' or c.deadline <= now() then
    raise exception 'This challenge has ended.' using errcode = '23514';
  end if;
  pos := p.answered_count + 1;
  select qq.* into q
    from public.squad_challenge_questions cq
    join public.questions qq on qq.id = cq.question_id
    where cq.challenge_id = challenge and cq.position = pos;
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
revoke all on function public.arena_challenge_answer_key(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.arena_challenge_answer_key(uuid, uuid, uuid) to service_role;

-- Record one answer. The API marks it (using arena_challenge_answer_key)
-- and sends the verdict; the database measures elapsed time and awards the
-- points. Repeating the same client_answer_id returns the first result.
create function public.arena_answer_challenge_question(
  actor uuid,
  challenge uuid,
  question_id text,
  answer text,
  correct boolean,
  client_answer_id uuid
) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  c public.squad_challenges%rowtype;
  p public.squad_challenge_plays%rowtype;
  a public.squad_play_answers%rowtype;
  q public.questions%rowtype;
  pos integer;
begin
  if client_answer_id is null then
    raise exception 'The answer needs an id.' using errcode = '23514';
  end if;
  if char_length(coalesce(answer, '')) > 1000 then
    raise exception 'Keep the answer to 1000 characters.' using errcode = '23514';
  end if;
  select * into c from public.squad_challenges where id = challenge for update;
  if not found then
    raise exception 'No such challenge.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.squad_members
                 where squad_id = c.squad_id and user_id = actor) then
    raise exception 'You are not in this squad.' using errcode = '42501';
  end if;
  select * into p from public.squad_challenge_plays
    where challenge_id = challenge and user_id = actor for update;
  if not found then
    raise exception 'This play is not running.' using errcode = '23514';
  end if;

  -- A retry after a dropped connection returns the saved result, even if
  -- that answer finished the play or the deadline has since passed.
  select * into a from public.squad_play_answers
    where play_id = p.id
      and squad_play_answers.client_answer_id = arena_answer_challenge_question.client_answer_id;
  if not found then
    if c.status = 'open' and c.deadline <= now() then
      perform public.arena_expire_challenge(c.id);
      c.status := 'expired';
    end if;
    if c.status <> 'open' or c.deadline <= now() then
      raise exception 'This challenge has ended.' using errcode = '23514';
    end if;
    if p.status <> 'playing' then
      raise exception 'This play is not running.' using errcode = '23514';
    end if;
    if p.question_opened_at is null then
      raise exception 'Open the question before answering.' using errcode = '23514';
    end if;
    pos := p.answered_count + 1;
    if pos > c.question_count then
      raise exception 'This play has no more questions.' using errcode = '23514';
    end if;
    insert into public.squad_play_answers
      (play_id, position, question_id, client_answer_id, answer, correct)
    values
      (p.id, pos, question_id, client_answer_id, coalesce(answer, ''), coalesce(correct, false))
    returning * into a;
  end if;

  select * into p from public.squad_challenge_plays where id = p.id;
  select * into q from public.questions where id = a.question_id;
  return jsonb_build_object(
    'play', public.arena_play_json(p),
    'question_count', c.question_count,
    'finished', p.status = 'finished',
    'answer', jsonb_build_object(
      'position', a.position,
      'question_id', a.question_id,
      'answer', a.answer,
      'correct', a.correct,
      'elapsed_ms', a.elapsed_ms,
      'points', a.points,
      'answered_at', a.answered_at,
      'correct_answer', q.answer,
      'alt_answers', q.alt_answers,
      'explanation', q.explanation
    )
  );
end $$;
revoke all on function public.arena_answer_challenge_question(uuid, uuid, text, text, boolean, uuid) from public, anon, authenticated;
grant execute on function public.arena_answer_challenge_question(uuid, uuid, text, text, boolean, uuid) to service_role;
