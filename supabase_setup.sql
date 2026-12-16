-- ============================================================================
--  AETHER — Random Stranger Chat & Dating Platform
--  Complete Supabase setup: schema, indexes, triggers, RLS, RPC functions.
--  Run this ONCE in Supabase Studio > SQL Editor (as project owner).
--  Idempotent: safe to re-run.
-- ============================================================================

create extension if not exists "uuid-ossp";
create extension if not exists pgcrypto;

-- ============================================================================
-- 1. TABLES
-- ============================================================================

-- ---------------------------------------------------------------- profiles --
create table if not exists public.profiles (
  id            uuid primary key references auth.users (id) on delete cascade,
  full_name     text        not null default 'Guest',
  dob           date,
  gender        text        not null default 'other'
                  check (gender in ('male','female','nonbinary','other')),
  interested_in text[]      not null default '{}',
  country       text        not null default '',
  bio           text        not null default '',
  interests     text[]      not null default '{}',
  avatar_url    text,
  pref_gender   text[]      not null default '{}',
  pref_country  text[]      not null default '{}',
  pref_mode     text        not null default 'text' check (pref_mode in ('text','video')),
  is_online     boolean     not null default false,
  last_seen     timestamptz not null default now(),
  is_banned     boolean     not null default false,
  is_admin      boolean     not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

alter table public.profiles add column if not exists pref_gender  text[] not null default '{}';
alter table public.profiles add column if not exists pref_country text[] not null default '{}';
alter table public.profiles add column if not exists pref_mode    text   not null default 'text';

create index if not exists profiles_last_seen_idx on public.profiles (last_seen desc);
create index if not exists profiles_gender_idx    on public.profiles (gender);
create index if not exists profiles_country_idx   on public.profiles (lower(country));

-- -------------------------------------------------------- matchmaking_queue --
create table if not exists public.matchmaking_queue (
  user_id      uuid primary key references public.profiles (id) on delete cascade,
  mode         text        not null default 'text' check (mode in ('text','video')),
  gender_pref  text[]      not null default '{}',
  country_pref text[]      not null default '{}',
  interests    text[]      not null default '{}',
  status       text        not null default 'searching'
                 check (status in ('searching','matched','cancelled')),
  session_id   uuid,
  created_at   timestamptz not null default now(),
  last_seen    timestamptz not null default now()
);

create index if not exists queue_status_idx on public.matchmaking_queue (status, last_seen desc);
create index if not exists queue_session_idx on public.matchmaking_queue (session_id);

-- ------------------------------------------------------------ chat_sessions --
create table if not exists public.chat_sessions (
  id           uuid primary key default gen_random_uuid(),
  mode         text        not null default 'text' check (mode in ('text','video')),
  user_a       uuid        not null references public.profiles (id) on delete cascade,
  user_b       uuid        not null references public.profiles (id) on delete cascade,
  status       text        not null default 'active' check (status in ('active','ended')),
  ended_by     uuid,
  ended_reason text,
  created_at   timestamptz not null default now(),
  ended_at     timestamptz,
  constraint chat_sessions_distinct_users check (user_a <> user_b)
);

create index if not exists sessions_a_idx on public.chat_sessions (user_a, created_at desc);
create index if not exists sessions_b_idx on public.chat_sessions (user_b, created_at desc);
create index if not exists sessions_status_idx on public.chat_sessions (status);

-- ----------------------------------------------------------------- messages --
create table if not exists public.messages (
  id         uuid primary key default gen_random_uuid(),
  session_id uuid        not null references public.chat_sessions (id) on delete cascade,
  sender_id  uuid        not null references public.profiles (id) on delete cascade,
  content    text        not null check (char_length(content) between 1 and 2000),
  created_at timestamptz not null default now()
);

create index if not exists messages_session_idx on public.messages (session_id, created_at);
create index if not exists messages_sender_idx  on public.messages (sender_id, created_at desc);

-- ------------------------------------------------------------------- blocks --
create table if not exists public.blocks (
  blocker_id uuid not null references public.profiles (id) on delete cascade,
  blocked_id uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  constraint blocks_no_self check (blocker_id <> blocked_id)
);

create index if not exists blocks_blocked_idx on public.blocks (blocked_id);

-- ------------------------------------------------------------------ reports --
create table if not exists public.reports (
  id          uuid primary key default gen_random_uuid(),
  reporter_id uuid        not null references public.profiles (id) on delete cascade,
  reported_id uuid        not null references public.profiles (id) on delete cascade,
  session_id  uuid        references public.chat_sessions (id) on delete set null,
  reason      text        not null,
  details     text        not null default '',
  status      text        not null default 'open'
                check (status in ('open','reviewing','actioned','dismissed')),
  created_at  timestamptz not null default now(),
  constraint reports_no_self check (reporter_id <> reported_id)
);

create index if not exists reports_reported_idx on public.reports (reported_id, created_at desc);
create index if not exists reports_status_idx   on public.reports (status);

-- ---------------------------------------------------------------- favorites --
create table if not exists public.favorites (
  user_id     uuid not null references public.profiles (id) on delete cascade,
  favorite_id uuid not null references public.profiles (id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (user_id, favorite_id),
  constraint favorites_no_self check (user_id <> favorite_id)
);

-- ------------------------------------------------------------ notifications --
create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid        not null references public.profiles (id) on delete cascade,
  type       text        not null,
  title      text        not null default '',
  body       text        not null default '',
  data       jsonb       not null default '{}'::jsonb,
  is_read    boolean     not null default false,
  created_at timestamptz not null default now()
);

create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);

