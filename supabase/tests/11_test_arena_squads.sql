-- Arena squads: the service-role API functions in 0029_arena_squads.sql.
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
  ('b0000000-0000-0000-0000-000000000001', 'owner@x.test', '{"full_name":"Owner One"}'),
  ('b0000000-0000-0000-0000-000000000002', 'member@x.test', '{"full_name":"Member Two"}'),
  ('b0000000-0000-0000-0000-000000000003', 'outsider@x.test', '{"full_name":"Outsider"}');
insert into public.units (id, name) values ('sq-unit', 'Squad Unit');
insert into public.topics (id, unit_id, name, access) values
  ('sq-guest', 'sq-unit', 'Squad Guest', 'guest'),
  ('sq-paid', 'sq-unit', 'Squad Paid', 'paid');
insert into public.questions (id, topic_id, type, text, options, answer, alt_answers, explanation) values
  ('sq-q1', 'sq-guest', 'saq', 'Drug for anaphylaxis?', '[]', 'Adrenaline', '["Epinephrine"]', 'Reverses it.'),
  ('sq-q2', 'sq-guest', 'mcq', 'Beta blocker?', '["Atenolol","Atropine","Digoxin","Heparin","Aspirin"]', 'Atenolol', '[]', 'Blocks beta-1.'),
  ('sq-q3', 'sq-guest', 'saq', 'Spare question?', '[]', 'Yes', '[]', '');
insert into public.questions (id, topic_id, type, text, options, answer, explanation) values
  ('sq-p1', 'sq-paid', 'saq', 'Premium question?', '[]', 'Paid Answer', '');

-- ------------------------------------------------------------------ squads
set role service_role;
select (public.arena_create_squad(
  'b0000000-0000-0000-0000-000000000001', '  Study Circle  ', null,
  array['correct_answers', 'accuracy']
)->'squad'->>'id') as squad \gset
select pg_temp.expect(
  (select name = 'Study Circle' and invite_code ~ '^[ACDEFHJKMNPRTUVWXY34679]{6}$'
     and owner_id = 'b0000000-0000-0000-0000-000000000001'
     from public.squads where id = :'squad'::uuid),
  'create squad trims the name and makes an easy-to-read code');
select public.arena_join_squad(
  'b0000000-0000-0000-0000-000000000002',
  (select invite_code from public.squads where id = :'squad'::uuid)) as joined \gset
select pg_temp.expect(
  (:'joined'::jsonb->'squad'->>'member_count')::int = 2
  and :'joined'::jsonb::text not like '%@%'
  and :'joined'::jsonb::text not like '%email%',
  'joining by code returns display names only');
select pg_temp.refused(
  format($q$select public.arena_update_squad('b0000000-0000-0000-0000-000000000002',
      %L::uuid, 'Hijack', null)$q$, :'squad'),
  'Only the squad owner', 'a member cannot rename the squad');
select pg_temp.expect(
  (public.arena_update_squad('b0000000-0000-0000-0000-000000000001', :'squad'::uuid,
     'Study Circle 2', array['active_days'])->'squad'->>'name') = 'Study Circle 2',
  'the owner can change the name and ranked stat');
select pg_temp.refused(
  format($q$select public.arena_get_squad('b0000000-0000-0000-0000-000000000003', %L::uuid)$q$,
         :'squad'),
  'not in this squad', 'a non-member cannot open the squad');
select pg_temp.refused(
  format($q$select public.arena_propose_challenge('b0000000-0000-0000-0000-000000000003', %L::uuid,
      array['sq-guest'], 2, now() + interval '1 day')$q$, :'squad'),
  'not in this squad', 'a non-member cannot propose a challenge');

-- --------------------------------------------------------- proposals + play
select (public.arena_propose_challenge(
  'b0000000-0000-0000-0000-000000000002', :'squad'::uuid,
  array['sq-guest'], 2, now() + interval '1 day'
)->>'id') as chal \gset
select pg_temp.expect(
  (public.arena_challenge_json(
     :'chal'::uuid, 'b0000000-0000-0000-0000-000000000002')->>'status') = 'pending'
  and (public.arena_challenge_json(
     :'chal'::uuid, 'b0000000-0000-0000-0000-000000000002')->>'proposed_by')
      = 'b0000000-0000-0000-0000-000000000002'
  and (public.arena_challenge_json(
     :'chal'::uuid, 'b0000000-0000-0000-0000-000000000002')->>'proposed_by_name')
      = 'Member Two',
  'a member proposal waits as pending and names only the proposer display name');
select pg_temp.expect(
  jsonb_array_length(public.arena_list_challenges(
    'b0000000-0000-0000-0000-000000000001', :'squad'::uuid)->'pending') = 1,
  'the owner sees a pending proposal');
