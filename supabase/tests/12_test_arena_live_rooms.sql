-- Arena live rooms (Challenge): the service-role API functions in
-- 0030_arena_live_rooms.sql.
\set ON_ERROR_STOP on
begin;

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
grant execute on all functions in schema pg_temp to service_role, authenticated;

-- --------------------------------------------------------------- fixtures
insert into auth.users (id, email, raw_user_meta_data) values
  ('c0000000-0000-0000-0000-0000000000a1', 'host@x.test', '{"full_name":"Host One"}'),
  ('c0000000-0000-0000-0000-0000000000a2', 'free@x.test', '{"full_name":"Free Two"}'),
  ('c0000000-0000-0000-0000-0000000000a3', 'third@x.test', '{"full_name":"Third Three"}'),
  ('c0000000-0000-0000-0000-0000000000a4', 'fourth@x.test', '{"full_name":"Fourth Four"}');
update public.profiles set plan = 'premium', plan_expires_at = now() + interval '7 days'
  where id = 'c0000000-0000-0000-0000-0000000000a1';

insert into public.units (id, name) values ('lr-unit', 'Live Room Unit');
insert into public.topics (id, unit_id, name, access) values
  ('lr-guest', 'lr-unit', 'Live Guest', 'guest'),
  ('lr-paid', 'lr-unit', 'Live Paid', 'paid');
insert into public.questions (id, topic_id, type, text, options, answer, alt_answers, explanation) values
  ('lr-g1', 'lr-guest', 'saq', 'Guest question one?', '[]', 'Adrenaline', '["Epinephrine"]', 'Reverses it.'),
  ('lr-g2', 'lr-guest', 'mcq', 'Guest question two?', '["Atenolol","Atropine","Digoxin","Heparin","Aspirin"]', 'Atenolol', '[]', 'Blocks beta-1.'),
  ('lr-p1', 'lr-paid', 'saq', 'Paid question one?', '[]', 'Paid Answer', '[]', 'Premium only.'),
  ('lr-p2', 'lr-paid', 'saq', 'Paid question two?', '[]', 'Paid Two', '[]', 'Premium only two.');

-- ----------------------------------------------------------- create rules
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['lr-guest'], null, 1, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a2'),
  'paid plan', 'a free account cannot host a live room');
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['lr-guest'], null, 0, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  '', 'a room needs at least one question');
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['lr-guest'], null, 2, 1, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  'seconds per question', 'seconds per question follow the server range');
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['lr-guest'], null, 1, 30, 'later')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  'reveal', 'only each or end reveal modes are accepted');
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, null, null, 1, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  'at least one topic', 'a room needs chosen topics or units');
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['no-such-topic'], null, 1, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  'not available', 'unknown topics are refused');
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, null, null, 4, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  '', 'the room limit comes after choosing topics');

-- A unit selection expands to its topics; the room is premium when any
-- chosen question is from a paid topic.
select public.arena_create_room(
  'c0000000-0000-0000-0000-0000000000a1',
  array['lr-guest'], array['lr-unit'], 3, 30, 'each'
) as room \gset
select (:'room'::jsonb->'room'->>'id') as room_id,
       (:'room'::jsonb->'room'->>'code') as room_code \gset
select pg_temp.expect(
  (:'room'::jsonb->'room'->>'status') = 'lobby'
  and (:'room'::jsonb->'room'->>'uses_premium')::boolean is true
  and (:'room'::jsonb->'room'->>'reveal_mode') = 'each'
  and (:'room'::jsonb->'room'->>'is_host')::boolean is true
  and (:'room'::jsonb->'room'->>'code') ~ '^[ACDEFHJKMNPRTUVWXY34679]{6}$'
  and (:'room'::jsonb->'room'->>'host_name') = 'Host One'
  and jsonb_array_length(:'room'::jsonb->'players') = 1
  and (:'room'::jsonb->'question') = 'null'::jsonb
  and :'room'::jsonb::text not like '%@%'
  and :'room'::jsonb::text not like '%Adrenaline%'
  and :'room'::jsonb::text not like '%Paid Answer%',
  'a paid host creates a lobby with a readable code, fixed questions and no key');
select pg_temp.expect(
  (select count(*) = 3 from public.arena_room_questions where room_id = :'room_id'::uuid)
  and (select count(*) = 2 from public.arena_room_topics where room_id = :'room_id'::uuid)
  and (select bool_and(t.id in ('lr-guest', 'lr-paid'))
         from public.arena_room_topics rt join public.topics t on t.id = rt.topic_id
         where rt.room_id = :'room_id'::uuid),
  'units expand to all their topics and the question count is fixed');