-- ----------------------------------------------------------- webrtc_signals --
-- Ephemeral WebRTC signalling mailbox (offer / answer / ice).
create table if not exists public.webrtc_signals (
  id         uuid primary key default gen_random_uuid(),
  session_id uuid        not null references public.chat_sessions (id) on delete cascade,
  sender_id  uuid        not null references public.profiles (id) on delete cascade,
  kind       text        not null check (kind in ('offer','answer','ice','bye')),
  payload    jsonb       not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists signals_session_idx on public.webrtc_signals (session_id, created_at);

-- ============================================================================
-- 2. TRIGGERS / HELPER FUNCTIONS
-- ============================================================================

-- keep updated_at fresh ------------------------------------------------------
create or replace function public.tg_touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles
  for each row execute function public.tg_touch_updated_at();

-- 18+ enforcement + privilege-lock -------------------------------------------
create or replace function public.tg_guard_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    -- privilege flags can never be set by the client; promote admins with SQL
    new.is_admin  := false;
    new.is_banned := false;
    if new.dob is null then
      raise exception 'DATE_OF_BIRTH_REQUIRED';
    end if;
    if new.dob > (current_date - interval '18 years') then
      raise exception 'AGE_RESTRICTED: you must be 18 or older';
    end if;
    return new;
  end if;

  -- UPDATE: a user may never change their OWN privilege flags through the API.
  -- Moderators (touching someone else's row) and SQL/service-role operations
  -- are still allowed to change them.
  if new.is_admin is distinct from old.is_admin
     and auth.uid() is not distinct from old.id then
    new.is_admin := old.is_admin;
  end if;
  if new.is_banned is distinct from old.is_banned
     and auth.uid() is not distinct from old.id then
    new.is_banned := old.is_banned;
  end if;
  if new.dob is distinct from old.dob and new.dob > (current_date - interval '18 years') then
    raise exception 'AGE_RESTRICTED: you must be 18 or older';
  end if;
  return new;
end $$;

drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before insert or update on public.profiles
  for each row execute function public.tg_guard_profile();

-- auto-create a profile for every new auth user ------------------------------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_dob     date;
  v_gender  text;
  v_inter   text[];
  v_country text;
begin
  begin
    v_dob := nullif(new.raw_user_meta_data ->> 'dob', '')::date;
  exception when others then
    v_dob := null;
  end;

  v_gender := coalesce(nullif(new.raw_user_meta_data ->> 'gender', ''), 'other');
  if v_gender not in ('male','female','nonbinary','other') then
    v_gender := 'other';
  end if;

  select coalesce(array_agg(value::text), '{}')
    into v_inter
    from jsonb_array_elements_text(
           coalesce(new.raw_user_meta_data -> 'interested_in', '[]'::jsonb)) as value;

  v_country := coalesce(new.raw_user_meta_data ->> 'country', '');

  insert into public.profiles (id, full_name, dob, gender, interested_in, country)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data ->> 'full_name', ''), 'Guest'),
    v_dob,
    v_gender,
    v_inter,
    v_country
  )
  on conflict (id) do nothing;

  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- message hygiene + rate limiting --------------------------------------------