select pg_temp.expect(
  jsonb_array_length(public.arena_list_challenges(
    'b0000000-0000-0000-0000-000000000002', :'squad'::uuid)->'pending') = 1,
  'the proposer sees their own pending proposal');
select pg_temp.refused(
  format($q$select public.arena_decide_challenge('b0000000-0000-0000-0000-000000000002', %L::uuid, true)$q$,
         :'chal'),
  'Only the squad owner', 'a member cannot approve their own proposal');
select public.arena_decide_challenge(
  'b0000000-0000-0000-0000-000000000001', :'chal'::uuid, true) as decided \gset
select pg_temp.expect(
  (:'decided'::jsonb->>'status') = 'open'
  and exists (select 1 from public.squad_notices
              where user_id = 'b0000000-0000-0000-0000-000000000002'
                and challenge_id = :'chal'::uuid and kind = 'challenge_posted'),
  'approval posts the challenge and leaves the member a notice');

select pg_temp.refused(
  format($q$select public.arena_start_challenge_play(
      'b0000000-0000-0000-0000-000000000003', %L::uuid)$q$, :'chal'),
  'not in this squad', 'an outsider cannot start the challenge');
select public.arena_start_challenge_play(
  'b0000000-0000-0000-0000-000000000002', :'chal'::uuid) as started \gset
select pg_temp.expect(
  (:'started'::jsonb->'play'->>'status') = 'playing',
  'a member starts a play');
select pg_temp.refused(
  format($q$select public.arena_challenge_answer_key(
      'b0000000-0000-0000-0000-000000000002', %L::uuid, null)$q$, :'chal'),
  'Open the question', 'the answer key is refused before a question is opened');

select public.arena_next_challenge_question(
  'b0000000-0000-0000-0000-000000000002', :'chal'::uuid) as first \gset
select (:'first'::jsonb->'question'->>'id') as q1id \gset
select pg_temp.expect(
  (:'first'::jsonb->'question'->>'position') = '1'
  and not ((:'first'::jsonb->'question') ? 'answer')
  and not ((:'first'::jsonb->'question') ? 'alt_answers')
  and not ((:'first'::jsonb->'question') ? 'explanation')
  and :'first'::jsonb::text not like '%Adrenaline%'
  and :'first'::jsonb::text not like '%Epinephrine%'
  and :'first'::jsonb::text not like '%Reverses it%',
  'the question payload has no answer key or accepted alternatives');
select pg_temp.expect(
  (select key->>'question_id' = :'q1id'
     and (key->'alt_answers') is not null
     and key->>'answer' <> ''
     from (select public.arena_challenge_answer_key(
       'b0000000-0000-0000-0000-000000000002', :'chal'::uuid, null) as key) k),
  'the API-only key call returns the open question key');

select public.arena_answer_challenge_question(
  'b0000000-0000-0000-0000-000000000002', :'chal'::uuid, :'q1id',
  'Adrenaline', true, 'd0000000-0000-0000-0000-000000000001') as a1 \gset
select pg_temp.expect(
  (:'a1'::jsonb->'answer'->>'points')::int = 1000
  and (:'a1'::jsonb->'play'->>'answered_count')::int = 1
  and (:'a1'::jsonb->'finished')::boolean is false,
  'a correct async answer scores 1000 and does not finish early');
select pg_temp.expect(
  public.arena_answer_challenge_question(
    'b0000000-0000-0000-0000-000000000002', :'chal'::uuid, :'q1id',
    'Adrenaline', true, 'd0000000-0000-0000-0000-000000000001') = :'a1'::jsonb,
  'retrying the same answer id returns the identical saved result');

select (public.arena_next_challenge_question(
  'b0000000-0000-0000-0000-000000000002', :'chal'::uuid)->'question'->>'id') as q2id \gset
select public.arena_answer_challenge_question(
  'b0000000-0000-0000-0000-000000000002', :'chal'::uuid, :'q2id',
  'wrong', false, 'd0000000-0000-0000-0000-000000000002') as a2 \gset
select pg_temp.expect(
  (:'a2'::jsonb->'answer'->>'points')::int = 0
  and (:'a2'::jsonb->'finished')::boolean is true
  and (:'a2'::jsonb->'play'->>'score')::int = 1000
  and (:'a2'::jsonb->'play'->>'status') = 'finished',
  'the last answer finishes the play and keeps the total score');
select pg_temp.expect(
  public.arena_answer_challenge_question(
    'b0000000-0000-0000-0000-000000000002', :'chal'::uuid, :'q2id',
    'wrong', false, 'd0000000-0000-0000-0000-000000000002') = :'a2'::jsonb,
  'a retry of the finishing answer works after the play has finished');