-- ------------------------------------------------ joining, privacy, lobby
select public.arena_join_room(
  'c0000000-0000-0000-0000-0000000000a2', lower(:'room_code')) as joined \gset
select pg_temp.expect(
  jsonb_array_length(:'joined'::jsonb->'players') = 2
  and :'joined'::jsonb::text not like '%@%'
  and :'joined'::jsonb::text not like '%"plan"%'
  and :'joined'::jsonb::text not like '%question one%',
  'a free player joins a premium room by code and sees display names only');
select public.arena_join_room(
  'c0000000-0000-0000-0000-0000000000a2', :'room_code') as joined_again \gset
select pg_temp.expect(
  jsonb_array_length(:'joined_again'::jsonb->'players') = 2,
  'joining again while still a member is harmless');
select public.arena_join_room(
  'c0000000-0000-0000-0000-0000000000a4', :'room_code') as fourth_joined \gset
select pg_temp.expect(
  jsonb_array_length(:'fourth_joined'::jsonb->'players') = 3,
  'a third player can join the open lobby');
select pg_temp.refused(
  format($q$select public.arena_join_room(%L::uuid, 'ACDF34')$q$,
    'c0000000-0000-0000-0000-0000000000a2'),
  'No room', 'an unknown room code is a clear not-found error');
select pg_temp.refused(
  format($q$select public.arena_join_room(%L::uuid, 'abc')$q$,
    'c0000000-0000-0000-0000-0000000000a2'),
  '6-character', 'a malformed room code is refused');

-- A blocked account cannot join a room with the blocker.
insert into public.user_blocks (blocker_id, blocked_id) values
  ('c0000000-0000-0000-0000-0000000000a1', 'c0000000-0000-0000-0000-0000000000a3');
select pg_temp.refused(
  format($q$select public.arena_join_room(%L::uuid, %L)$q$,
    'c0000000-0000-0000-0000-0000000000a3', :'room_code'),
  'blocked', 'a blocked player cannot join the room');
delete from public.user_blocks;

-- Live-room budget follows app_config.
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.app_config set value = '1' where key = 'arena_max_live_rooms';
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['lr-guest'], null, 1, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  'too many live rooms', 'the live-room budget follows arena_max_live_rooms');
update public.app_config set value = '15' where key = 'arena_max_live_rooms';
update public.app_config set value = '1' where key = 'arena_max_questions';
select pg_temp.refused(
  format($q$select public.arena_create_room(%L::uuid, array['lr-guest'], null, 2, 30, 'each')$q$,
    'c0000000-0000-0000-0000-0000000000a1'),
  'between 1 and 1', 'the question cap follows arena_max_questions');
update public.app_config set value = '20' where key = 'arena_max_questions';
set role service_role;

-- --------------------------------------------------------------- playing
select pg_temp.refused(
  format($q$select public.arena_start_room(%L::uuid, %L::uuid)$q$,
    'c0000000-0000-0000-0000-0000000000a2', :'room_id'),
  'Only the host', 'a guest cannot start the room');
select public.arena_start_room(
  'c0000000-0000-0000-0000-0000000000a1', :'room_id'::uuid) as playing \gset
select pg_temp.expect(
  (:'playing'::jsonb->'room'->>'status') = 'playing'
  and (:'playing'::jsonb->'room'->>'current_index')::int = 1
  and (:'playing'::jsonb->'question'->>'id') is not null,
  'the host starts and the first question is live');
select pg_temp.refused(
  format($q$select public.arena_start_room(%L::uuid, %L::uuid)$q$,
    'c0000000-0000-0000-0000-0000000000a1', :'room_id'),
  'already started', 'a running game cannot be started again');
select pg_temp.refused(
  format($q$select public.arena_join_room(%L::uuid, %L)$q$,
    'c0000000-0000-0000-0000-0000000000a3', :'room_code'),
  'already started', 'late joiners are refused after the game starts');

