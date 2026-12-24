-- Arena: live rooms, squads, scoring, privacy and Realtime channel rules.
\set ON_ERROR_STOP on
begin;

create function pg_temp.act_as(who uuid, as_role text default null) returns void
language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(who::text, ''), false);
  execute format('set role %I',
    coalesce(as_role, case when who is null then 'anon' else 'authenticated' end));
end $$;

create function pg_temp.expect(ok boolean, what text) returns void
language plpgsql as $$
begin
  if ok is not true then raise exception 'FAILED: %', what; end if;
  raise notice 'ok: %', what;
end $$;

create function pg_temp.refused(statement text, expected text, what text) returns void
language plpgsql as $$
begin
  begin
    execute statement;
  exception when others then
    if expected <> '' and position(lower(expected) in lower(sqlerrm)) = 0 then
      raise exception 'FAILED: % (unexpected error: %)', what, sqlerrm;
    end if;
    raise notice 'ok: %', what;
    return;
  end;
  raise exception 'FAILED: %', what;
end $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- ------------------------------------------------------------------ people
-- f1 free (Ama), f2 paid host (Bora), f3 free (Kofi),
-- f4 free (Zola), f5/f6 squad-handover test users.
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into auth.users (id, email, raw_user_meta_data) values
  ('a0000000-0000-0000-0000-0000000000f1', 'arena-f1@x.test', '{"full_name":"Ama"}'),
  ('a0000000-0000-0000-0000-0000000000f2', 'arena-f2@x.test', '{"full_name":"Bora"}'),
  ('a0000000-0000-0000-0000-0000000000f3', 'arena-f3@x.test', '{"full_name":"Kofi"}'),
  ('a0000000-0000-0000-0000-0000000000f4', 'arena-f4@x.test', '{"full_name":"Zola"}'),
  ('a0000000-0000-0000-0000-0000000000f5', 'arena-f5@x.test', '{"full_name":"Musa"}'),
  ('a0000000-0000-0000-0000-0000000000f6', 'arena-f6@x.test', '{"full_name":"Nia"}');
update public.profiles set plan = 'premium', plan_expires_at = now() + interval '7 days'
  where id = 'a0000000-0000-0000-0000-0000000000f2';

insert into public.units (id, name) values ('arena-u', 'Arena Unit');
insert into public.topics (id, unit_id, name, access) values
  ('arena-tg', 'arena-u', 'Arena Starter', 'guest'),
  ('arena-tp', 'arena-u', 'Arena Paid', 'paid');
insert into public.questions (id, topic_id, type, text, options, answer) values
  ('arena-qg1', 'arena-tg', 'saq', 'Guest Q1', '[]', 'A'),
  ('arena-qg2', 'arena-tg', 'saq', 'Guest Q2', '[]', 'A'),
  ('arena-qg3', 'arena-tg', 'saq', 'Guest Q3', '[]', 'A'),
  ('arena-qp1', 'arena-tp', 'mcq', 'Paid Q1', '["A","B","C","D","E"]', 'A'),
  ('arena-qp2', 'arena-tp', 'saq', 'Paid Q2', '[]', 'A'),
  ('arena-qp3', 'arena-tp', 'saq', 'Paid Q3', '[]', 'A'),
  ('arena-qp4', 'arena-tp', 'saq', 'Paid Q4', '[]', 'A');