select pg_temp.refused(
  format($q$select public.arena_answer_challenge_question(
      'b0000000-0000-0000-0000-000000000002', %L::uuid, %L,
      'extra', true, 'd0000000-0000-0000-0000-000000000003')$q$, :'chal', :'q2id'),
  'not running', 'a finished play refuses another answer');

select public.arena_challenge_board(
  'b0000000-0000-0000-0000-000000000002', :'chal'::uuid) as board \gset
select pg_temp.expect(
  (:'board'::jsonb->'board'->0->>'score')::int = 1000
  and (:'board'::jsonb->'board'->0->>'rank')::int = 1
  and (:'board'::jsonb->'board'->0->>'display_name') = 'Member Two'
  and (:'board'::jsonb->'board'->0->>'is_you')::boolean is true
  and (:'board'::jsonb->'board'->0->>'finished_at') is not null
  and :'board'::jsonb::text not like '%@%',
  'the challenge board shows rank, score, time and display name only');

-- -------------------------------------------------- report, leave, premium
select public.arena_report_user(
  'b0000000-0000-0000-0000-000000000002', 'squad', :'squad'::uuid,
  'b0000000-0000-0000-0000-000000000001', 'spam', '  test note  ') as report \gset
select pg_temp.expect(
  (:'report'::jsonb->>'status') = 'open'
  and exists (select 1 from public.user_reports
              where id = (:'report'::jsonb->>'id')::uuid
                and reported_id = 'b0000000-0000-0000-0000-000000000001'
                and note = 'test note'),
  'a squad member can report someone in the squad');
select pg_temp.refused(
  format($q$select public.arena_report_user(
      'b0000000-0000-0000-0000-000000000002', 'squad', %L::uuid,
      'b0000000-0000-0000-0000-000000000001', 'spam', 'again')$q$, :'squad'),
  'already reported', 'the same open report cannot be sent twice');

select public.arena_leave_squad(
  'b0000000-0000-0000-0000-000000000002', :'squad'::uuid) as left \gset
select pg_temp.expect(
  (:'left'::jsonb->>'left')::boolean is true
  and not exists (select 1 from public.squad_challenge_plays
                  where user_id = 'b0000000-0000-0000-0000-000000000002')
  and not exists (select 1 from public.squad_notices
                  where user_id = 'b0000000-0000-0000-0000-000000000002'),
  'leaving removes the member''s challenge results and notices');
select pg_temp.expect(
  (select count(*) = 1 from public.squad_members where squad_id = :'squad'::uuid),
  'the squad remains for its owner');

-- A free owner cannot add a paid-topic proposal; a paid owner can post one.
select pg_temp.refused(
  format($q$select public.arena_propose_challenge(
      'b0000000-0000-0000-0000-000000000001', %L::uuid,
      array['sq-paid'], 1, now() + interval '1 day')$q$, :'squad'),
  'premium questions', 'a free owner cannot post a premium-topic challenge');

reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.profiles
  set plan = 'premium', plan_expires_at = now() + interval '7 days'
  where id = 'b0000000-0000-0000-0000-000000000001';
set role service_role;
select public.arena_propose_challenge(
  'b0000000-0000-0000-0000-000000000001', :'squad'::uuid,
  array['sq-paid'], 1, now() + interval '1 day') as paid \gset
select pg_temp.expect(
  (:'paid'::jsonb->>'status') = 'open'
  and (:'paid'::jsonb->>'uses_premium')::boolean is true,
  'a paid owner posts a premium-topic challenge directly');

select public.arena_join_squad(
  'b0000000-0000-0000-0000-000000000002',
  (select invite_code from public.squads where id = :'squad'::uuid)) as rejoin \gset
select public.arena_leave_squad(
  'b0000000-0000-0000-0000-000000000001', :'squad'::uuid) as owner_left \gset
select pg_temp.expect(
  (:'owner_left'::jsonb->>'new_owner_id') = 'b0000000-0000-0000-0000-000000000002'
  and (select owner_id = 'b0000000-0000-0000-0000-000000000002'
         from public.squads where id = :'squad'::uuid),
  'when the owner leaves, the earliest remaining member becomes owner');

-- ------------------------------------------------------------- permissions
reset role;
select set_config('request.jwt.claim.sub', '', false);
set role authenticated;
select pg_temp.refused(
  $$select public.arena_list_squads('b0000000-0000-0000-0000-000000000001')$$,
  'permission denied', 'a signed-in app user cannot call the Arena service function');
select pg_temp.refused(
  $$select * from public.squads limit 1$$,
  '', 'a signed-in app user cannot read Arena tables directly');
reset role;

rollback;
select 'PASSED: arena squads' as result;