-- The guest's state contains the live question but no answer key. The
-- question RPC is the same.
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid) as guest_state \gset
select (:'guest_state'::jsonb->'question'->>'id') as live_qid \gset
select pg_temp.expect(
  (:'guest_state'::jsonb->'question'->>'id') is not null
  and (:'guest_state'::jsonb->'question'->>'position') = '1'
  and not ((:'guest_state'::jsonb->'question') ? 'answer')
  and not ((:'guest_state'::jsonb->'question') ? 'alt_answers')
  and not ((:'guest_state'::jsonb->'question') ? 'explanation')
  and :'guest_state'::jsonb::text not like '%Adrenaline%'
  and :'guest_state'::jsonb::text not like '%Epinephrine%'
  and :'guest_state'::jsonb::text not like '%Reverses it%',
  'a free guest receives a live premium question without its answer key');
select public.arena_room_question(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid) as q_payload \gset
select pg_temp.expect(
  (:'q_payload'::jsonb->'question'->>'id') = :'live_qid'
  and (:'q_payload'::jsonb->>'answered')::boolean is false
  and :'q_payload'::jsonb::text not like '%Adrenaline%'
  and :'q_payload'::jsonb::text not like '%Paid Answer%',
  'the one-at-a-time question RPC withholds the key');
select pg_temp.refused(
  format($q$select public.arena_get_room(%L::uuid, %L::uuid)$q$,
    'c0000000-0000-0000-0000-0000000000a3', :'room_id'),
  'not in this room', 'a non-member cannot read the room state');

-- The API-only key call returns the key for the live question.
select public.arena_room_answer_key(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid, null) as key \gset
select pg_temp.expect(
  (:'key'::jsonb->>'question_id') = :'live_qid'
  and (:'key'::jsonb->>'answer') <> ''
  and (:'key'::jsonb->'alt_answers') is not null,
  'the API-only key call returns the live question''s key');

-- Mark and record an answer; elapsed time and points come from the server.
-- Move the clock five seconds into the first question.
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.arena_rooms
  set started_at = now() - interval '5 seconds',
      question_started_at = now() - interval '5 seconds',
      question_deadline = now() + interval '25 seconds'
  where id = :'room_id'::uuid;
set role service_role;
select public.arena_room_answer_key(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid, null) as key2 \gset
select public.arena_answer_room_question(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid,
  :'key2'::jsonb->>'question_id', upper(:'key2'::jsonb->>'answer'), true,
  'd1000000-0000-0000-0000-000000000001') as a1 \gset
select pg_temp.expect(
  (:'a1'::jsonb->'answer'->>'correct')::boolean is true
  and (:'a1'::jsonb->'answer'->>'elapsed_ms')::int between 4500 and 6500
  and (:'a1'::jsonb->'answer'->>'points')::int between 1400 and 1420
  and (:'a1'::jsonb->'answer'->>'correct_answer') = :'key2'::jsonb->>'answer'
  and (:'a1'::jsonb->>'reveal_mode') = 'each',
  'the server measures answer time and awards 1000 plus speed points');
select pg_temp.expect(
  public.arena_answer_room_question(
    'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid,
    :'key2'::jsonb->>'question_id', upper(:'key2'::jsonb->>'answer'), true,
    'd1000000-0000-0000-0000-000000000001') = :'a1'::jsonb,
  'retrying the same answer id returns the identical saved result');
select pg_temp.refused(
  format($q$select public.arena_room_answer_key(%L::uuid, %L::uuid, null)$q$,
    'c0000000-0000-0000-0000-0000000000a2', :'room_id'),
  'already answered', 'the answer key is refused once the live question is answered');
select pg_temp.expect(
  (select count(*) = 1 from public.arena_room_answers
     where room_id = :'room_id'::uuid
       and user_id = 'c0000000-0000-0000-0000-0000000000a2')
  and (select score between 1400 and 1420 and answered_count = 1
         from public.arena_room_players
         where room_id = :'room_id'::uuid
           and user_id = 'c0000000-0000-0000-0000-0000000000a2'),
  'a retry does not double-score the player');

-- The live state shows the answered player the revealed result, and the
-- others still see the question.
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid) as answered_state \gset
select pg_temp.expect(
  (:'answered_state'::jsonb->'question') = 'null'::jsonb
  and (:'answered_state'::jsonb->'you'->>'answered_current')::boolean is true
  and (:'answered_state'::jsonb->'your_answer'->>'correct')::boolean is true
  and (:'answered_state'::jsonb->'your_answer'->>'correct_answer') = :'key2'::jsonb->>'answer',
  'each-reveal shows the answered player the result instead of a new question');
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a1', :'room_id'::uuid) as host_state \gset
select pg_temp.expect(
  (:'host_state'::jsonb->'question'->>'position') = '1',
  'the host who has not answered still sees the live question');