create or replace function public.tg_message_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_count int;
begin
  if btrim(new.content) = '' then
    raise exception 'EMPTY_MESSAGE';
  end if;

  select count(*) into v_count
    from public.messages
   where sender_id = new.sender_id
     and created_at > now() - interval '10 seconds';

  if v_count >= 15 then
    raise exception 'RATE_LIMIT: slow down (% messages in 10s)', v_count;
  end if;

  return new;
end $$;

drop trigger if exists messages_guard on public.messages;
create trigger messages_guard before insert on public.messages
  for each row execute function public.tg_message_guard();

-- report rate limiting --------------------------------------------------------
create or replace function public.tg_report_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_count int;
begin
  select count(*) into v_count
    from public.reports
   where reporter_id = new.reporter_id
     and created_at > now() - interval '1 hour';

  if v_count >= 10 then
    raise exception 'RATE_LIMIT: too many reports submitted';
  end if;

  return new;
end $$;

drop trigger if exists reports_guard on public.reports;
create trigger reports_guard before insert on public.reports
  for each row execute function public.tg_report_guard();

-- ============================================================================
-- 3. MATCHMAKING ENGINE  (SECURITY DEFINER — never trust the client)
-- ============================================================================

-- A single global advisory lock serialises the whole match step, so two
-- concurrent enqueues can never hand the same partner to two people.
create or replace function public.mm_try_match(p_user uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  me    public.matchmaking_queue;
  cand  public.matchmaking_queue;
  me_p  public.profiles;
  sid   uuid;
begin
  perform pg_advisory_xact_lock(918273645);

  select * into me from public.matchmaking_queue where user_id = p_user for update;
  if me is null then return null; end if;

  if me.session_id is not null then
    -- A ticket may only hand back a session that is still live: active, recent,
    -- and with a partner who has heart-beaten in the last 90 seconds. Anything
    -- else is a leftover from a previous day (closed tab, missed end_session)
    -- and must never be presented as a connection.
    if exists (
      select 1
        from public.chat_sessions s
        join public.profiles pa
          on pa.id = case when s.user_a = me.user_id then s.user_b else s.user_a end
       where s.id = me.session_id
         and s.status = 'active'
         and s.created_at > now() - interval '10 minutes'
         and pa.last_seen  > now() - interval '90 seconds'
    ) then
      return me.session_id;
    end if;

    update public.matchmaking_queue
       set status = 'searching', session_id = null, last_seen = now()
     where user_id = me.user_id;
    me.status := 'searching';
    me.session_id := null;
  end if;

  if me.status <> 'searching' then return null; end if;

  select * into me_p from public.profiles where id = p_user;

  select q.* into cand
    from public.matchmaking_queue q
    join public.profiles p on p.id = q.user_id
   where q.user_id <> p_user
     and q.status = 'searching'
     and q.session_id is null
     and q.last_seen > now() - interval '45 seconds'
     and p.is_banned = false
     and p.dob is not null
     -- my preferences about them
     and (cardinality(me.gender_pref) = 0  or p.gender = any (me.gender_pref))
     and (cardinality(me.country_pref) = 0 or lower(p.country) = any (
            select lower(c) from unnest(me.country_pref) c))
     -- their preferences about me
     and (cardinality(q.gender_pref) = 0  or me_p.gender = any (q.gender_pref))
     and (cardinality(q.country_pref) = 0 or lower(me_p.country) = any (
            select lower(c) from unnest(q.country_pref) c))
     -- never both-mode mismatch free: text<->text and video<->video preferred,
     -- but a text match may form with a video searcher (both can switch)
     -- blocks in either direction
     and not exists (
           select 1 from public.blocks b
            where (b.blocker_id = me.user_id and b.blocked_id = q.user_id)
               or (b.blocker_id = q.user_id and b.blocked_id = me.user_id))
     -- no repeat match with the same person in the last 6 hours
     and not exists (
           select 1 from public.chat_sessions s
            where s.created_at > now() - interval '6 hours'
              and ((s.user_a = me.user_id and s.user_b = q.user_id)
                or (s.user_a = q.user_id and s.user_b = me.user_id)))
   order by
     (q.mode = me.mode) desc,                                     -- same mode first
     cardinality(array(select unnest(q.interests) intersect select unnest(me.interests))) desc,
     q.created_at asc
   limit 1
   for update of q skip locked;

  if cand is null then
    return null;
  end if;

  insert into public.chat_sessions (mode, user_a, user_b)
  values (me.mode, me.user_id, cand.user_id)
  returning id into sid;

  update public.matchmaking_queue
     set status = 'matched', session_id = sid, last_seen = now()
   where user_id in (me.user_id, cand.user_id);

  insert into public.notifications (user_id, type, title, body, data)
  values
    (me.user_id,   'match', 'Match found', 'You are now connected with a stranger.',
      jsonb_build_object('session_id', sid)),
    (cand.user_id, 'match', 'Match found', 'You are now connected with a stranger.',
      jsonb_build_object('session_id', sid));

  return sid;
end $$;

-- enqueue (or return an existing match) --------------------------------------
create or replace function public.mm_enqueue(
  p_mode         text,
  p_gender_pref  text[] default '{}',
  p_country_pref text[] default '{}',
  p_interests    text[] default '{}'
)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  p   public.profiles;
  sid uuid;
begin
  if uid is null then raise exception 'NOT_AUTHENTICATED'; end if;

  select * into p from public.profiles where id = uid;
  if p is null then raise exception 'PROFILE_MISSING'; end if;
  if p.is_banned then raise exception 'ACCOUNT_SUSPENDED'; end if;
  if p.dob is null or p.dob > (current_date - interval '18 years') then
    raise exception 'AGE_RESTRICTED';
  end if;

  -- expire dead queue entries
  update public.matchmaking_queue
     set status = 'cancelled'
   where status = 'searching'
     and last_seen < now() - interval '45 seconds';

  -- a user can only ever hold one queue row
  insert into public.matchmaking_queue as q
    (user_id, mode, gender_pref, country_pref, interests, status, session_id, created_at, last_seen)
  values
    (uid, coalesce(nullif(p_mode,''),'text'), coalesce(p_gender_pref,'{}'),
     coalesce(p_country_pref,'{}'), coalesce(p_interests,'{}'), 'searching', null, now(), now())
  on conflict (user_id) do update
     set mode         = excluded.mode,
         gender_pref  = excluded.gender_pref,
         country_pref = excluded.country_pref,
         interests    = excluded.interests,
         -- Always start a NEW search. Reusing a previous ticket is what made an
         -- old session look like a fresh match; the old reference is dropped here.
         status       = 'searching',
         session_id   = null,
         created_at   = now(),
         last_seen    = now();

  sid := public.mm_try_match(uid);

  if sid is not null then
    return jsonb_build_object('status','matched','session_id', sid);
  end if;

  return jsonb_build_object('status','queued','session_id', null);
end $$;

-- heartbeat / poll: keeps the ticket alive and retries matching --------------
create or replace function public.mm_heartbeat()
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  q   public.matchmaking_queue;
  sid uuid;
begin
  if uid is null then raise exception 'NOT_AUTHENTICATED'; end if;

  update public.profiles set is_online = true, last_seen = now() where id = uid;

  select * into q from public.matchmaking_queue where user_id = uid;
  if q is null then
    return jsonb_build_object('status','idle','session_id', null);
  end if;

  if q.session_id is not null then
    if exists (
      select 1
        from public.chat_sessions s
        join public.profiles pa
          on pa.id = case when s.user_a = uid then s.user_b else s.user_a end
       where s.id = q.session_id
         and s.status = 'active'
         and s.created_at > now() - interval '10 minutes'
         and pa.last_seen  > now() - interval '90 seconds'
    ) then
      return jsonb_build_object('status','matched','session_id', q.session_id);
    end if;

    -- stale reference: clear it and keep looking for someone who is really there
    update public.matchmaking_queue
       set status = 'searching', session_id = null, last_seen = now()
     where user_id = uid;
    q.status := 'searching';
    q.session_id := null;
  end if;

  if q.status <> 'searching' then
    return jsonb_build_object('status', q.status, 'session_id', null);
  end if;

  update public.matchmaking_queue set last_seen = now() where user_id = uid;

  sid := public.mm_try_match(uid);
  if sid is not null then
    return jsonb_build_object('status','matched','session_id', sid);
  end if;

  return jsonb_build_object('status','queued','session_id', null);
end $$;

-- cancel search ---------------------------------------------------------------
create or replace function public.mm_cancel()
returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then return; end if;
  delete from public.matchmaking_queue where user_id = uid;
end $$;

-- leave a session ("Next" / "End") and optionally re-queue --------------------
create or replace function public.end_session(
  p_session uuid,
  p_reason  text default 'left'
)
returns boolean
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  s   public.chat_sessions;
begin
  if uid is null then raise exception 'NOT_AUTHENTICATED'; end if;

  select * into s from public.chat_sessions where id = p_session for update;
  if s is null then return false; end if;
  if uid not in (s.user_a, s.user_b) then raise exception 'NOT_A_PARTICIPANT'; end if;

  if s.status = 'active' then
    update public.chat_sessions
       set status = 'ended', ended_by = uid, ended_reason = p_reason, ended_at = now()
     where id = p_session;
  end if;

  -- clear any queue ticket pointing at this session
  delete from public.matchmaking_queue
   where user_id in (s.user_a, s.user_b) and session_id = p_session;

  -- remove stale signalling rows
  delete from public.webrtc_signals where session_id = p_session;

  insert into public.notifications (user_id, type, title, body, data)
  select other_id, 'session_end', 'Chat ended',
         'The stranger has left the conversation.',
         jsonb_build_object('session_id', p_session)
    from (select case when uid = s.user_a then s.user_b else s.user_a end as other_id) o
   where p_reason <> 'left';

  return true;
end $$;

-- report a user ---------------------------------------------------------------
create or replace function public.submit_report(
  p_reported uuid,
  p_reason   text,
  p_details  text default '',
  p_session  uuid default null
)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  rid uuid;
begin
  if uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if uid = p_reported then raise exception 'CANNOT_REPORT_SELF'; end if;

  insert into public.reports (reporter_id, reported_id, session_id, reason, details)
  values (uid, p_reported, p_session, p_reason, coalesce(p_details,''))
  returning id into rid;

  -- auto-block the reported user so they cannot be matched again
  insert into public.blocks (blocker_id, blocked_id)
  values (uid, p_reported)
  on conflict do nothing;

  return rid;
end $$;

-- block / unblock -------------------------------------------------------------
create or replace function public.block_user(p_user uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if uid = p_user then raise exception 'CANNOT_BLOCK_SELF'; end if;

  insert into public.blocks (blocker_id, blocked_id) values (uid, p_user)
  on conflict do nothing;

  delete from public.matchmaking_queue
   where user_id in (uid, p_user)
     and status = 'searching';

  delete from public.favorites where user_id = uid and favorite_id = p_user;
  delete from public.favorites where user_id = p_user and favorite_id = uid;

  -- close any shared live session
  update public.chat_sessions
     set status = 'ended', ended_by = uid, ended_reason = 'blocked', ended_at = now()
   where status = 'active' and uid in (user_a, user_b) and p_user in (user_a, user_b);
end $$;

create or replace function public.unblock_user(p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.blocks where blocker_id = auth.uid() and blocked_id = p_user;
end $$;

-- delete my account ----------------------------------------------------------
-- Removes the auth user; ON DELETE CASCADE wipes profile, sessions, messages,
-- blocks, reports, favourites and notifications.
create or replace function public.delete_my_account()
returns boolean
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  delete from auth.users where id = uid;
  return true;
end $$;

-- admin: ban / unban ---------------------------------------------------------
create or replace function public.admin_set_ban(p_user uuid, p_banned boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and is_admin) then
    raise exception 'ADMIN_ONLY';
  end if;
  update public.profiles set is_banned = p_banned where id = p_user;

  if p_banned then
    delete from public.matchmaking_queue where user_id = p_user;
    update public.chat_sessions
       set status='ended', ended_reason='banned', ended_at=now()
     where status='active' and p_user in (user_a, user_b);
  end if;
end $$;

-- ============================================================================
-- 4. ROW LEVEL SECURITY
-- ============================================================================

alter table public.profiles          enable row level security;
alter table public.matchmaking_queue enable row level security;
alter table public.chat_sessions     enable row level security;
alter table public.messages          enable row level security;
alter table public.blocks            enable row level security;
alter table public.reports           enable row level security;
alter table public.favorites         enable row level security;
alter table public.notifications     enable row level security;
alter table public.webrtc_signals    enable row level security;

-- ---------------------------------------------------------------- profiles --
drop policy if exists "profiles readable by signed-in users" on public.profiles;
create policy "profiles readable by signed-in users"
  on public.profiles for select to authenticated using (true);

drop policy if exists "profiles update own" on public.profiles;
create policy "profiles update own"
  on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "profiles insert own" on public.profiles;
create policy "profiles insert own"
  on public.profiles for insert to authenticated with check (id = auth.uid());

drop policy if exists "profiles delete own" on public.profiles;
create policy "profiles delete own"
  on public.profiles for delete to authenticated using (id = auth.uid());

-- -------------------------------------------------------- matchmaking_queue --
-- Read-only for the owner (needed for realtime); every write goes through RPC.
drop policy if exists "queue select own" on public.matchmaking_queue;
create policy "queue select own"
  on public.matchmaking_queue for select to authenticated using (user_id = auth.uid());

-- ------------------------------------------------------------ chat_sessions --
drop policy if exists "sessions select participant" on public.chat_sessions;
create policy "sessions select participant"
  on public.chat_sessions for select to authenticated
  using (auth.uid() in (user_a, user_b));

-- ----------------------------------------------------------------- messages --
drop policy if exists "messages select participant" on public.messages;
create policy "messages select participant"
  on public.messages for select to authenticated
  using (exists (
    select 1 from public.chat_sessions s
     where s.id = messages.session_id and auth.uid() in (s.user_a, s.user_b)));

drop policy if exists "messages insert participant" on public.messages;
create policy "messages insert participant"
  on public.messages for insert to authenticated
  with check (
    sender_id = auth.uid()
    and exists (
      select 1 from public.chat_sessions s
       where s.id = messages.session_id
         and s.status = 'active'
         and auth.uid() in (s.user_a, s.user_b)));

-- ------------------------------------------------------------------- blocks --
drop policy if exists "blocks select involved" on public.blocks;
create policy "blocks select involved"
  on public.blocks for select to authenticated
  using (auth.uid() in (blocker_id, blocked_id));

drop policy if exists "blocks insert own" on public.blocks;
create policy "blocks insert own"
  on public.blocks for insert to authenticated with check (blocker_id = auth.uid());

drop policy if exists "blocks delete own" on public.blocks;
create policy "blocks delete own"
  on public.blocks for delete to authenticated using (blocker_id = auth.uid());

-- ------------------------------------------------------------------ reports --
drop policy if exists "reports select own or admin" on public.reports;
create policy "reports select own or admin"
  on public.reports for select to authenticated
  using (
    reporter_id = auth.uid()
    or exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin)
  );

drop policy if exists "reports insert own" on public.reports;
create policy "reports insert own"
  on public.reports for insert to authenticated with check (reporter_id = auth.uid());

drop policy if exists "reports admin update" on public.reports;
create policy "reports admin update"
  on public.reports for update to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin))
  with check (exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin));