-- ----------------------------------------------------------- default settings
reset role;
select pg_temp.expect(
  (select (value #>> '{}')::integer = 10 from public.app_config where key = 'arena_room_max_players')
  and (select (value #>> '{}')::integer = 15 from public.app_config where key = 'arena_max_live_rooms')
  and (select (value #>> '{}')::integer = 30 from public.app_config where key = 'arena_lobby_minutes')
  and (select (value #>> '{}')::integer = 30 from public.app_config where key = 'arena_retention_minutes')
  and (select (value #>> '{}')::integer = 20 from public.app_config where key = 'arena_max_questions')
  and (select (value #>> '{}')::integer = 30 from public.app_config where key = 'squad_max_members')
  and (select (value #>> '{}')::integer = 10 from public.app_config where key = 'squad_min_answers')
  and (select value #>> '{}' = 'Africa/Nairobi' from public.app_config where key = 'arena_timezone'),
  'Arena settings have safe defaults (10 players, 15 rooms, Nairobi time)');
select pg_temp.expect(
  (select bool_and(c.relrowsecurity) from pg_class c
   join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname in (
     'arena_rooms', 'arena_room_topics', 'arena_room_questions',
     'arena_room_players', 'arena_room_answers',
     'squads', 'squad_members', 'squad_challenges', 'squad_challenge_topics',
     'squad_challenge_questions', 'squad_challenge_plays', 'squad_play_answers',
     'squad_notices', 'user_blocks', 'user_reports')),
  'RLS is enabled on every Arena table');

-- Paid-plan helpers: hosting is any running paid plan; premium units need
-- the tier's premium_units flag.
select pg_temp.act_as(null, 'service_role');
select pg_temp.expect(
  not public.account_is_paid('a0000000-0000-0000-0000-0000000000f1')
  and public.account_is_paid('a0000000-0000-0000-0000-0000000000f2')
  and public.account_has_premium_units('a0000000-0000-0000-0000-0000000000f2'),
  'a paid account can host and open premium units; a free account cannot');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.profiles set plan = 'premium', plan_expires_at = now() - interval '1 minute'
  where id = 'a0000000-0000-0000-0000-0000000000f3';
select pg_temp.act_as(null, 'service_role');
select pg_temp.expect(not public.account_is_paid('a0000000-0000-0000-0000-0000000000f3')
  and not public.account_has_premium_units('a0000000-0000-0000-0000-0000000000f3'),
  'a lapsed plan is no longer paid');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.profiles set plan = 'free', plan_expires_at = null
  where id = 'a0000000-0000-0000-0000-0000000000f3';

-- ------------------------------------------------------------------- fixtures
-- One premium live room (a1) hosted by f2 with f1 and f4 in the lobby,
-- and one squad (c1) owned by f2 with f1 as a member.
select pg_temp.act_as(null, 'service_role');
insert into public.arena_rooms
  (id, code, host_id, question_count, seconds_per_question, reveal_mode, uses_premium, expires_at)
values
  ('b0000000-0000-0000-0000-0000000000a1', 'ACDF34',
   'a0000000-0000-0000-0000-0000000000f2', 2, 30, 'each', true,
   now() + interval '30 minutes');
insert into public.arena_room_topics (room_id, topic_id) values
  ('b0000000-0000-0000-0000-0000000000a1', 'arena-tp');
insert into public.arena_room_questions (room_id, position, question_id) values
  ('b0000000-0000-0000-0000-0000000000a1', 1, 'arena-qp1'),
  ('b0000000-0000-0000-0000-0000000000a1', 2, 'arena-qp2');
insert into public.arena_room_players (room_id, user_id) values
  ('b0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f2'),
  ('b0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f1'),
  ('b0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f4');

insert into public.squads (id, name, owner_id, invite_code, ranking_stats) values
  ('c0000000-0000-0000-0000-0000000000a1', 'Study Crew',
   'a0000000-0000-0000-0000-0000000000f2', 'ACDF36',
   array['correct_answers', 'accuracy']);
insert into public.squad_members (squad_id, user_id, role) values
  ('c0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f2', 'owner'),
  ('c0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f1', 'member');
select pg_temp.expect(
  (select count(*) = 3 from public.arena_room_players
     where room_id = 'b0000000-0000-0000-0000-0000000000a1')
  and (select count(*) = 2 from public.arena_room_questions
         where room_id = 'b0000000-0000-0000-0000-0000000000a1')
  and (select count(*) = 2 from public.squad_members
         where squad_id = 'c0000000-0000-0000-0000-0000000000a1'),
  'the server can create a room with fixed questions and a squad with members');

-- Shape rules.
select pg_temp.refused(
  $sql$insert into public.arena_rooms
      (id, code, host_id, question_count, seconds_per_question, expires_at)
    values ('b0000000-0000-0000-0000-0000000000ff', 'abc123',
      'a0000000-0000-0000-0000-0000000000f2', 2, 30, now() + interval '10 minutes')$sql$,
  '', 'a room code must be 6 characters from the look-alike-free alphabet');
select pg_temp.refused(
  $sql$insert into public.arena_rooms
      (id, code, host_id, question_count, seconds_per_question, expires_at)
    values ('b0000000-0000-0000-0000-0000000000ff', 'ACDF34',
      'a0000000-0000-0000-0000-0000000000f2', 2, 30, now() + interval '10 minutes')$sql$,
  '', 'two rooms cannot share a join code');
select pg_temp.refused(
  $sql$insert into public.arena_rooms
      (id, code, host_id, question_count, seconds_per_question, expires_at)
    values ('b0000000-0000-0000-0000-0000000000ff', 'ACDF43',
      'a0000000-0000-0000-0000-0000000000f2', 0, 30, now() + interval '10 minutes')$sql$,
  '', 'a room needs at least one question');
select pg_temp.refused(
  $sql$insert into public.arena_rooms
      (id, code, host_id, question_count, seconds_per_question, expires_at)
    values ('b0000000-0000-0000-0000-0000000000ff', 'ACDF43',
      'a0000000-0000-0000-0000-0000000000f2', 2, 200, now() + interval '10 minutes')$sql$,
  '', 'seconds per question stay in range');
select pg_temp.refused(
  $sql$insert into public.arena_room_questions (room_id, position, question_id)
    values ('b0000000-0000-0000-0000-0000000000a1', 3, 'arena-qp3')$sql$,
  'outside the room''s question count', 'a room question must fit its question count');
select pg_temp.refused(
  $sql$insert into public.arena_room_questions (room_id, position, question_id)
    values ('b0000000-0000-0000-0000-0000000000a1', 2, 'arena-qg1')$sql$,
  'chosen topics', 'a room question must come from the chosen topics');
select pg_temp.refused(
  $sql$insert into public.squads (name, owner_id, invite_code, ranking_stats)
    values ('Bad stats', 'a0000000-0000-0000-0000-0000000000f2', 'ACDF34', array['nonsense'])$sql$,
  '', 'a squad board only ranks known stats');
select pg_temp.refused(
  $sql$insert into public.squads (name, owner_id, invite_code, ranking_stats)
    values ('Too many stats', 'a0000000-0000-0000-0000-0000000000f2', 'ACDF37',
      array['correct_answers','questions_answered','accuracy','practice_time_ms','alarms_dismissed'])$sql$,
  '', 'a squad board ranks at most four stats');
select pg_temp.refused(
  $sql$insert into public.squads (name, owner_id, invite_code, ranking_stats)
    values ('No stats', 'a0000000-0000-0000-0000-0000000000f2', 'ACDF39', array[]::text[])$sql$,
  '', 'a squad board must rank at least one stat');

-- Room capacity comes from the server setting, never hard-coded.
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.app_config set value = '3' where key = 'arena_room_max_players';
select pg_temp.act_as(null, 'service_role');
select pg_temp.refused(
  $sql$insert into public.arena_room_players (room_id, user_id)
    values ('b0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f3')$sql$,
  'room is full', 'the room capacity follows arena_room_max_players');
select pg_temp.expect(
  (select count(*) = 3 from public.arena_room_players
     where room_id = 'b0000000-0000-0000-0000-0000000000a1' and left_at is null),
  'a refused join leaves the player list unchanged');

-- Blocks and expired lobbies stop joins.
select pg_temp.act_as(null, 'service_role');
insert into public.user_blocks (blocker_id, blocked_id) values
  ('a0000000-0000-0000-0000-0000000000f2', 'a0000000-0000-0000-0000-0000000000f3');
select pg_temp.refused(
  $sql$insert into public.arena_room_players (room_id, user_id)
    values ('b0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f3')$sql$,
  'blocked', 'a blocked user cannot join a room with the blocker');
delete from public.user_blocks;
select pg_temp.refused(
  $sql$insert into public.user_blocks (blocker_id, blocked_id)
    values ('a0000000-0000-0000-0000-0000000000f1',
      'a0000000-0000-0000-0000-0000000000f1')$sql$,
  '', 'a user cannot block themselves');
select pg_temp.act_as(null, 'service_role');
insert into public.arena_rooms
  (id, code, host_id, question_count, seconds_per_question, expires_at, created_at)
values
  ('b0000000-0000-0000-0000-0000000000a2', 'ACDF37',
   'a0000000-0000-0000-0000-0000000000f2', 1, 30,
   now() - interval '10 minutes', now() - interval '40 minutes');
select pg_temp.refused(
  $sql$insert into public.arena_room_players (room_id, user_id)
    values ('b0000000-0000-0000-0000-0000000000a2',
      'a0000000-0000-0000-0000-0000000000f1')$sql$,
  'expired', 'an expired lobby refuses new players');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.app_config set value = '10' where key = 'arena_room_max_players';

-- Squad capacity, one-owner rule, blocks and draft question checks.
select pg_temp.act_as(null, 'service_role');
select pg_temp.refused(
  $sql$insert into public.squad_members (squad_id, user_id, role)
    values ('c0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f4', 'owner')$sql$,
  '', 'a squad cannot have a second owner row');
select pg_temp.act_as(null, 'service_role');
insert into public.user_blocks (blocker_id, blocked_id) values
  ('a0000000-0000-0000-0000-0000000000f2', 'a0000000-0000-0000-0000-0000000000f3');
select pg_temp.refused(
  $sql$insert into public.squad_members (squad_id, user_id, role)
    values ('c0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f3', 'member')$sql$,
  'blocked', 'a blocked user cannot join a squad with the blocker');
delete from public.user_blocks;
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.app_config set value = '2' where key = 'squad_max_members';
select pg_temp.act_as(null, 'service_role');
select pg_temp.refused(
  $sql$insert into public.squad_members (squad_id, user_id, role)
    values ('c0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f4', 'member')$sql$,
  'squad is full', 'the squad member cap follows squad_max_members');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.app_config set value = '30' where key = 'squad_max_members';

-- A pending challenge can only hold questions from its chosen topics and
-- within its question count; fixed questions enter when posted.
select pg_temp.act_as(null, 'service_role');
insert into public.squad_challenges
  (id, squad_id, proposed_by, status, question_count, deadline, uses_premium)
values
  ('d0000000-0000-0000-0000-0000000000a1', 'c0000000-0000-0000-0000-0000000000a1',
   'a0000000-0000-0000-0000-0000000000f1', 'pending', 2,
   now() + interval '1 day', true);
insert into public.squad_challenge_topics (challenge_id, topic_id) values
  ('d0000000-0000-0000-0000-0000000000a1', 'arena-tp');
select pg_temp.refused(
  $sql$insert into public.squad_challenge_questions (challenge_id, position, question_id)
    values ('d0000000-0000-0000-0000-0000000000a1', 1, 'arena-qg1')$sql$,
  'chosen topics', 'a challenge question must come from its chosen topics');
select pg_temp.refused(
  $sql$insert into public.squad_challenge_questions (challenge_id, position, question_id)
    values ('d0000000-0000-0000-0000-0000000000a1', 3, 'arena-qp3')$sql$,
  'outside the challenge''s question count',
  'a challenge question must fit its question count');
insert into public.squad_challenge_questions (challenge_id, position, question_id) values
  ('d0000000-0000-0000-0000-0000000000a1', 1, 'arena-qp1'),
  ('d0000000-0000-0000-0000-0000000000a1', 2, 'arena-qp2');
update public.squad_challenges
  set status = 'open', approved_by = 'a0000000-0000-0000-0000-0000000000f2', decided_at = now()
  where id = 'd0000000-0000-0000-0000-0000000000a1';
insert into public.squad_notices (user_id, squad_id, challenge_id, kind) values
  ('a0000000-0000-0000-0000-0000000000f1', 'c0000000-0000-0000-0000-0000000000a1',
   'd0000000-0000-0000-0000-0000000000a1', 'challenge_posted');
select pg_temp.expect(
  (select count(*) = 2 from public.squad_challenge_questions
     where challenge_id = 'd0000000-0000-0000-0000-0000000000a1')
  and (select count(*) = 1 from public.squad_notices
         where challenge_id = 'd0000000-0000-0000-0000-0000000000a1'),
  'the server stores fixed challenge questions and a notice for the member');

-- ------------------------------------------------------ no direct table access
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f1');
do $$
declare t text;
begin
  foreach t in array array[
    'arena_rooms', 'arena_room_topics', 'arena_room_questions',
    'arena_room_players', 'arena_room_answers',
    'squads', 'squad_members', 'squad_challenges', 'squad_challenge_topics',
    'squad_challenge_questions', 'squad_challenge_plays', 'squad_play_answers',
    'squad_notices', 'user_blocks', 'user_reports'
  ] loop
    begin
      execute format('select 1 from public.%I limit 1', t);
      raise exception 'FAILED: a signed-in user read public.%', t;
    exception when insufficient_privilege then null;
    end;
  end loop;
  raise notice 'ok: signed-in users cannot read any Arena table directly';
end $$;
select pg_temp.refused(
  $sql$update public.arena_rooms set status = 'finished'
      where id = 'b0000000-0000-0000-0000-0000000000a1'$sql$,
  '', 'a signed-in user cannot change an Arena room directly');
select pg_temp.refused(
  $sql$insert into public.squad_notices (user_id, squad_id, kind)
    values ('a0000000-0000-0000-0000-0000000000f1',
      'c0000000-0000-0000-0000-0000000000a1', 'challenge_posted')$sql$,
  '', 'a signed-in user cannot write Arena rows directly');
select pg_temp.refused(
  $sql$select public.account_is_paid(auth.uid())$sql$,
  '', 'a signed-in user cannot call the paid-plan helper directly');
select pg_temp.refused(
  $sql$select public.account_has_premium_units(auth.uid())$sql$,
  '', 'a signed-in user cannot call the premium-unit helper directly');
select pg_temp.act_as(null);
select pg_temp.refused($sql$select 1 from public.arena_rooms limit 1$sql$,
  '', 'a visitor cannot read Arena rooms');
select pg_temp.act_as(null, 'service_role');

-- Anti-leakage: a free player in a premium room still cannot pull the
-- premium questions from the question bank.
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f1');
select pg_temp.expect(
  (select count(*) from public.questions where id = 'arena-qp1') = 0,
  'a free member of a premium room cannot fetch its questions from the bank');

-- -------------------------------------------- memberships and realtime reads
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f2');
select pg_temp.expect(
  public.arena_is_room_member('b0000000-0000-0000-0000-0000000000a1')
  and public.arena_is_squad_member('c0000000-0000-0000-0000-0000000000a1'),
  'a room and squad member passes the membership checks');
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f3');
select pg_temp.expect(
  not public.arena_is_room_member('b0000000-0000-0000-0000-0000000000a1')
  and not public.arena_is_squad_member('c0000000-0000-0000-0000-0000000000a1'),
  'a non-member fails both membership checks');
select pg_temp.act_as(null);
select pg_temp.refused(
  $sql$select public.arena_is_room_member('b0000000-0000-0000-0000-0000000000a1')$sql$,
  '', 'a visitor cannot call the room membership helper');

-- Leaving a room revokes its channel; reconnecting restores it.
select pg_temp.act_as(null, 'service_role');
update public.arena_room_players set left_at = now()
  where room_id = 'b0000000-0000-0000-0000-0000000000a1'
    and user_id = 'a0000000-0000-0000-0000-0000000000f1';
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f1');
select pg_temp.expect(
  not public.arena_is_room_member('b0000000-0000-0000-0000-0000000000a1')
  and not public.arena_realtime_can_read('arena:room:b0000000-0000-0000-0000-0000000000a1'),
  'a player who left loses room membership and its channel');
select pg_temp.act_as(null, 'service_role');
update public.arena_room_players set left_at = null
  where room_id = 'b0000000-0000-0000-0000-0000000000a1'
    and user_id = 'a0000000-0000-0000-0000-0000000000f1';

select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f2');
select pg_temp.expect(
  public.arena_realtime_can_read('arena:room:b0000000-0000-0000-0000-0000000000a1')
  and public.arena_realtime_can_read('arena:squad:c0000000-0000-0000-0000-0000000000a1')
  and public.arena_realtime_can_read('arena:user:a0000000-0000-0000-0000-0000000000f2')
  and not public.arena_realtime_can_read('arena:user:a0000000-0000-0000-0000-0000000000f1')
  and not public.arena_realtime_can_read('arena:room:not-a-uuid')
  and not public.arena_realtime_can_read('room:b0000000-0000-0000-0000-0000000000a1'),
  'channel helper allows own room, squad and user channels only');
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f3');
select pg_temp.expect(
  not public.arena_realtime_can_read('arena:room:b0000000-0000-0000-0000-0000000000a1')
  and not public.arena_realtime_can_read('arena:squad:c0000000-0000-0000-0000-0000000000a1')
  and public.arena_realtime_can_read('arena:user:a0000000-0000-0000-0000-0000000000f3'),
  'channel helper denies rooms and squads the caller is not in');

-- Realtime policy: the server posts broadcasts; members read their own
-- channels and nobody can publish from the app.
select pg_temp.act_as(null, 'service_role');
insert into realtime.messages (topic, extension, payload, event) values
  ('arena:room:b0000000-0000-0000-0000-0000000000a1', 'broadcast', '{"kind":"state"}', 'state'),
  ('arena:squad:c0000000-0000-0000-0000-0000000000a1', 'broadcast', '{"kind":"notice"}', 'notice'),
  ('arena:user:a0000000-0000-0000-0000-0000000000f1', 'broadcast', '{"kind":"notice"}', 'notice'),
  ('arena:user:a0000000-0000-0000-0000-0000000000f2', 'broadcast', '{"kind":"notice"}', 'notice');
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f1');
select set_config('request.realtime.topic',
  'arena:room:b0000000-0000-0000-0000-0000000000a1', false);
select pg_temp.expect(
  (select count(*) = 1 from realtime.messages
     where topic = 'arena:room:b0000000-0000-0000-0000-0000000000a1'),
  'a room member receives that room''s private broadcast');
select set_config('request.realtime.topic',
  'arena:user:a0000000-0000-0000-0000-0000000000f2', false);
select pg_temp.expect(
  (select count(*) = 0 from realtime.messages
     where topic = 'arena:user:a0000000-0000-0000-0000-0000000000f2'),
  'a member cannot read another user''s private channel');
select set_config('request.realtime.topic',
  'arena:user:a0000000-0000-0000-0000-0000000000f1', false);
select pg_temp.expect(
  (select count(*) = 1 from realtime.messages
     where topic = 'arena:user:a0000000-0000-0000-0000-0000000000f1'),
  'a user receives their own private notices');
select pg_temp.refused(
  $sql$insert into realtime.messages (topic, extension)
    values ('arena:room:b0000000-0000-0000-0000-0000000000a1', 'broadcast')$sql$,
  '', 'a client cannot broadcast on an Arena channel');
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f3');
select set_config('request.realtime.topic',
  'arena:room:b0000000-0000-0000-0000-0000000000a1', false);
select pg_temp.expect(
  (select count(*) = 0 from realtime.messages
     where topic = 'arena:room:b0000000-0000-0000-0000-0000000000a1'),
  'a non-member receives no room broadcast');
reset role;
select set_config('request.realtime.topic', '', false);
select set_config('request.jwt.claim.sub', '', false);

-- ---------------------------------------------- live play, timing and scoring
select pg_temp.act_as(null, 'service_role');
update public.arena_rooms
  set status = 'playing', started_at = now(), current_index = 1,
      question_started_at = now() - interval '5 seconds',
      question_deadline = now() + interval '25 seconds',
      expires_at = now() + interval '10 minutes'
  where id = 'b0000000-0000-0000-0000-0000000000a1';
select pg_temp.refused(
  $sql$insert into public.arena_room_players (room_id, user_id)
    values ('b0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f3')$sql$,
  'already started', 'a started room refuses late joiners');
insert into public.arena_room_answers
  (room_id, user_id, position, question_id, client_answer_id, answer, correct, elapsed_ms, points)
values
  ('b0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f1',
   1, 'arena-qp1', gen_random_uuid(), 'A', true, 0, 0);
select pg_temp.expect(
  (select elapsed_ms = 5000 and points = 1417
     from public.arena_room_answers
     where room_id = 'b0000000-0000-0000-0000-0000000000a1'
       and user_id = 'a0000000-0000-0000-0000-0000000000f1' and position = 1)
  and (select score = 1417 and correct_count = 1 and answered_count = 1 and total_time_ms = 5000
         from public.arena_room_players
         where room_id = 'b0000000-0000-0000-0000-0000000000a1'
           and user_id = 'a0000000-0000-0000-0000-0000000000f1'),
  'the server measures 5 seconds and scores 1000 + 417 speed points');
select pg_temp.refused(
  $sql$insert into public.arena_room_answers
      (room_id, user_id, position, question_id, client_answer_id, answer, correct)
    values ('b0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f1', 1, 'arena-qp1',
      gen_random_uuid(), 'A', true)$sql$,
  '', 'a player cannot answer the same question twice');
-- Past the deadline plus one second of grace, the answer is refused.
update public.arena_rooms set question_deadline = now() - interval '2 seconds'
  where id = 'b0000000-0000-0000-0000-0000000000a1';
select pg_temp.refused(
  $sql$insert into public.arena_room_answers
      (room_id, user_id, position, question_id, client_answer_id, answer, correct)
    values ('b0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f2', 1, 'arena-qp1',
      gen_random_uuid(), 'B', false)$sql$,
  'Time is up', 'an answer after the deadline plus grace is refused');
-- Inside the one-second grace window an answer is accepted, but speed
-- never goes negative; a wrong answer scores zero.
update public.arena_rooms set question_deadline = now() - interval '500 milliseconds'
  where id = 'b0000000-0000-0000-0000-0000000000a1';
insert into public.arena_room_answers
  (room_id, user_id, position, question_id, client_answer_id, answer, correct)
values
  ('b0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f2',
   1, 'arena-qp1', gen_random_uuid(), 'B', false);
select pg_temp.expect(
  (select elapsed_ms = 5000 and points = 0
     from public.arena_room_answers
     where room_id = 'b0000000-0000-0000-0000-0000000000a1'
       and user_id = 'a0000000-0000-0000-0000-0000000000f2' and position = 1)
  and (select score = 0 and correct_count = 0 and answered_count = 1 and total_time_ms = 0
         from public.arena_room_players
         where room_id = 'b0000000-0000-0000-0000-0000000000a1'
           and user_id = 'a0000000-0000-0000-0000-0000000000f2'),
  'an answer inside the grace window is accepted; a wrong answer scores zero');
update public.arena_rooms set question_deadline = now() + interval '25 seconds'
  where id = 'b0000000-0000-0000-0000-0000000000a1';
insert into public.arena_room_answers
  (room_id, user_id, position, question_id, client_answer_id, answer, correct)
values
  ('b0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f4',
   1, 'arena-qp1', gen_random_uuid(), 'A', true);
select pg_temp.refused(
  $sql$insert into public.arena_room_answers
      (room_id, user_id, position, question_id, client_answer_id, answer, correct)
    values ('b0000000-0000-0000-0000-0000000000a1',
      'a0000000-0000-0000-0000-0000000000f1', 2, 'arena-qp2',
      gen_random_uuid(), 'A', true)$sql$,
  'not live', 'answering a question that is not the live one is refused');

-- ------------------------------------------- async play, timing and scoring
select pg_temp.act_as(null, 'service_role');
insert into public.squad_challenge_plays (id, challenge_id, user_id, question_opened_at) values
  ('e0000000-0000-0000-0000-0000000000a1', 'd0000000-0000-0000-0000-0000000000a1',
   'a0000000-0000-0000-0000-0000000000f1', now() - interval '4 seconds');
insert into public.squad_play_answers
  (play_id, position, question_id, client_answer_id, answer, correct)
values
  ('e0000000-0000-0000-0000-0000000000a1', 1, 'arena-qp1', gen_random_uuid(), 'A', true);
select pg_temp.expect(
  (select elapsed_ms = 4000 and points = 1000
     from public.squad_play_answers
     where play_id = 'e0000000-0000-0000-0000-0000000000a1' and position = 1)
  and (select score = 1000 and correct_count = 1 and answered_count = 1
              and total_time_ms = 4000 and status = 'playing' and question_opened_at is null
         from public.squad_challenge_plays
         where id = 'e0000000-0000-0000-0000-0000000000a1'),
  'a correct async answer scores 1000 and clears the opened question');
select pg_temp.refused(
  $sql$insert into public.squad_play_answers
      (play_id, position, question_id, client_answer_id, answer, correct)
    values ('e0000000-0000-0000-0000-0000000000a1', 2, 'arena-qp2',
      gen_random_uuid(), 'A', true)$sql$,
  'Open the question', 'an async answer needs the next question opened first');
update public.squad_challenge_plays
  set question_opened_at = now() - interval '1 second'
  where id = 'e0000000-0000-0000-0000-0000000000a1';
insert into public.squad_play_answers
  (play_id, position, question_id, client_answer_id, answer, correct)
values
  ('e0000000-0000-0000-0000-0000000000a1', 2, 'arena-qp2', gen_random_uuid(), 'B', false);
select pg_temp.expect(
  (select score = 1000 and correct_count = 1 and answered_count = 2 and total_time_ms = 5000
     and status = 'finished' and finished_at is not null and question_opened_at is null
     from public.squad_challenge_plays
     where id = 'e0000000-0000-0000-0000-0000000000a1'),
  'the last async answer finishes the play and keeps timing totals');
select pg_temp.refused(
  $sql$insert into public.squad_play_answers
      (play_id, position, question_id, client_answer_id, answer, correct)
    values ('e0000000-0000-0000-0000-0000000000a1', 3, 'arena-qp3',
      gen_random_uuid(), 'A', true)$sql$,
  'not running', 'a finished async play accepts no more answers');

-- Premium-unit access follows the owner/account tier and lapses.
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.profiles set plan_expires_at = now() - interval '1 minute'
  where id = 'a0000000-0000-0000-0000-0000000000f2';
select pg_temp.act_as(null, 'service_role');
select pg_temp.expect(
  not public.account_is_paid('a0000000-0000-0000-0000-0000000000f2')
  and not public.account_has_premium_units('a0000000-0000-0000-0000-0000000000f2'),
  'an ended plan is no longer paid and opens no premium units');
select pg_temp.expect(
  (select status = 'open' and uses_premium from public.squad_challenges
     where id = 'd0000000-0000-0000-0000-0000000000a1'),
  'an already posted premium challenge stays open after the plan ends');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.profiles set plan_expires_at = now() + interval '7 days'
  where id = 'a0000000-0000-0000-0000-0000000000f2';

-- ------------------------------------------------------- reports and admins
select pg_temp.act_as(null, 'service_role');
insert into public.user_reports (id, reporter_id, reported_id, source, source_id, reason, note)
values
  ('f0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000f1',
   'a0000000-0000-0000-0000-0000000000f3', 'room',
   'b0000000-0000-0000-0000-0000000000a1', 'spam', 'Test report');
select pg_temp.refused(
  $sql$insert into public.user_reports
      (reporter_id, reported_id, source, source_id, reason)
    values ('a0000000-0000-0000-0000-0000000000f1',
      'a0000000-0000-0000-0000-0000000000f3', 'room',
      'b0000000-0000-0000-0000-0000000000a1', 'spam')$sql$,
  '', 'the same open report cannot be sent twice');

select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f1');
select pg_temp.refused(
  $sql$select * from public.admin_list_reports()$sql$,
  'Admins only', 'an ordinary user cannot list reports');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.profiles set role = 'admin'
  where id = 'a0000000-0000-0000-0000-0000000000f2';
select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f2');
select pg_temp.expect(
  (select count(*) = 1 and bool_and(reporter_name = 'Ama') and bool_and(reported_name = 'Kofi')
     and bool_and(status = 'open' and source = 'room' and note = 'Test report')
     from public.admin_list_reports()),
  'an admin sees the report with display names only');
select public.admin_resolve_report('f0000000-0000-0000-0000-0000000000a1', 'dismissed');
select pg_temp.expect(
  (select count(*) = 0 from public.admin_list_reports())
  and (select count(*) = 1 and bool_and(status = 'dismissed')
         from public.admin_list_reports(false)
         where id = 'f0000000-0000-0000-0000-0000000000a1'),
  'an admin can dismiss a report and it leaves the open queue');

-- At most 30 reports a day: the first plus 29 more reaches the cap.
select pg_temp.act_as(null, 'service_role');
select pg_temp.expect(
  (select count(*) = 1 from public.user_reports
     where id = 'f0000000-0000-0000-0000-0000000000a1'),
  'the first report is stored');
insert into public.user_reports (reporter_id, reported_id, source, source_id, reason)
select 'a0000000-0000-0000-0000-0000000000f1', 'a0000000-0000-0000-0000-0000000000f3',
       'room', gen_random_uuid(), 'spam'
from generate_series(1, 29);
select pg_temp.refused(
  $sql$insert into public.user_reports
      (reporter_id, reported_id, source, source_id, reason)
    values ('a0000000-0000-0000-0000-0000000000f1',
      'a0000000-0000-0000-0000-0000000000f3', 'room', gen_random_uuid(), 'spam')$sql$,
  'many reports today', 'there is a daily brake of 30 reports per person');

-- --------------------------------------------------------- expiry / cleanup
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into public.arena_rooms
  (id, code, host_id, question_count, seconds_per_question, status, expires_at, created_at, finished_at)
values
  ('b0000000-0000-0000-0000-0000000000a3', 'ACDF39',
   'a0000000-0000-0000-0000-0000000000f2', 1, 30, 'finished',
   now() - interval '90 minutes', now() - interval '2 hours', now() - interval '2 hours'),
  ('b0000000-0000-0000-0000-0000000000a4', 'ACDF43',
   'a0000000-0000-0000-0000-0000000000f2', 1, 30, 'playing',
   now() - interval '2 hours', now() - interval '3 hours', null);
insert into public.squad_challenges
  (id, squad_id, proposed_by, status, question_count, deadline, uses_premium)
values
  ('d0000000-0000-0000-0000-0000000000a2', 'c0000000-0000-0000-0000-0000000000a1',
   'a0000000-0000-0000-0000-0000000000f1', 'open', 1, now() - interval '1 hour', false);

select pg_temp.act_as('a0000000-0000-0000-0000-0000000000f2');
select pg_temp.refused($sql$select public.arena_cleanup()$sql$,
  '', 'an app user cannot run cleanup');
select pg_temp.act_as(null, 'service_role');
do $$
declare j jsonb;
begin
  j := public.arena_cleanup();
  perform pg_temp.expect(
    (j ->> 'lobby_expired')::int >= 1
    and (j ->> 'live_expired')::int >= 1
    and (j ->> 'challenges_expired')::int >= 1
    and (j ->> 'rooms_deleted')::int >= 2,
    'cleanup expires stale lobbies, live games and challenges, and removes old rooms');
end $$;
select pg_temp.expect(
  (select status = 'expired' and finished_at = expires_at from public.arena_rooms
     where id = 'b0000000-0000-0000-0000-0000000000a2')
  and (select count(*) = 0 from public.arena_rooms
         where id = 'b0000000-0000-0000-0000-0000000000a3')
  and (select count(*) = 0 from public.arena_rooms
         where id = 'b0000000-0000-0000-0000-0000000000a4')
  and (select status = 'expired' and closed_at = deadline
         from public.squad_challenges
         where id = 'd0000000-0000-0000-0000-0000000000a2')
  and (select status = 'open' from public.squad_challenges
         where id = 'd0000000-0000-0000-0000-0000000000a1'),
  'a recently expired lobby is retained, old finished rooms are gone, and an active challenge is untouched');

-- ------------------------------------------- squad handover on account delete
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into public.squads (id, name, owner_id, invite_code) values
  ('c0000000-0000-0000-0000-0000000000a2', 'Solo Squad',
   'a0000000-0000-0000-0000-0000000000f4', 'ACDF46'),
  ('c0000000-0000-0000-0000-0000000000a3', 'Handover Squad',
   'a0000000-0000-0000-0000-0000000000f5', 'ACDF47');
insert into public.squad_members (squad_id, user_id, role, joined_at) values
  ('c0000000-0000-0000-0000-0000000000a2', 'a0000000-0000-0000-0000-0000000000f4', 'owner', now()),
  ('c0000000-0000-0000-0000-0000000000a3', 'a0000000-0000-0000-0000-0000000000f5', 'owner', now() - interval '2 minutes'),
  ('c0000000-0000-0000-0000-0000000000a3', 'a0000000-0000-0000-0000-0000000000f6', 'member', now() - interval '1 minute');
delete from auth.users where id in (
  'a0000000-0000-0000-0000-0000000000f4',
  'a0000000-0000-0000-0000-0000000000f5');
select pg_temp.expect(
  (select count(*) = 0 from public.squads where id = 'c0000000-0000-0000-0000-0000000000a2')
  and (select owner_id = 'a0000000-0000-0000-0000-0000000000f6'
         from public.squads where id = 'c0000000-0000-0000-0000-0000000000a3')
  and (select count(*) = 1 and bool_and(user_id = 'a0000000-0000-0000-0000-0000000000f6'
         and role = 'owner')
         from public.squad_members where squad_id = 'c0000000-0000-0000-0000-0000000000a3'),
  'deleting an owner hands the squad to the earliest remaining member, or removes an empty squad');

rollback;
select 'PASSED: arena' as result;