-- Moving past the first deadline plus grace advances to the second
-- question with its own countdown window.
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.arena_rooms
  set started_at = now() - interval '35 seconds',
      expires_at = now() + interval '10 minutes'
  where id = :'room_id'::uuid;
set role service_role;
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a1', :'room_id'::uuid) as second_state \gset
select pg_temp.expect(
  (:'second_state'::jsonb->'room'->>'current_index')::int = 2
  and (:'second_state'::jsonb->'question'->>'position') = '2'
  and (:'second_state'::jsonb->'question'->>'id') <> :'live_qid'
  and (:'second_state'::jsonb->'question'->>'id') is not null,
  'after the grace window the next question becomes live');
select pg_temp.refused(
  format($q$select public.arena_answer_room_question(%L::uuid, %L::uuid, %L, 'x', true, %L::uuid)$q$,
    'c0000000-0000-0000-0000-0000000000a1', :'room_id', :'live_qid',
    'd1000000-0000-0000-0000-000000000002'),
  'not the live question', 'an answer for the question that just closed is refused');

-- Answer the second question, then finish the timeline.
select public.arena_room_answer_key(
  'c0000000-0000-0000-0000-0000000000a1', :'room_id'::uuid, null) as key3 \gset
select public.arena_answer_room_question(
  'c0000000-0000-0000-0000-0000000000a1', :'room_id'::uuid,
  :'key3'::jsonb->>'question_id', :'key3'::jsonb->>'answer', true,
  'd1000000-0000-0000-0000-000000000003') as a2 \gset
select pg_temp.expect(
  (:'a2'::jsonb->'answer'->>'correct')::boolean is true
  and (:'a2'::jsonb->'answer'->>'points')::int between 1400 and 1420,
  'the second question is marked and timed in the same way');

reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.arena_rooms
  set started_at = now() - interval '100 seconds',
      expires_at = now() + interval '10 minutes'
  where id = :'room_id'::uuid;
set role service_role;
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid) as finished \gset
select pg_temp.expect(
  (:'finished'::jsonb->'room'->>'status') = 'finished'
  and (:'finished'::jsonb->'question') = 'null'::jsonb
  and jsonb_array_length(:'finished'::jsonb->'results') = 3
  and (:'finished'::jsonb->'results'->0->>'rank')::int = 1
  and (:'finished'::jsonb->'results'->0->>'display_name') in ('Free Two', 'Host One')
  and (:'finished'::jsonb->'results'->1->>'display_name') in ('Free Two', 'Host One')
  and (:'finished'::jsonb->'results'->0->>'display_name')
      <> (:'finished'::jsonb->'results'->1->>'display_name')
  and (:'finished'::jsonb->'results'->2->>'display_name') = 'Fourth Four'
  and (:'finished'::jsonb->'results'->2->>'rank')::int = 3
  and exists (
    select 1 from jsonb_array_elements(:'finished'::jsonb->'results') e
    where (e->>'is_you')::boolean and e->>'display_name' = 'Free Two'
      and (e->>'score')::int > 0)
  and exists (
    select 1 from jsonb_array_elements(:'finished'::jsonb->'results') e
    where e->>'display_name' = 'Host One' and (e->>'score')::int > 0)
  and :'finished'::jsonb::text not like '%@%',
  'a finished room returns the ranked board with scores and no emails');

-- Ties share rank (1, 1, 3) while rows sort by score, time then name.
update public.arena_room_players
  set score = 1500, total_time_ms = 4000
  where room_id = :'room_id'::uuid
    and user_id in ('c0000000-0000-0000-0000-0000000000a1',
                    'c0000000-0000-0000-0000-0000000000a2');
update public.arena_room_players
  set score = 1500, total_time_ms = 3000
  where room_id = :'room_id'::uuid and user_id = 'c0000000-0000-0000-0000-0000000000a1';