-- ---------------------------------------------------------------- favorites --
drop policy if exists "favorites select own" on public.favorites;
create policy "favorites select own"
  on public.favorites for select to authenticated using (user_id = auth.uid());

drop policy if exists "favorites insert own" on public.favorites;
create policy "favorites insert own"
  on public.favorites for insert to authenticated with check (user_id = auth.uid());

drop policy if exists "favorites update own" on public.favorites;
create policy "favorites update own"
  on public.favorites for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "favorites delete own" on public.favorites;
create policy "favorites delete own"
  on public.favorites for delete to authenticated using (user_id = auth.uid());

-- ------------------------------------------------------------ notifications --
drop policy if exists "notifications select own" on public.notifications;
create policy "notifications select own"
  on public.notifications for select to authenticated using (user_id = auth.uid());

drop policy if exists "notifications update own" on public.notifications;
create policy "notifications update own"
  on public.notifications for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "notifications delete own" on public.notifications;
create policy "notifications delete own"
  on public.notifications for delete to authenticated using (user_id = auth.uid());

-- ----------------------------------------------------------- webrtc_signals --
drop policy if exists "signals select participant" on public.webrtc_signals;
create policy "signals select participant"
  on public.webrtc_signals for select to authenticated
  using (exists (
    select 1 from public.chat_sessions s
     where s.id = webrtc_signals.session_id
       and s.status = 'active'
       and auth.uid() in (s.user_a, s.user_b)));

