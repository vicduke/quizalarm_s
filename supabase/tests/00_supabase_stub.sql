-- Stand-in for the parts of Supabase the migrations rely on, so they can
-- be tested on a plain local PostgreSQL. NEVER run this on Supabase.

do $$
begin
  if not exists (select from pg_roles where rolname = 'anon') then
    create role anon nologin;
  end if;
  if not exists (select from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin;
  end if;
  if not exists (select from pg_roles where rolname = 'service_role') then
    create role service_role nologin bypassrls;
  end if;
end $$;

create schema auth;
create table auth.users (
  id                 uuid primary key default gen_random_uuid(),
  email              text unique,
  raw_user_meta_data jsonb not null default '{}'::jsonb,
  created_at         timestamptz not null default now(),
  last_sign_in_at    timestamptz,
  email_confirmed_at timestamptz
);

-- Supabase reads the signed-in user's id from the request's token.
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;
grant usage on schema auth to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;

-- Stand-in for Supabase Realtime's private-channel permission table.
create schema realtime;
create table realtime.messages (
  id          bigint generated always as identity primary key,
  topic       text not null,
  extension   text not null default 'broadcast',
  payload     jsonb,
  event       text,
  private     boolean not null default true,
  inserted_at timestamptz not null default now()
);
alter table realtime.messages enable row level security;

-- The channel being checked by Realtime's RLS policy.
create function realtime.topic() returns text language sql stable as $$
  select nullif(current_setting('request.realtime.topic', true), '');
$$;
grant usage on schema realtime to anon, authenticated, service_role;
grant execute on function realtime.topic() to anon, authenticated, service_role;
grant select on realtime.messages to authenticated;
grant all on realtime.messages to service_role;
grant usage, select on all sequences in schema realtime to service_role;