update public.arena_room_players
  set score = 100, total_time_ms = 1000
  where room_id = :'room_id'::uuid and user_id = 'c0000000-0000-0000-0000-0000000000a4';
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a2', :'room_id'::uuid) as tied \gset
select pg_temp.expect(
  (:'tied'::jsonb->'results'->0->>'display_name') = 'Host One'
  and (:'tied'::jsonb->'results'->0->>'rank')::int = 1
  and (:'tied'::jsonb->'results'->1->>'display_name') = 'Free Two'
  and (:'tied'::jsonb->'results'->1->>'rank')::int = 1
  and (:'tied'::jsonb->'results'->2->>'display_name') = 'Fourth Four'
  and (:'tied'::jsonb->'results'->2->>'rank')::int = 3
  and :'tied'::jsonb::text not like '%@%',
  'equal scores share rank 1, 1, 3 and order by time then display name');

-- ---------------------------------------------- reveal-at-end live room
select public.arena_create_room(
  'c0000000-0000-0000-0000-0000000000a1',
  array['lr-guest'], null, 1, 30, 'end'
) as end_room \gset
select (:'end_room'::jsonb->'room'->>'id') as end_id,
       (:'end_room'::jsonb->'room'->>'code') as end_code \gset
select public.arena_join_room(
  'c0000000-0000-0000-0000-0000000000a2', :'end_code') as end_joined \gset
select public.arena_start_room(
  'c0000000-0000-0000-0000-0000000000a1', :'end_id'::uuid) as end_play \gset
select (:'end_play'::jsonb->'question'->>'id') as end_qid \gset
select public.arena_room_answer_key(
  'c0000000-0000-0000-0000-0000000000a2', :'end_id'::uuid, null) as end_key \gset
select public.arena_answer_room_question(
  'c0000000-0000-0000-0000-0000000000a2', :'end_id'::uuid,
  :'end_qid', 'Adrenaline', true,
  'd2000000-0000-0000-0000-000000000001') as end_answer \gset
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a2', :'end_id'::uuid) as end_state \gset
select pg_temp.expect(
  (:'end_state'::jsonb->'room'->>'reveal_mode') = 'end'
  and (:'end_state'::jsonb->'question') = 'null'::jsonb
  and (:'end_state'::jsonb->'your_answer'->>'submitted')::boolean is true
  and not ((:'end_state'::jsonb->'your_answer') ? 'correct')
  and not ((:'end_state'::jsonb->'your_answer') ? 'correct_answer')
  and not ((:'end_state'::jsonb->'you') ? 'score')
  and (:'end_state'::jsonb->'players'->0) ? 'user_id'
  and not ((:'end_state'::jsonb->'players'->0) ? 'score')
  and :'end_state'::jsonb::text not like '%Adrenaline%'
  and :'end_state'::jsonb::text not like '%Reverses it%',
  'an end-reveal room hides correctness, scores and keys while playing');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.arena_rooms
  set started_at = now() - interval '100 seconds',
      expires_at = now() + interval '10 minutes'
  where id = :'end_id'::uuid;
set role service_role;
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a2', :'end_id'::uuid) as end_finished \gset
select pg_temp.expect(
  (:'end_finished'::jsonb->'room'->>'status') = 'finished'
  and (:'end_finished'::jsonb->'results'->0->>'score')::int > 0
  and (:'end_finished'::jsonb->'your_answer') = 'null'::jsonb,
  'the end-reveal room reveals the final ranked board once finished');

-- ------------------------------------------ leave, rejoin, host leaving
select public.arena_create_room(
  'c0000000-0000-0000-0000-0000000000a1',
  array['lr-guest'], null, 1, 30, 'each'
) as leave_room \gset
select (:'leave_room'::jsonb->'room'->>'id') as leave_id,
       (:'leave_room'::jsonb->'room'->>'code') as leave_code \gset
select public.arena_join_room(
  'c0000000-0000-0000-0000-0000000000a2', :'leave_code') as leave_joined \gset
select public.arena_leave_room(
  'c0000000-0000-0000-0000-0000000000a2', :'leave_id'::uuid) as left_lobby \gset
select pg_temp.expect(
  (:'left_lobby'::jsonb->>'left')::boolean is true
  and (:'left_lobby'::jsonb->>'room_ended')::boolean is false,
  'a guest can leave a lobby');
select pg_temp.refused(
  format($q$select public.arena_get_room(%L::uuid, %L::uuid)$q$,
    'c0000000-0000-0000-0000-0000000000a2', :'leave_id'),
  'not in this room', 'a guest who left loses access to the room');
select public.arena_join_room(
  'c0000000-0000-0000-0000-0000000000a2', :'leave_code') as rejoined \gset