drop policy if exists "signals insert participant" on public.webrtc_signals;
create policy "signals insert participant"
  on public.webrtc_signals for insert to authenticated
  with check (
    sender_id = auth.uid()
    and exists (
      select 1 from public.chat_sessions s
       where s.id = webrtc_signals.session_id
         and s.status = 'active'
         and auth.uid() in (s.user_a, s.user_b)));

-- ============================================================================
-- 5. REALTIME PUBLICATION
-- ============================================================================

do $$
declare t text;
begin
  foreach t in array array[
    'profiles','matchmaking_queue','chat_sessions','messages',
    'notifications','webrtc_signals','blocks'
  ] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null;
              when undefined_object then null;
    end;
  end loop;
end $$;

-- ============================================================================
-- 6. STORAGE (avatars)
-- ============================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 5242880,
        array['image/png','image/jpeg','image/webp','image/gif'])
on conflict (id) do update
  set public = true,
      file_size_limit = 5242880,
      allowed_mime_types = array['image/png','image/jpeg','image/webp','image/gif'];

drop policy if exists "avatars public read" on storage.objects;
create policy "avatars public read"
  on storage.objects for select using (bucket_id = 'avatars');

drop policy if exists "avatars owner insert" on storage.objects;
create policy "avatars owner insert"
  on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "avatars owner update" on storage.objects;
create policy "avatars owner update"
  on storage.objects for update to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "avatars owner delete" on storage.objects;
create policy "avatars owner delete"
  on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

-- ============================================================================
-- 7. GRANTS
-- ============================================================================
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
revoke all on public.webrtc_signals from anon;

-- RPCs are for signed-in users only. (They already reject anonymous callers,
-- this just removes the default PUBLIC execute grant.)
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('mm_enqueue','mm_heartbeat','mm_cancel','mm_try_match',
                         'end_session','submit_report','block_user','unblock_user',
                         'delete_my_account','admin_set_ban')
  loop
    execute format('revoke execute on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;

-- ============================================================================
-- 8. PROMOTE YOURSELF TO ADMIN (run once, change the e-mail)
-- ============================================================================
-- update public.profiles p
--    set is_admin = true
--   from auth.users u
--  where u.id = p.id and u.email = 'you@example.com';