select pg_temp.expect(
  jsonb_array_length(:'rejoined'::jsonb->'players') = 2
  and (select left_at is null from public.arena_room_players
       where room_id = :'leave_id'::uuid
         and user_id = 'c0000000-0000-0000-0000-0000000000a2'),
  'a guest can rejoin a lobby by code while it is still open');

select public.arena_start_room(
  'c0000000-0000-0000-0000-0000000000a1', :'leave_id'::uuid) as leave_play \gset
select public.arena_leave_room(
  'c0000000-0000-0000-0000-0000000000a2', :'leave_id'::uuid) as left_play \gset
select pg_temp.expect(
  (:'left_play'::jsonb->>'left')::boolean is true
  and (:'left_play'::jsonb->>'room_ended')::boolean is false,
  'a guest can leave a running game');
select pg_temp.refused(
  format($q$select public.arena_join_room(%L::uuid, %L)$q$,
    'c0000000-0000-0000-0000-0000000000a2', :'leave_code'),
  'already left this game', 'a guest who left a running game cannot rejoin');
select pg_temp.expect(
  (select left_at is not null from public.arena_room_players
   where room_id = :'leave_id'::uuid
     and user_id = 'c0000000-0000-0000-0000-0000000000a2'),
  'leaving a running room ends that player''s membership while results stay');
select public.arena_leave_room(
  'c0000000-0000-0000-0000-0000000000a1', :'leave_id'::uuid) as host_left \gset
select pg_temp.expect(
  (:'host_left'::jsonb->>'room_ended')::boolean is true
  and (:'host_left'::jsonb->>'status') = 'cancelled'
  and (select status = 'cancelled' and finished_at is not null
         from public.arena_rooms where id = :'leave_id'::uuid),
  'when the host leaves, the room is cancelled and marked finished');

-- --------------------------------------------- expiry, list, permissions
select public.arena_create_room(
  'c0000000-0000-0000-0000-0000000000a1',
  array['lr-guest'], null, 1, 30, 'each'
) as old_room \gset
select (:'old_room'::jsonb->'room'->>'id') as old_id,
       (:'old_room'::jsonb->'room'->>'code') as old_code \gset
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.arena_rooms
  set created_at = now() - interval '40 minutes', expires_at = now() - interval '1 minute'
  where id = :'old_id'::uuid;
set role service_role;
select public.arena_get_room(
  'c0000000-0000-0000-0000-0000000000a1', :'old_id'::uuid) as expired \gset
select pg_temp.expect(
  (:'expired'::jsonb->'room'->>'status') = 'expired',
  'an old lobby becomes expired when it is next read');
select pg_temp.refused(
  format($q$select public.arena_join_room(%L::uuid, %L)$q$,
    'c0000000-0000-0000-0000-0000000000a2', :'old_code'),
  'expired', 'an expired lobby refuses new players');

select public.arena_list_rooms(
  'c0000000-0000-0000-0000-0000000000a2') as listed \gset
select pg_temp.expect(
  jsonb_array_length(:'listed'::jsonb->'rooms') >= 1
  and :'listed'::jsonb->'rooms'->0 ? 'code'
  and :'listed'::jsonb::text not like '%@%'
  and :'listed'::jsonb::text not like '%Adrenaline%',
  'a player lists their rooms to reconnect without seeing secrets');

-- Realtime membership after leaving a running room is its own check;
-- authenticated users cannot call any live-room RPC.
reset role;
select set_config('request.jwt.claim.sub', 'c0000000-0000-0000-0000-0000000000a2', false);
set role authenticated;
select pg_temp.refused(
  $$select public.arena_create_room(
      'c0000000-0000-0000-0000-0000000000a1'::uuid, array['lr-guest'], null,
      1, 30, 'each')$$,
  'permission denied', 'a signed-in app user cannot create a room directly');
select pg_temp.refused(
  $$select public.arena_room_state('c0000000-0000-0000-0000-0000000000a1'::uuid,
      '00000000-0000-0000-0000-000000000000'::uuid)$$,
  'permission denied', 'a signed-in app user cannot call the room state helper');
select pg_temp.refused(
  $$select public.arena_room_answer_key(
      'c0000000-0000-0000-0000-0000000000a2'::uuid,
      '00000000-0000-0000-0000-000000000000'::uuid, null)$$,
  'permission denied', 'a signed-in app user cannot ask the server for keys');
reset role;

rollback;
select 'PASSED: arena live rooms' as result;
