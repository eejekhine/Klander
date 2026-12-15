-- Klander database schema (Supabase / Postgres 17)
-- Every migration applied to project `klander` (davompbqkwiiiecfuthx), in order, exported 15 December 2026.
-- Run top to bottom on a new Supabase project. Later sections alter and replace earlier ones.
-- Left out: two one-off data changes for a single account (schedule token seed, shift category backfill).
-- Secret values are not stored here: the database generates them, or the push function does on first run.
-- On a new project, change the Edge Function URLs below to the new project's address.
-- The gym_*, gymnify_state, schedule_tokens and private.flow_sync objects belong to other projects.

-- ============================================================
-- 20261007000403  init_profiles_categories_events
-- ============================================================
create extension if not exists citext with schema extensions;

-- PROFILES
create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username extensions.citext unique check (username ~ '^[a-zA-Z0-9_]{3,20}$'),
  display_name text check (char_length(display_name) <= 50),
  avatar_url text,
  colour text not null default '#2b4cff' check (colour ~ '^#[0-9a-fA-F]{6}$'),
  timezone text not null default 'Europe/London',
  theme text not null default 'system' check (theme in ('system','light','dark')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.profiles enable row level security;

create policy "Signed-in users can view profiles" on public.profiles
  for select to authenticated using (true);
create policy "Users update own profile" on public.profiles
  for update to authenticated using ((select auth.uid()) = id) with check ((select auth.uid()) = id);

-- CATEGORIES
create table public.categories (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 30),
  colour text not null check (colour ~ '^#[0-9a-fA-F]{6}$'),
  sort int not null default 0,
  created_at timestamptz not null default now()
);
create index categories_user_idx on public.categories(user_id);
alter table public.categories enable row level security;
create policy "Users manage own categories" on public.categories
  for all to authenticated using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

-- EVENTS
create table public.events (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 120),
  notes text check (char_length(notes) <= 2000),
  location text check (char_length(location) <= 200),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  all_day boolean not null default false,
  category_id uuid references public.categories(id) on delete set null,
  visibility text not null default 'friends' check (visibility in ('friends','busy','private')),
  rrule text,
  source text not null default 'manual' check (source in ('manual','text','photo','import')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ends_at >= starts_at)
);
create index events_owner_start_idx on public.events(owner_id, starts_at);
create index events_category_idx on public.events(category_id);
alter table public.events enable row level security;
create policy "Users manage own events" on public.events
  for all to authenticated using ((select auth.uid()) = owner_id) with check ((select auth.uid()) = owner_id);

-- updated_at trigger
create or replace function public.touch_updated_at() returns trigger
language plpgsql set search_path = '' as $$
begin new.updated_at = now(); return new; end; $$;
create trigger profiles_touch before update on public.profiles for each row execute function public.touch_updated_at();
create trigger events_touch before update on public.events for each row execute function public.touch_updated_at();

-- New user -> profile + default categories
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, display_name, avatar_url)
  values (new.id,
          coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name'),
          new.raw_user_meta_data->>'avatar_url');
  insert into public.categories (user_id, name, colour, sort) values
    (new.id, 'Work', '#f08c1a', 0),
    (new.id, 'Uni', '#2b4cff', 1),
    (new.id, 'Sport', '#1f9d63', 2),
    (new.id, 'Social', '#e0477a', 3),
    (new.id, 'Personal', '#7a4ee0', 4);
  return new;
end; $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- AVATARS bucket (public read, owner-only write in own folder)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 2097152, array['image/jpeg','image/png','image/webp']);

create policy "Users upload own avatar" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy "Users update own avatar" on storage.objects for update to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy "Users delete own avatar" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- ============================================================
-- 20261007000537  events_exdates
-- ============================================================
alter table public.events add column exdates timestamptz[] not null default '{}';

-- ============================================================
-- 20261007130313  friends
-- ============================================================
-- FRIENDSHIPS
create table public.friendships (
  id uuid primary key default gen_random_uuid(),
  requester uuid not null references public.profiles(id) on delete cascade,
  addressee uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  check (requester <> addressee)
);
create unique index friendships_pair_idx on public.friendships (least(requester, addressee), greatest(requester, addressee));
create index friendships_addressee_idx on public.friendships (addressee);
create index friendships_requester_idx on public.friendships (requester);
alter table public.friendships enable row level security;

create policy "See own friendships" on public.friendships for select to authenticated
  using ((select auth.uid()) in (requester, addressee));
create policy "Accept requests sent to you" on public.friendships for update to authenticated
  using ((select auth.uid()) = addressee) with check ((select auth.uid()) = addressee and status = 'accepted');
create policy "Remove own friendships" on public.friendships for delete to authenticated
  using ((select auth.uid()) in (requester, addressee));
-- inserts only happen through the functions below; only the status column can be updated directly
revoke insert, update on public.friendships from authenticated, anon;
grant update (status) on public.friendships to authenticated;

-- INVITE CODES (private to their owner)
create table public.invite_codes (
  code text primary key default encode(extensions.gen_random_bytes(9), 'hex'),
  user_id uuid not null unique references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.invite_codes enable row level security;
create policy "See own invite code" on public.invite_codes for select to authenticated
  using ((select auth.uid()) = user_id);

-- Send a friend request by username. If they already asked you, it becomes a friendship.
create or replace function public.send_friend_request(target_username text)
returns text language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); target uuid; existing public.friendships;
begin
  if me is null then raise exception 'Not signed in'; end if;
  select id into target from public.profiles where username = target_username::extensions.citext;
  if target is null then return 'not_found'; end if;
  if target = me then return 'self'; end if;
  select * into existing from public.friendships
    where least(requester, addressee) = least(me, target) and greatest(requester, addressee) = greatest(me, target);
  if found then
    if existing.status = 'accepted' then return 'already_friends'; end if;
    if existing.addressee = me then
      update public.friendships set status = 'accepted' where id = existing.id;
      return 'accepted';
    end if;
    return 'already_sent';
  end if;
  insert into public.friendships (requester, addressee) values (me, target);
  return 'sent';
end; $$;

-- Get (or create) my invite code
create or replace function public.my_invite_code()
returns text language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); c text;
begin
  if me is null then raise exception 'Not signed in'; end if;
  select code into c from public.invite_codes where user_id = me;
  if c is null then insert into public.invite_codes (user_id) values (me) returning code into c; end if;
  return c;
end; $$;

-- Accept an invite link: instantly friends with whoever owns the code
create or replace function public.accept_invite(invite text)
returns text language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); owner uuid; existing public.friendships; uname text;
begin
  if me is null then raise exception 'Not signed in'; end if;
  select user_id into owner from public.invite_codes where code = invite;
  if owner is null then return 'invalid'; end if;
  select username into uname from public.profiles where id = owner;
  if owner = me then return 'self'; end if;
  select * into existing from public.friendships
    where least(requester, addressee) = least(me, owner) and greatest(requester, addressee) = greatest(me, owner);
  if found then
    update public.friendships set status = 'accepted' where id = existing.id;
  else
    insert into public.friendships (requester, addressee, status) values (owner, me, 'accepted');
  end if;
  return coalesce(uname, 'ok');
end; $$;

-- Friends' events, with privacy applied on the server:
--   private -> never returned; busy -> title/location hidden; notes are never shared
create or replace function public.friend_events()
returns table (id uuid, owner_id uuid, title text, location text, starts_at timestamptz, ends_at timestamptz,
               all_day boolean, visibility text, rrule text, exdates timestamptz[])
language sql stable security definer set search_path = '' as $$
  select e.id, e.owner_id,
         case when e.visibility = 'busy' then 'Busy' else e.title end,
         case when e.visibility = 'busy' then null else e.location end,
         e.starts_at, e.ends_at, e.all_day, e.visibility, e.rrule, e.exdates
  from public.events e
  join public.friendships f on f.status = 'accepted'
   and ((f.requester = (select auth.uid()) and f.addressee = e.owner_id)
     or (f.addressee = (select auth.uid()) and f.requester = e.owner_id))
  where e.visibility <> 'private';
$$;

revoke execute on function public.send_friend_request(text), public.my_invite_code(), public.accept_invite(text), public.friend_events() from public, anon;
grant execute on function public.send_friend_request(text), public.my_invite_code(), public.accept_invite(text), public.friend_events() to authenticated;

-- ============================================================
-- 20261007143940  calendar_sources_and_activity
-- ============================================================
-- Friendship check used by policies
create or replace function public.is_friend(other uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.friendships f
    where f.status = 'accepted'
      and ((f.requester = (select auth.uid()) and f.addressee = other)
        or (f.addressee = (select auth.uid()) and f.requester = other)));
$$;
revoke execute on function public.is_friend(uuid) from public, anon;
grant execute on function public.is_friend(uuid) to authenticated;

-- CALENDAR SOURCES (imported .ics / webcal links)
create table public.calendar_sources (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 60),
  url text not null check (url ~* '^(https?|webcal)://'),
  category_id uuid references public.categories(id) on delete set null,
  visibility text not null default 'busy' check (visibility in ('friends','busy','private')),
  last_synced_at timestamptz,
  last_error text,
  event_count int not null default 0,
  created_at timestamptz not null default now()
);
create index calendar_sources_user_idx on public.calendar_sources(user_id);
create index calendar_sources_category_idx on public.calendar_sources(category_id);
alter table public.calendar_sources enable row level security;
create policy "Users manage own calendar sources" on public.calendar_sources for all to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

alter table public.events add column source_id uuid references public.calendar_sources(id) on delete cascade;
alter table public.events add column external_uid text;
create unique index events_source_uid_idx on public.events(source_id, external_uid) where source_id is not null;
alter table public.events drop constraint if exists events_title_check;
alter table public.events add constraint events_title_check check (char_length(title) between 1 and 300);

-- FEED TOKENS (secret subscribe link per user)
create table public.feed_tokens (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  token text not null unique default encode(extensions.gen_random_bytes(18), 'hex'),
  created_at timestamptz not null default now()
);
alter table public.feed_tokens enable row level security;
create policy "See own feed token" on public.feed_tokens for select to authenticated
  using ((select auth.uid()) = user_id);

create or replace function public.my_feed_token(reset boolean default false)
returns text language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); t text;
begin
  if me is null then raise exception 'Not signed in'; end if;
  if reset then delete from public.feed_tokens where user_id = me; end if;
  select token into t from public.feed_tokens where user_id = me;
  if t is null then insert into public.feed_tokens (user_id) values (me) returning token into t; end if;
  return t;
end; $$;
revoke execute on function public.my_feed_token(boolean) from public, anon;
grant execute on function public.my_feed_token(boolean) to authenticated;

-- ACTIVITY (what friends see in the feed, and what triggers live refresh)
create table public.activity (
  id bigint generated always as identity primary key,
  actor uuid not null references public.profiles(id) on delete cascade,
  verb text not null check (verb in ('added','changed','removed','synced')),
  title text,
  starts_at timestamptz,
  created_at timestamptz not null default now()
);
create index activity_actor_created_idx on public.activity(actor, created_at desc);
alter table public.activity enable row level security;
create policy "Friends see activity" on public.activity for select to authenticated
  using (public.is_friend(actor));

create or replace function public.log_event_activity() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_old text; v_new text; t text; s timestamptz;
begin
  -- imported events are summarised once per sync, not row by row
  if coalesce(new.source_id, old.source_id) is not null then return null; end if;
  v_old := case when tg_op in ('UPDATE','DELETE') then old.visibility end;
  v_new := case when tg_op in ('INSERT','UPDATE') then new.visibility end;
  if tg_op = 'INSERT' then
    if v_new = 'private' then return null; end if;
    insert into public.activity(actor, verb, title, starts_at)
      values (new.owner_id, 'added', case when v_new = 'busy' then null else new.title end, new.starts_at);
  elsif tg_op = 'UPDATE' then
    if v_old = 'private' and v_new = 'private' then return null; end if;
    if v_new = 'private' then
      insert into public.activity(actor, verb) values (new.owner_id, 'removed');
    else
      insert into public.activity(actor, verb, title, starts_at)
        values (new.owner_id, case when v_old = 'private' then 'added' else 'changed' end,
                case when v_new = 'busy' then null else new.title end, new.starts_at);
    end if;
  else
    if v_old = 'private' then return null; end if;
    insert into public.activity(actor, verb) values (old.owner_id, 'removed');
  end if;
  return null;
end; $$;
revoke execute on function public.log_event_activity() from public, anon, authenticated;
create trigger events_activity after insert or update or delete on public.events
  for each row execute function public.log_event_activity();

-- Live updates
alter publication supabase_realtime add table public.activity, public.friendships;

-- ============================================================
-- 20261007144840  events_source_uid_key_and_cron_secret
-- ============================================================
alter table public.events add constraint events_source_uid_key unique (source_id, external_uid);
create index if not exists events_source_idx on public.events(source_id);

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
create table private.app_secrets (name text primary key, value text not null);
insert into private.app_secrets (name, value) values ('cron_secret', encode(extensions.gen_random_bytes(24), 'hex'));

create or replace function public.check_cron_secret(s text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.app_secrets where name = 'cron_secret' and value = s);
$$;
revoke execute on function public.check_cron_secret(text) from public, anon, authenticated;
grant execute on function public.check_cron_secret(text) to service_role;

-- ============================================================
-- 20261007145215  schedule_calendar_refresh
-- ============================================================
create extension if not exists pg_net;
create extension if not exists pg_cron;

create or replace function private.run_calendar_refresh() returns bigint
language sql security definer set search_path = '' as $$
  select net.http_post(
    url := 'https://davompbqkwiiiecfuthx.supabase.co/functions/v1/import-ics',
    headers := jsonb_build_object('Content-Type', 'application/json',
      'x-cron-secret', (select value from private.app_secrets where name = 'cron_secret')),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000);
$$;

select cron.schedule('klander-calendar-refresh', '7 */3 * * *', 'select private.run_calendar_refresh()');

-- ============================================================
-- 20261007151135  ai_usage
-- ============================================================
create table public.ai_usage (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('text','photo')),
  ok boolean not null default true,
  created_at timestamptz not null default now()
);
create index ai_usage_user_created_idx on public.ai_usage(user_id, created_at desc);
alter table public.ai_usage enable row level security;
create policy "See own AI usage" on public.ai_usage for select to authenticated using ((select auth.uid()) = user_id);

-- ============================================================
-- 20261007192728  phase6_birthdays_and_themes
-- ============================================================
-- Theme settings (cosmetic, fine for signed-in users to read so friends can "try your theme")
alter table public.profiles add column theme_config jsonb not null default '{}'::jsonb;
alter table public.profiles add constraint profiles_theme_config_size check (pg_column_size(theme_config) < 4000);

-- Birthdays live in their own owner-only table (profiles are readable by every signed-in user)
create table public.birthdays (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  birthday date not null check (birthday > date '1900-01-01' and birthday <= current_date),
  show_year boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.birthdays enable row level security;
create policy "Users manage own birthday" on public.birthdays for all to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

-- Friends' birthdays: day + month always, year only if that friend chose to show it
create or replace function public.friend_birthdays()
returns table (user_id uuid, month int, day int, year int)
language sql stable security definer set search_path = '' as $$
  select b.user_id, extract(month from b.birthday)::int, extract(day from b.birthday)::int,
         case when b.show_year then extract(year from b.birthday)::int end
  from public.birthdays b
  where public.is_friend(b.user_id);
$$;
revoke execute on function public.friend_birthdays() from public, anon;
grant execute on function public.friend_birthdays() to authenticated;

-- Smart add gains a "theme" mode
alter table public.ai_usage drop constraint if exists ai_usage_kind_check;
alter table public.ai_usage add constraint ai_usage_kind_check check (kind in ('text','photo','theme'));

-- ============================================================
-- 20261007220141  phase7_plans_invites_broadcasts
-- ============================================================
-- Surprise plans: an event can be hidden from specific friends
alter table public.events add column hidden_from uuid[] not null default '{}';

create or replace function public.friend_events()
returns table (id uuid, owner_id uuid, title text, location text, starts_at timestamptz, ends_at timestamptz,
               all_day boolean, visibility text, rrule text, exdates timestamptz[])
language sql stable security definer set search_path = '' as $$
  select e.id, e.owner_id,
         case when e.visibility = 'busy' then 'Busy' else e.title end,
         case when e.visibility = 'busy' then null else e.location end,
         e.starts_at, e.ends_at, e.all_day, e.visibility, e.rrule, e.exdates
  from public.events e
  join public.friendships f on f.status = 'accepted'
   and ((f.requester = (select auth.uid()) and f.addressee = e.owner_id)
     or (f.addressee = (select auth.uid()) and f.requester = e.owner_id))
  where e.visibility <> 'private'
    and not ((select auth.uid()) = any(e.hidden_from));
$$;

-- Free/busy for the free-time finder: times only, never titles. Private events count as busy too.
create or replace function public.friend_busy()
returns table (owner_id uuid, starts_at timestamptz, ends_at timestamptz, all_day boolean, rrule text, exdates timestamptz[])
language sql stable security definer set search_path = '' as $$
  select e.owner_id, e.starts_at, e.ends_at, e.all_day, e.rrule, e.exdates
  from public.events e
  where public.is_friend(e.owner_id)
    and (e.rrule is not null or e.ends_at > now() - interval '1 day');
$$;
revoke execute on function public.friend_busy() from public, anon;
grant execute on function public.friend_busy() to authenticated;

-- Activity never leaks a surprise plan's title
create or replace function public.log_event_activity()
returns trigger language plpgsql security definer set search_path = '' as $function$
declare v_old text; v_new text; secret boolean;
begin
  if coalesce(new.source_id, old.source_id) is not null then return null; end if;
  v_old := case when tg_op in ('UPDATE','DELETE') then old.visibility end;
  v_new := case when tg_op in ('INSERT','UPDATE') then new.visibility end;
  secret := tg_op in ('INSERT','UPDATE') and (v_new = 'busy' or cardinality(new.hidden_from) > 0);
  if tg_op = 'INSERT' then
    if v_new = 'private' then return null; end if;
    insert into public.activity(actor, verb, title, starts_at)
      values (new.owner_id, 'added', case when secret then null else new.title end, new.starts_at);
  elsif tg_op = 'UPDATE' then
    if v_old = 'private' and v_new = 'private' then return null; end if;
    if v_new = 'private' then
      insert into public.activity(actor, verb) values (new.owner_id, 'removed');
    else
      insert into public.activity(actor, verb, title, starts_at)
        values (new.owner_id, case when v_old = 'private' then 'added' else 'changed' end,
                case when secret then null else new.title end, new.starts_at);
    end if;
  else
    if v_old = 'private' then return null; end if;
    insert into public.activity(actor, verb) values (old.owner_id, 'removed');
  end if;
  return null;
end; $function$;

-- Invites & RSVPs
create table public.event_invites (
  event_id uuid not null references public.events(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'invited' check (status in ('invited','going','maybe','declined')),
  responded_at timestamptz,
  created_at timestamptz not null default now(),
  primary key (event_id, user_id)
);
create index event_invites_user_idx on public.event_invites(user_id);
alter table public.event_invites enable row level security;
create policy "Owner and guest see invite" on public.event_invites for select to authenticated
  using (user_id = (select auth.uid())
     or exists (select 1 from public.events e where e.id = event_id and e.owner_id = (select auth.uid())));
create policy "Owner invites friends" on public.event_invites for insert to authenticated
  with check (status = 'invited' and public.is_friend(user_id)
     and exists (select 1 from public.events e where e.id = event_id and e.owner_id = (select auth.uid())
                 and not (user_id = any(e.hidden_from))));
create policy "Owner removes invite" on public.event_invites for delete to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.owner_id = (select auth.uid())));
create policy "Guest answers" on public.event_invites for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke update on public.event_invites from authenticated, anon;
grant update (status, responded_at) on public.event_invites to authenticated;

-- Plans I'm invited to: full details (even busy-only events) plus the guest list
create or replace function public.my_invites()
returns table (id uuid, owner_id uuid, title text, location text, notes text, starts_at timestamptz, ends_at timestamptz,
               all_day boolean, rrule text, exdates timestamptz[], my_status text, guests jsonb)
language sql stable security definer set search_path = '' as $$
  select e.id, e.owner_id, e.title, e.location, e.notes, e.starts_at, e.ends_at, e.all_day, e.rrule, e.exdates, i.status,
         (select coalesce(jsonb_agg(jsonb_build_object('user_id', g.user_id, 'status', g.status)), '[]'::jsonb)
            from public.event_invites g where g.event_id = e.id)
  from public.event_invites i
  join public.events e on e.id = i.event_id
  where i.user_id = (select auth.uid())
    and public.is_friend(e.owner_id)
    and (e.rrule is not null or e.ends_at > now() - interval '7 days');
$$;
revoke execute on function public.my_invites() from public, anon;
grant execute on function public.my_invites() to authenticated;

-- "Up for something": short-lived broadcasts to friends
create table public.broadcasts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  message text not null check (char_length(btrim(message)) between 1 and 140),
  starts_at timestamptz not null default now(),
  ends_at timestamptz not null,
  created_at timestamptz not null default now(),
  check (ends_at > starts_at and ends_at <= starts_at + interval '7 days')
);
create index broadcasts_user_idx on public.broadcasts(user_id, ends_at);
alter table public.broadcasts enable row level security;
create policy "Own or friends' broadcasts" on public.broadcasts for select to authenticated
  using (user_id = (select auth.uid()) or public.is_friend(user_id));
create policy "Post own broadcast" on public.broadcasts for insert to authenticated with check (user_id = (select auth.uid()));
create policy "Edit own broadcast" on public.broadcasts for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy "Delete own broadcast" on public.broadcasts for delete to authenticated using (user_id = (select auth.uid()));

create table public.broadcast_replies (
  broadcast_id uuid not null references public.broadcasts(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  reply text not null default 'in' check (reply in ('in','maybe')),
  created_at timestamptz not null default now(),
  primary key (broadcast_id, user_id)
);
alter table public.broadcast_replies enable row level security;
create policy "See replies" on public.broadcast_replies for select to authenticated
  using (user_id = (select auth.uid()) or public.is_friend(user_id)
      or exists (select 1 from public.broadcasts b where b.id = broadcast_id and b.user_id = (select auth.uid())));
create policy "Reply to friends' broadcasts" on public.broadcast_replies for insert to authenticated
  with check (user_id = (select auth.uid())
     and exists (select 1 from public.broadcasts b where b.id = broadcast_id and public.is_friend(b.user_id) and b.ends_at > now()));
create policy "Change own reply" on public.broadcast_replies for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy "Remove own reply" on public.broadcast_replies for delete to authenticated using (user_id = (select auth.uid()));

-- Status line on your profile ("At the library till 6")
alter table public.profiles add column status_text text check (char_length(status_text) <= 60);
alter table public.profiles add column status_until timestamptz;

alter publication supabase_realtime add table public.event_invites, public.broadcasts, public.broadcast_replies;

-- ============================================================
-- 20261007222043  phase10_push_notifications
-- ============================================================
-- Secrets the push function needs (VAPID keys are generated by the function itself on first run)
create or replace function public.app_secret(n text) returns text
language sql stable security definer set search_path = '' as $$ select value from private.app_secrets where name = n $$;
create or replace function public.set_app_secret(n text, v text) returns void
language sql security definer set search_path = '' as $$
  insert into private.app_secrets(name, value) values (n, v) on conflict (name) do nothing $$;
revoke execute on function public.app_secret(text) from public, anon, authenticated;
revoke execute on function public.set_app_secret(text, text) from public, anon, authenticated;
grant execute on function public.app_secret(text), public.set_app_secret(text, text) to service_role;

-- Public key for subscribing (safe to share)
create or replace function public.vapid_public_key() returns text
language sql stable security definer set search_path = '' as $$ select value from private.app_secrets where name = 'vapid_public' $$;
revoke execute on function public.vapid_public_key() from public, anon;
grant execute on function public.vapid_public_key() to authenticated;

-- Each phone/browser that allowed notifications
create table public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  endpoint text not null unique check (endpoint like 'https://%'),
  p256dh text not null,
  auth text not null,
  device text,
  created_at timestamptz not null default now(),
  last_ok_at timestamptz
);
create index push_subscriptions_user_idx on public.push_subscriptions(user_id);
alter table public.push_subscriptions enable row level security;
create policy "Own subscriptions" on public.push_subscriptions for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- Your notification settings (owner only)
create table public.notify_settings (
  user_id uuid primary key default auth.uid() references public.profiles(id) on delete cascade,
  friend_events boolean not null default true,
  plans boolean not null default true,
  broadcasts boolean not null default true,
  requests boolean not null default true,
  reminders boolean not null default true,
  default_reminder int check (default_reminder is null or default_reminder between 0 and 10080),
  quiet_start time,
  quiet_end time,
  muted uuid[] not null default '{}',
  updated_at timestamptz not null default now()
);
alter table public.notify_settings enable row level security;
create policy "Own notify settings" on public.notify_settings for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- Per-event reminder: null = use your default, -1 = no reminder, otherwise minutes before
alter table public.events add column remind_minutes int check (remind_minutes is null or remind_minutes between -1 and 10080);

-- Inbox + push queue
create table public.notifications (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('friend_event','invite','rsvp','broadcast','broadcast_reply','request','accepted','reminder','test')),
  actor uuid references public.profiles(id) on delete cascade,
  title text not null,
  body text,
  url text,
  ref text,
  count int not null default 1,
  created_at timestamptz not null default now(),
  send_after timestamptz not null default now(),
  sent_at timestamptz,
  pushed boolean,
  read_at timestamptz
);
create index notifications_user_idx on public.notifications(user_id, created_at desc);
create index notifications_unsent_idx on public.notifications(send_after) where sent_at is null;
create unique index notifications_reminder_once on public.notifications(user_id, ref) where kind = 'reminder';
alter table public.notifications enable row level security;
create policy "Read own notifications" on public.notifications for select to authenticated using (user_id = (select auth.uid()));
create policy "Mark own read" on public.notifications for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke update on public.notifications from authenticated, anon;
grant update (read_at) on public.notifications to authenticated;
create policy "Delete own notifications" on public.notifications for delete to authenticated using (user_id = (select auth.uid()));

-- Helpers
create or replace function private.wants(recipient uuid, pref text, from_user uuid default null) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare s public.notify_settings;
begin
  select * into s from public.notify_settings where user_id = recipient;
  if not found then return true; end if;
  if from_user is not null and from_user = any(s.muted) then return false; end if;
  return case pref when 'friend_events' then s.friend_events when 'plans' then s.plans when 'broadcasts' then s.broadcasts
                   when 'requests' then s.requests when 'reminders' then s.reminders else true end;
end $$;

create or replace function private.first_name(uid uuid) returns text
language sql stable security definer set search_path = '' as $$
  select split_part(coalesce(nullif(display_name, ''), username, 'A friend'), ' ', 1) from public.profiles where id = uid $$;

create or replace function private.friends_of(uid uuid) returns setof uuid
language sql stable security definer set search_path = '' as $$
  select case when requester = uid then addressee else requester end from public.friendships
  where status = 'accepted' and (requester = uid or addressee = uid) $$;

create or replace function private.when_text(t timestamptz, tz text) returns text
language sql stable set search_path = '' as $$
  select to_char(t at time zone coalesce(tz, 'Europe/London'), 'Dy FMDD Mon, HH24:MI') $$;

-- Friend added/changed an event: batched per friend for 3 minutes
create or replace function private.notify_on_activity() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r uuid; who text; existing bigint; what text;
begin
  if new.verb not in ('added', 'changed') then return null; end if;
  who := private.first_name(new.actor);
  for r in select private.friends_of(new.actor) loop
    if not private.wants(r, 'friend_events', new.actor) then continue; end if;
    what := case when new.title is null then 'a busy time' else '"' || new.title || '"' end
         || case when new.starts_at is not null then ' · ' || private.when_text(new.starts_at, (select timezone from public.profiles where id = r)) else '' end;
    select id into existing from public.notifications
      where user_id = r and kind = 'friend_event' and actor = new.actor and sent_at is null order by id desc limit 1;
    if existing is not null then
      update public.notifications set count = count + 1,
        title = who || ' updated their week',
        body = (count + 1) || ' changes, latest: ' || what, created_at = now()
        where id = existing;
    else
      insert into public.notifications(user_id, kind, actor, title, body, url, send_after)
      values (r, 'friend_event', new.actor, who || ' ' || new.verb || ' ' || case when new.title is null then 'a busy time' else 'an event' end,
              what, '/?open=activity', now() + interval '3 minutes');
    end if;
  end loop;
  return null;
end $$;
create trigger notify_on_activity after insert on public.activity for each row execute function private.notify_on_activity();

-- Invites and answers
create or replace function private.notify_on_invite() returns trigger
language plpgsql security definer set search_path = '' as $$
declare e public.events; tz text;
begin
  select * into e from public.events where id = new.event_id;
  if tg_op = 'INSERT' then
    if private.wants(new.user_id, 'plans', e.owner_id) then
      select timezone into tz from public.profiles where id = new.user_id;
      insert into public.notifications(user_id, kind, actor, title, body, url, ref)
      values (new.user_id, 'invite', e.owner_id, private.first_name(e.owner_id) || ' invited you: ' || e.title,
              private.when_text(e.starts_at, tz) || coalesce(' · ' || e.location, '') || '. Going?', '/?open=plans', e.id::text);
    end if;
  elsif new.status is distinct from old.status and new.status <> 'invited' then
    if private.wants(e.owner_id, 'plans', new.user_id) then
      insert into public.notifications(user_id, kind, actor, title, body, url, ref)
      values (e.owner_id, 'rsvp', new.user_id,
              private.first_name(new.user_id) || case new.status when 'going' then ' is going to ' when 'maybe' then ' might come to ' else ' can''t make ' end || e.title,
              null, '/?open=event:' || e.id, e.id::text);
    end if;
  end if;
  return null;
end $$;
create trigger notify_on_invite after insert or update on public.event_invites for each row execute function private.notify_on_invite();

-- Up for something + replies
create or replace function private.notify_on_broadcast() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r uuid;
begin
  for r in select private.friends_of(new.user_id) loop
    if private.wants(r, 'broadcasts', new.user_id) then
      insert into public.notifications(user_id, kind, actor, title, body, url, ref)
      values (r, 'broadcast', new.user_id, private.first_name(new.user_id) || ' is up for something', new.message, '/?open=up', new.id::text);
    end if;
  end loop;
  return null;
end $$;
create trigger notify_on_broadcast after insert on public.broadcasts for each row execute function private.notify_on_broadcast();

create or replace function private.notify_on_broadcast_reply() returns trigger
language plpgsql security definer set search_path = '' as $$
declare b public.broadcasts;
begin
  select * into b from public.broadcasts where id = new.broadcast_id;
  if b.user_id <> new.user_id and private.wants(b.user_id, 'broadcasts', new.user_id) then
    insert into public.notifications(user_id, kind, actor, title, body, url, ref)
    values (b.user_id, 'broadcast_reply', new.user_id,
            private.first_name(new.user_id) || case when new.reply = 'in' then ' is in!' else ' might be up for it' end,
            b.message, '/?open=up', b.id::text);
  end if;
  return null;
end $$;
create trigger notify_on_broadcast_reply after insert on public.broadcast_replies for each row execute function private.notify_on_broadcast_reply();

-- Friend requests
create or replace function private.notify_on_friendship() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' and new.status = 'pending' then
    if private.wants(new.addressee, 'requests') then
      insert into public.notifications(user_id, kind, actor, title, body, url)
      values (new.addressee, 'request', new.requester, private.first_name(new.requester) || ' wants to be friends on Klander', 'Tap to accept.', '/?open=friends');
    end if;
  elsif new.status = 'accepted' and (tg_op = 'INSERT' or old.status is distinct from 'accepted') then
    if private.wants(new.requester, 'requests') then
      insert into public.notifications(user_id, kind, actor, title, body, url)
      values (new.requester, 'accepted', new.addressee, private.first_name(new.addressee) || ' accepted your friend request', 'You can now see each other''s weeks.', '/?open=friends');
    end if;
  end if;
  return null;
end $$;
create trigger notify_on_friendship after insert or update on public.friendships for each row execute function private.notify_on_friendship();

-- Push sender runs every minute
create or replace function private.run_push() returns bigint
language sql security definer set search_path = '' as $$
  select net.http_post(
    url := 'https://davompbqkwiiiecfuthx.supabase.co/functions/v1/push',
    headers := jsonb_build_object('Content-Type', 'application/json',
      'x-cron-secret', (select value from private.app_secrets where name = 'cron_secret')),
    body := '{}'::jsonb, timeout_milliseconds := 55000);
$$;

alter publication supabase_realtime add table public.notifications;

-- ============================================================
-- 20261007224503  phase7b_close_groups_polls_countdowns
-- ============================================================
-- ---------- Close friends ----------
create table public.close_friends (
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  friend_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, friend_id)
);
alter table public.close_friends enable row level security;
create policy "Own close friends list" on public.close_friends for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.is_friend(friend_id));

-- Am I on this person's close friends list?
create or replace function public.is_close_to_me(owner uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.close_friends c where c.user_id = owner and c.friend_id = (select auth.uid())) $$;
revoke execute on function public.is_close_to_me(uuid) from public, anon;
grant execute on function public.is_close_to_me(uuid) to authenticated;

alter table public.events drop constraint events_visibility_check;
alter table public.events add constraint events_visibility_check check (visibility in ('friends','close','busy','private'));

-- 'close' events: close friends see details, everyone else sees Busy
create or replace function public.friend_events()
returns table (id uuid, owner_id uuid, title text, location text, starts_at timestamptz, ends_at timestamptz,
               all_day boolean, visibility text, rrule text, exdates timestamptz[])
language sql stable security definer set search_path = '' as $$
  select e.id, e.owner_id,
         case when e.visibility = 'busy' or (e.visibility = 'close' and not public.is_close_to_me(e.owner_id)) then 'Busy' else e.title end,
         case when e.visibility = 'busy' or (e.visibility = 'close' and not public.is_close_to_me(e.owner_id)) then null else e.location end,
         e.starts_at, e.ends_at, e.all_day,
         case when e.visibility = 'close' and not public.is_close_to_me(e.owner_id) then 'busy' else e.visibility end,
         e.rrule, e.exdates
  from public.events e
  join public.friendships f on f.status = 'accepted'
   and ((f.requester = (select auth.uid()) and f.addressee = e.owner_id)
     or (f.addressee = (select auth.uid()) and f.requester = e.owner_id))
  where e.visibility <> 'private'
    and not ((select auth.uid()) = any(e.hidden_from));
$$;

create or replace function public.log_event_activity()
returns trigger language plpgsql security definer set search_path = '' as $function$
declare v_old text; v_new text; secret boolean;
begin
  if coalesce(new.source_id, old.source_id) is not null then return null; end if;
  v_old := case when tg_op in ('UPDATE','DELETE') then old.visibility end;
  v_new := case when tg_op in ('INSERT','UPDATE') then new.visibility end;
  secret := tg_op in ('INSERT','UPDATE') and (v_new in ('busy','close') or cardinality(new.hidden_from) > 0);
  if tg_op = 'INSERT' then
    if v_new = 'private' then return null; end if;
    insert into public.activity(actor, verb, title, starts_at)
      values (new.owner_id, 'added', case when secret then null else new.title end, new.starts_at);
  elsif tg_op = 'UPDATE' then
    if v_old = 'private' and v_new = 'private' then return null; end if;
    if v_new = 'private' then
      insert into public.activity(actor, verb) values (new.owner_id, 'removed');
    else
      insert into public.activity(actor, verb, title, starts_at)
        values (new.owner_id, case when v_old = 'private' then 'added' else 'changed' end,
                case when secret then null else new.title end, new.starts_at);
    end if;
  else
    if v_old = 'private' then return null; end if;
    insert into public.activity(actor, verb) values (old.owner_id, 'removed');
  end if;
  return null;
end; $function$;

-- ---------- Groups (your own private lists of friends) ----------
create table public.friend_groups (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 40),
  members uuid[] not null default '{}' check (cardinality(members) <= 50),
  sort int not null default 0,
  created_at timestamptz not null default now()
);
alter table public.friend_groups enable row level security;
create policy "Own groups" on public.friend_groups for all to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));

-- ---------- Countdowns ----------
alter table public.events add column countdown boolean not null default false;

-- ---------- Time polls ----------
create table public.polls (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title text not null check (char_length(btrim(title)) between 1 and 120),
  location text check (char_length(location) <= 200),
  note text check (char_length(note) <= 500),
  closes_at timestamptz,
  decided_option uuid,
  event_id uuid references public.events(id) on delete set null,
  created_at timestamptz not null default now()
);
create table public.poll_options (
  id uuid primary key default gen_random_uuid(),
  poll_id uuid not null references public.polls(id) on delete cascade,
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  check (ends_at > starts_at)
);
create index poll_options_poll_idx on public.poll_options(poll_id);
create table public.poll_invitees (
  poll_id uuid not null references public.polls(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  primary key (poll_id, user_id)
);
create index poll_invitees_user_idx on public.poll_invitees(user_id);
create table public.poll_votes (
  option_id uuid not null references public.poll_options(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  vote text not null check (vote in ('yes','maybe','no')),
  updated_at timestamptz not null default now(),
  primary key (option_id, user_id)
);

create or replace function public.can_see_poll(p uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.polls where id = p and owner_id = (select auth.uid()))
      or exists (select 1 from public.poll_invitees where poll_id = p and user_id = (select auth.uid())) $$;
revoke execute on function public.can_see_poll(uuid) from public, anon;
grant execute on function public.can_see_poll(uuid) to authenticated;
create or replace function public.owns_poll(p uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.polls where id = p and owner_id = (select auth.uid())) $$;
revoke execute on function public.owns_poll(uuid) from public, anon;
grant execute on function public.owns_poll(uuid) to authenticated;

alter table public.polls enable row level security;
create policy "See polls" on public.polls for select to authenticated using (public.can_see_poll(id));
create policy "Create poll" on public.polls for insert to authenticated with check (owner_id = (select auth.uid()));
create policy "Owner edits poll" on public.polls for update to authenticated using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy "Owner deletes poll" on public.polls for delete to authenticated using (owner_id = (select auth.uid()));

alter table public.poll_options enable row level security;
create policy "See options" on public.poll_options for select to authenticated using (public.can_see_poll(poll_id));
create policy "Owner adds options" on public.poll_options for insert to authenticated with check (public.owns_poll(poll_id));
create policy "Owner removes options" on public.poll_options for delete to authenticated using (public.owns_poll(poll_id));

alter table public.poll_invitees enable row level security;
create policy "See invitees" on public.poll_invitees for select to authenticated using (public.can_see_poll(poll_id));
create policy "Owner invites friends to poll" on public.poll_invitees for insert to authenticated
  with check (public.owns_poll(poll_id) and public.is_friend(user_id));
create policy "Owner removes poll invitee" on public.poll_invitees for delete to authenticated using (public.owns_poll(poll_id));

alter table public.poll_votes enable row level security;
create policy "See votes" on public.poll_votes for select to authenticated
  using (exists (select 1 from public.poll_options o where o.id = option_id and public.can_see_poll(o.poll_id)));
create policy "Vote" on public.poll_votes for insert to authenticated
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.poll_options o join public.polls p on p.id = o.poll_id
    where o.id = option_id and p.decided_option is null and public.can_see_poll(o.poll_id)));
create policy "Change vote" on public.poll_votes for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and exists (
    select 1 from public.poll_options o join public.polls p on p.id = o.poll_id where o.id = option_id and p.decided_option is null));
create policy "Remove vote" on public.poll_votes for delete to authenticated using (user_id = (select auth.uid()));

-- Notifications for polls
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in
  ('friend_event','invite','rsvp','broadcast','broadcast_reply','request','accepted','reminder','test','poll','poll_vote'));

create or replace function private.notify_on_poll_invite() returns trigger
language plpgsql security definer set search_path = '' as $$
declare p public.polls;
begin
  select * into p from public.polls where id = new.poll_id;
  if private.wants(new.user_id, 'plans', p.owner_id) then
    insert into public.notifications(user_id, kind, actor, title, body, url, ref)
    values (new.user_id, 'poll', p.owner_id, private.first_name(p.owner_id) || ' wants to find a time: ' || p.title,
            'Tap to pick the times that work for you.', '/?open=poll:' || p.id, p.id::text);
  end if;
  return null;
end $$;
create trigger notify_on_poll_invite after insert on public.poll_invitees for each row execute function private.notify_on_poll_invite();

-- Votes: one batched alert to the poll owner
create or replace function private.notify_on_poll_vote() returns trigger
language plpgsql security definer set search_path = '' as $$
declare p public.polls; existing bigint;
begin
  select pl.* into p from public.polls pl join public.poll_options o on o.poll_id = pl.id where o.id = new.option_id;
  if p.owner_id = new.user_id or not private.wants(p.owner_id, 'plans', new.user_id) then return null; end if;
  select id into existing from public.notifications
    where user_id = p.owner_id and kind = 'poll_vote' and ref = p.id::text and actor = new.user_id and sent_at is null limit 1;
  if existing is null then
    insert into public.notifications(user_id, kind, actor, title, body, url, ref, send_after)
    values (p.owner_id, 'poll_vote', new.user_id, private.first_name(new.user_id) || ' voted on ' || p.title,
            'See which time works best.', '/?open=poll:' || p.id, p.id::text, now() + interval '2 minutes');
  end if;
  return null;
end $$;
create trigger notify_on_poll_vote after insert on public.poll_votes for each row execute function private.notify_on_poll_vote();

alter publication supabase_realtime add table public.polls, public.poll_votes;

-- ============================================================
-- 20261007224527  phase7b_poll_select_fix
-- ============================================================
alter policy "See polls" on public.polls using (owner_id = (select auth.uid()) or public.can_see_poll(id));

-- ============================================================
-- 20261007230549  phase8_chat
-- ============================================================
-- ---------- Conversations ----------
create table public.conversations (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('dm','group','event')),
  title text check (char_length(title) <= 60),
  event_id uuid unique references public.events(id) on delete cascade,
  dm_key text unique,                                  -- "smallerId:largerId" so each pair has one DM
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  last_message_at timestamptz not null default now()
);
create table public.conversation_members (
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  last_read_at timestamptz not null default now(),
  muted boolean not null default false,
  primary key (conversation_id, user_id)
);
create index conversation_members_user_idx on public.conversation_members(user_id);

create or replace function public.is_member(c uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.conversation_members where conversation_id = c and user_id = (select auth.uid())) $$;
revoke execute on function public.is_member(uuid) from public, anon;
grant execute on function public.is_member(uuid) to authenticated;

-- ---------- Blocks + reports ----------
create table public.blocks (
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  blocked_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, blocked_id)
);
alter table public.blocks enable row level security;
create policy "Own blocks" on public.blocks for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and blocked_id <> (select auth.uid()));

create or replace function private.blocked_between(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.blocks where (user_id = a and blocked_id = b) or (user_id = b and blocked_id = a)) $$;

-- ---------- Messages ----------
create table public.messages (
  id bigint generated always as identity primary key,
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  sender_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  kind text not null default 'text' check (kind in ('text','image','event','system')),
  body text check (char_length(body) <= 2000),
  image_path text check (image_path is null or image_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$'),
  event_ref jsonb check (event_ref is null or pg_column_size(event_ref) < 2000),
  reply_to bigint references public.messages(id) on delete set null,
  created_at timestamptz not null default now(),
  edited_at timestamptz,
  deleted_at timestamptz,
  check (kind <> 'text' or char_length(btrim(body)) >= 1),
  check (kind <> 'image' or image_path is not null),
  check (kind <> 'event' or event_ref is not null)
);
create index messages_conv_idx on public.messages(conversation_id, id desc);

create table public.message_reactions (
  message_id bigint not null references public.messages(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  emoji text not null check (emoji in ('👍','❤️','😂','😮','😢','🔥','🏀','🎉')),
  created_at timestamptz not null default now(),
  primary key (message_id, user_id, emoji)
);

create table public.reports (
  id bigint generated always as identity primary key,
  reporter uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  message_id bigint references public.messages(id) on delete set null,
  reported_user uuid references public.profiles(id) on delete set null,
  reason text check (char_length(reason) <= 500),
  snapshot text,
  created_at timestamptz not null default now()
);
alter table public.reports enable row level security;
create policy "File a report" on public.reports for insert to authenticated with check (reporter = (select auth.uid()));
-- no select policy: reports are only read from the Supabase dashboard

-- ---------- RLS ----------
alter table public.conversations enable row level security;
create policy "Members see conversation" on public.conversations for select to authenticated using (public.is_member(id));
create policy "Members rename group" on public.conversations for update to authenticated
  using (public.is_member(id) and kind = 'group') with check (public.is_member(id) and kind = 'group');
revoke update on public.conversations from authenticated, anon;
grant update (title) on public.conversations to authenticated;

alter table public.conversation_members enable row level security;
create policy "Members see members" on public.conversation_members for select to authenticated using (public.is_member(conversation_id));
create policy "Update own membership" on public.conversation_members for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke update on public.conversation_members from authenticated, anon;
grant update (last_read_at, muted) on public.conversation_members to authenticated;
create policy "Leave a group" on public.conversation_members for delete to authenticated
  using (user_id = (select auth.uid()) and exists (select 1 from public.conversations c where c.id = conversation_id and c.kind = 'group'));
create policy "Add friends to a group" on public.conversation_members for insert to authenticated
  with check (public.is_member(conversation_id) and public.is_friend(user_id)
    and exists (select 1 from public.conversations c where c.id = conversation_id and c.kind = 'group')
    and (select count(*) from public.conversation_members m where m.conversation_id = conversation_members.conversation_id) < 30);

alter table public.messages enable row level security;
create policy "Members read messages" on public.messages for select to authenticated using (public.is_member(conversation_id));
create policy "Members send messages" on public.messages for insert to authenticated
  with check (sender_id = (select auth.uid()) and kind <> 'system' and public.is_member(conversation_id)
    and not exists (select 1 from public.conversation_members m where m.conversation_id = messages.conversation_id
                    and m.user_id <> (select auth.uid()) and private.blocked_between(m.user_id, (select auth.uid()))
                    and (select kind from public.conversations where id = messages.conversation_id) = 'dm'));
create policy "Edit own messages" on public.messages for update to authenticated
  using (sender_id = (select auth.uid())) with check (sender_id = (select auth.uid()));
revoke update on public.messages from authenticated, anon;
grant update (body, edited_at, deleted_at) on public.messages to authenticated;

alter table public.message_reactions enable row level security;
create policy "Members see reactions" on public.message_reactions for select to authenticated
  using (exists (select 1 from public.messages m where m.id = message_id and public.is_member(m.conversation_id)));
create policy "React" on public.message_reactions for insert to authenticated
  with check (user_id = (select auth.uid()) and exists (select 1 from public.messages m where m.id = message_id and public.is_member(m.conversation_id)));
create policy "Unreact" on public.message_reactions for delete to authenticated using (user_id = (select auth.uid()));

-- bump last_message_at
create or replace function private.touch_conversation() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  update public.conversations set last_message_at = new.created_at where id = new.conversation_id;
  update public.conversation_members set last_read_at = new.created_at where conversation_id = new.conversation_id and user_id = new.sender_id;
  return null;
end $$;
create trigger touch_conversation after insert on public.messages for each row execute function private.touch_conversation();

-- ---------- Starting chats ----------
create or replace function public.start_dm(other uuid) returns uuid
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); k text; cid uuid;
begin
  if me is null or other = me then raise exception 'Not allowed'; end if;
  if not public.is_friend(other) then raise exception 'You can only message friends.'; end if;
  if private.blocked_between(me, other) then raise exception 'You can''t message this person.'; end if;
  k := least(me::text, other::text) || ':' || greatest(me::text, other::text);
  select id into cid from public.conversations where dm_key = k;
  if cid is null then
    insert into public.conversations(kind, dm_key, created_by) values ('dm', k, me) on conflict (dm_key) do nothing returning id into cid;
    if cid is null then select id into cid from public.conversations where dm_key = k; end if;
    insert into public.conversation_members(conversation_id, user_id) values (cid, me), (cid, other) on conflict do nothing;
  end if;
  return cid;
end $$;

create or replace function public.create_group(group_title text, members uuid[]) returns uuid
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); cid uuid; m uuid;
begin
  if me is null then raise exception 'Sign in first'; end if;
  if cardinality(members) < 1 or cardinality(members) > 29 then raise exception 'Pick between 1 and 29 friends.'; end if;
  foreach m in array members loop
    if not public.is_friend(m) then raise exception 'You can only add friends.'; end if;
  end loop;
  insert into public.conversations(kind, title, created_by) values ('group', nullif(btrim(left(group_title, 60)), ''), me) returning id into cid;
  insert into public.conversation_members(conversation_id, user_id) select cid, x from unnest(array_append(members, me)) x on conflict do nothing;
  insert into public.messages(conversation_id, sender_id, kind, body) values (cid, me, 'system', private.first_name(me) || ' made the group');
  return cid;
end $$;

-- Chat for an event: host + everyone invited
create or replace function public.event_thread(ev uuid) returns uuid
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); e public.events; cid uuid;
begin
  select * into e from public.events where id = ev;
  if not found then raise exception 'Event not found'; end if;
  if e.owner_id <> me and not exists (select 1 from public.event_invites where event_id = ev and user_id = me) then
    raise exception 'Only the host and guests can chat about this.';
  end if;
  select id into cid from public.conversations where event_id = ev;
  if cid is null then
    insert into public.conversations(kind, title, event_id, created_by) values ('event', left(e.title, 60), ev, me)
      on conflict (event_id) do nothing returning id into cid;
    if cid is null then select id into cid from public.conversations where event_id = ev; end if;
  end if;
  insert into public.conversation_members(conversation_id, user_id)
    select cid, x from (select e.owner_id x union select user_id from public.event_invites where event_id = ev and status <> 'declined') s
    on conflict do nothing;
  return cid;
end $$;

-- Your chats with the latest message and unread count
create or replace function public.my_conversations()
returns table (id uuid, kind text, title text, event_id uuid, last_message_at timestamptz, muted boolean, last_read_at timestamptz,
               members uuid[], last jsonb, unread int)
language sql stable security definer set search_path = '' as $$
  select c.id, c.kind, c.title, c.event_id, c.last_message_at, me.muted, me.last_read_at,
         (select array_agg(m.user_id) from public.conversation_members m where m.conversation_id = c.id),
         (select jsonb_build_object('id', x.id, 'sender_id', x.sender_id, 'kind', x.kind, 'body', case when x.deleted_at is null then left(x.body, 120) end, 'created_at', x.created_at, 'deleted', x.deleted_at is not null)
            from public.messages x where x.conversation_id = c.id order by x.id desc limit 1),
         (select count(*)::int from public.messages x where x.conversation_id = c.id and x.created_at > me.last_read_at and x.sender_id <> me.user_id and x.deleted_at is null
            and not exists (select 1 from public.blocks b where b.user_id = me.user_id and b.blocked_id = x.sender_id))
  from public.conversation_members me
  join public.conversations c on c.id = me.conversation_id
  where me.user_id = (select auth.uid())
  order by c.last_message_at desc
  limit 100;
$$;
revoke execute on function public.start_dm(uuid), public.create_group(text, uuid[]), public.event_thread(uuid), public.my_conversations() from public, anon;
grant execute on function public.start_dm(uuid), public.create_group(text, uuid[]), public.event_thread(uuid), public.my_conversations() to authenticated;

-- ---------- Photos ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('chat', 'chat', false, 5242880, array['image/jpeg','image/png','image/webp']) on conflict (id) do nothing;
create policy "Chat members read photos" on storage.objects for select to authenticated
  using (bucket_id = 'chat' and public.is_member(((storage.foldername(name))[1])::uuid));
create policy "Chat members upload photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'chat' and public.is_member(((storage.foldername(name))[1])::uuid) and owner_id = (select auth.uid())::text);

-- ---------- Notifications for messages ----------
alter table public.notify_settings add column chat boolean not null default true;
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in
  ('friend_event','invite','rsvp','broadcast','broadcast_reply','request','accepted','reminder','test','poll','poll_vote','message'));

create or replace function private.wants(recipient uuid, pref text, from_user uuid default null) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare s public.notify_settings;
begin
  if from_user is not null and exists (select 1 from public.blocks where user_id = recipient and blocked_id = from_user) then return false; end if;
  select * into s from public.notify_settings where user_id = recipient;
  if not found then return true; end if;
  if from_user is not null and from_user = any(s.muted) then return false; end if;
  return case pref when 'friend_events' then s.friend_events when 'plans' then s.plans when 'broadcasts' then s.broadcasts
                   when 'requests' then s.requests when 'reminders' then s.reminders when 'chat' then s.chat else true end;
end $$;

create or replace function private.notify_on_message() returns trigger
language plpgsql security definer set search_path = '' as $$
declare c public.conversations; r record; who text; preview text; existing bigint; head text;
begin
  if new.kind = 'system' then return null; end if;
  select * into c from public.conversations where id = new.conversation_id;
  who := private.first_name(new.sender_id);
  preview := case new.kind when 'image' then '📷 Photo' when 'event' then '📅 ' || coalesce(new.event_ref->>'title', 'An event') else left(new.body, 140) end;
  head := case when c.kind = 'dm' then who else coalesce(c.title, 'Group chat') end;
  for r in select m.user_id from public.conversation_members m where m.conversation_id = c.id and m.user_id <> new.sender_id and not m.muted loop
    if not private.wants(r.user_id, 'chat', new.sender_id) then continue; end if;
    select id into existing from public.notifications
      where user_id = r.user_id and kind = 'message' and ref = c.id::text and sent_at is null order by id desc limit 1;
    if existing is not null then
      update public.notifications set count = count + 1, actor = new.sender_id, title = head || ' (' || (count + 1) || ' new)',
        body = case when c.kind = 'dm' then preview else who || ': ' || preview end, created_at = now() where id = existing;
    else
      insert into public.notifications(user_id, kind, actor, title, body, url, ref, send_after)
      values (r.user_id, 'message', new.sender_id, head, case when c.kind = 'dm' then preview else who || ': ' || preview end,
              '/?open=chat:' || c.id, c.id::text, now() + interval '20 seconds');
    end if;
  end loop;
  return null;
end $$;
create trigger notify_on_message after insert on public.messages for each row execute function private.notify_on_message();

alter publication supabase_realtime add table public.messages, public.message_reactions, public.conversation_members;

-- ============================================================
-- 20261007232421  chat_photo_cleanup
-- ============================================================
alter table public.messages add column image_removed_at timestamptz;

-- Photos the cleanup job should delete from storage:
--  * photos in deleted messages
--  * photos older than 6 months
--  * uploads that never became a message (older than a day)
create or replace function public.chat_photos_to_remove(lim int default 500)
returns table (path text, message_id bigint)
language sql stable security definer set search_path = '' as $$
  (select m.image_path, m.id from public.messages m
    where m.image_path is not null and m.image_removed_at is null
      and (m.deleted_at is not null or m.created_at < now() - interval '6 months')
    limit lim)
  union all
  (select o.name, null::bigint from storage.objects o
    where o.bucket_id = 'chat' and o.created_at < now() - interval '1 day'
      and not exists (select 1 from public.messages m where m.image_path = o.name)
    limit lim);
$$;
revoke execute on function public.chat_photos_to_remove(int) from public, anon, authenticated;
grant execute on function public.chat_photos_to_remove(int) to service_role;

create or replace function public.mark_photos_removed(ids bigint[]) returns void
language sql security definer set search_path = '' as $$
  update public.messages set image_removed_at = now() where id = any(ids) $$;
revoke execute on function public.mark_photos_removed(bigint[]) from public, anon, authenticated;
grant execute on function public.mark_photos_removed(bigint[]) to service_role;

create or replace function private.run_cleanup() returns bigint
language sql security definer set search_path = '' as $$
  select net.http_post(
    url := 'https://davompbqkwiiiecfuthx.supabase.co/functions/v1/cleanup',
    headers := jsonb_build_object('Content-Type', 'application/json',
      'x-cron-secret', (select value from private.app_secrets where name = 'cron_secret')),
    body := '{}'::jsonb, timeout_milliseconds := 60000);
$$;
select cron.schedule('klander-cleanup', '17 3 * * *', 'select private.run_cleanup()');

-- ============================================================
-- 20261008142546  phase9_memories
-- ============================================================
-- ---------- Who can see / add photos for an event ----------
create or replace function public.can_view_event(ev uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.events e
    where e.id = ev and (
      e.owner_id = (select auth.uid())
      or exists (select 1 from public.event_invites i where i.event_id = e.id and i.user_id = (select auth.uid()) and i.status <> 'declined')
      or (public.is_friend(e.owner_id) and not ((select auth.uid()) = any(e.hidden_from))
          and (e.visibility = 'friends' or (e.visibility = 'close' and public.is_close_to_me(e.owner_id))))
    )) $$;
create or replace function public.can_add_event_photo(ev uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.events e where e.id = ev and (e.owner_id = (select auth.uid())
    or exists (select 1 from public.event_invites i where i.event_id = e.id and i.user_id = (select auth.uid()) and i.status in ('going','maybe')))) $$;
revoke execute on function public.can_view_event(uuid), public.can_add_event_photo(uuid) from public, anon;
grant execute on function public.can_view_event(uuid), public.can_add_event_photo(uuid) to authenticated;

-- ---------- Event photos ----------
create table public.event_photos (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  path text not null unique check (path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$'),
  caption text check (char_length(caption) <= 200),
  taken_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index event_photos_event_idx on public.event_photos(event_id);
create index event_photos_taken_idx on public.event_photos(taken_at);

-- ---------- My Week ----------
create table public.week_recaps (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  week_start date not null,
  slides jsonb not null default '[]' check (pg_column_size(slides) < 60000),
  caption text check (char_length(caption) <= 200),
  visibility text not null default 'friends' check (visibility in ('friends','close')),
  posted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, week_start)
);
alter table public.week_recaps enable row level security;
create policy "Own recaps" on public.week_recaps for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy "Friends see posted weeks" on public.week_recaps for select to authenticated
  using (posted_at is not null and public.is_friend(user_id) and (visibility = 'friends' or public.is_close_to_me(user_id)));

create table public.week_reactions (
  recap_id uuid not null references public.week_recaps(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  emoji text not null check (emoji in ('👍','❤️','😂','😮','😢','🔥','🏀','🎉')),
  created_at timestamptz not null default now(),
  primary key (recap_id, user_id)
);
alter table public.week_reactions enable row level security;
create policy "See week reactions" on public.week_reactions for select to authenticated
  using (user_id = (select auth.uid()) or exists (select 1 from public.week_recaps r where r.id = recap_id and r.user_id = (select auth.uid())));
create policy "React to a friend's week" on public.week_reactions for insert to authenticated
  with check (user_id = (select auth.uid()) and exists (select 1 from public.week_recaps r where r.id = recap_id and r.posted_at is not null
    and public.is_friend(r.user_id) and (r.visibility = 'friends' or public.is_close_to_me(r.user_id))));
create policy "Change week reaction" on public.week_reactions for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy "Remove week reaction" on public.week_reactions for delete to authenticated using (user_id = (select auth.uid()));

-- A photo is visible if you can see its event, or it's in a friend's posted My Week you can see
create or replace function public.can_view_photo(pid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.event_photos p where p.id = pid and (
    p.user_id = (select auth.uid()) or public.can_view_event(p.event_id)
    or exists (select 1 from public.week_recaps r where r.user_id = p.user_id and r.posted_at is not null
      and public.is_friend(r.user_id) and (r.visibility = 'friends' or public.is_close_to_me(r.user_id))
      and r.slides @> jsonb_build_array(jsonb_build_object('photo_id', p.id::text))))) $$;
revoke execute on function public.can_view_photo(uuid) from public, anon;
grant execute on function public.can_view_photo(uuid) to authenticated;

alter table public.event_photos enable row level security;
create policy "See photos" on public.event_photos for select to authenticated using (public.can_view_photo(id));
create policy "Add photos to events you're at" on public.event_photos for insert to authenticated
  with check (user_id = (select auth.uid()) and public.can_add_event_photo(event_id) and split_part(path, '/', 1) = event_id::text);
create policy "Caption own photos" on public.event_photos for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke update on public.event_photos from authenticated, anon;
grant update (caption) on public.event_photos to authenticated;
create policy "Delete own photos (or host removes)" on public.event_photos for delete to authenticated
  using (user_id = (select auth.uid()) or exists (select 1 from public.events e where e.id = event_id and e.owner_id = (select auth.uid())));

-- ---------- Storage ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('memories', 'memories', false, 3145728, array['image/jpeg','image/webp']) on conflict (id) do nothing;
create policy "Memories readable when photo visible" on storage.objects for select to authenticated
  using (bucket_id = 'memories' and exists (select 1 from public.event_photos p where p.path = storage.objects.name and public.can_view_photo(p.id)));
create policy "Memories upload to your events" on storage.objects for insert to authenticated
  with check (bucket_id = 'memories' and owner_id = (select auth.uid())::text and public.can_add_event_photo(((storage.foldername(name))[1])::uuid));
create policy "Memories delete own" on storage.objects for delete to authenticated
  using (bucket_id = 'memories' and owner_id = (select auth.uid())::text);

-- ---------- Notifications ----------
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in
  ('friend_event','invite','rsvp','broadcast','broadcast_reply','request','accepted','reminder','test','poll','poll_vote','message','week','week_ready','week_reaction'));

create or replace function private.notify_on_week() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r uuid;
begin
  if new.posted_at is null or (tg_op = 'UPDATE' and old.posted_at is not null) then return null; end if;
  for r in select private.friends_of(new.user_id) loop
    if new.visibility = 'close' and not exists (select 1 from public.close_friends c where c.user_id = new.user_id and c.friend_id = r) then continue; end if;
    if private.wants(r, 'friend_events', new.user_id) then
      insert into public.notifications(user_id, kind, actor, title, body, url, ref)
      values (r, 'week', new.user_id, private.first_name(new.user_id) || ' posted their week', coalesce(new.caption, 'Tap to watch it.'), '/?open=week:' || new.id, new.id::text);
    end if;
  end loop;
  return null;
end $$;
create trigger notify_on_week after insert or update of posted_at on public.week_recaps for each row execute function private.notify_on_week();

create or replace function private.notify_on_week_reaction() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r public.week_recaps;
begin
  select * into r from public.week_recaps where id = new.recap_id;
  if private.wants(r.user_id, 'friend_events', new.user_id) then
    insert into public.notifications(user_id, kind, actor, title, body, url, ref, send_after)
    values (r.user_id, 'week_reaction', new.user_id, private.first_name(new.user_id) || ' reacted ' || new.emoji || ' to your week', null, '/?open=week:' || r.id, r.id::text, now() + interval '1 minute');
  end if;
  return null;
end $$;
create trigger notify_on_week_reaction after insert on public.week_reactions for each row execute function private.notify_on_week_reaction();

-- Sunday evening nudge: "Your week is ready" for anyone with photos or a few events this week
create or replace function private.week_ready_nudge() returns void
language sql security definer set search_path = '' as $$
  insert into public.notifications(user_id, kind, title, body, url, ref)
  select p.id, 'week_ready', 'Your week is ready', 'Have a look at your My Week and share it with friends.', '/?open=myweek',
         'week:' || to_char(date_trunc('week', now() at time zone 'Europe/London'), 'YYYY-MM-DD')
  from public.profiles p
  where p.username is not null
    and (exists (select 1 from public.event_photos ph where ph.user_id = p.id and ph.taken_at > now() - interval '7 days')
      or (select count(*) from public.events e where e.owner_id = p.id and e.source_id is null and e.starts_at > now() - interval '7 days' and e.starts_at < now()) >= 3)
    and not exists (select 1 from public.week_recaps w where w.user_id = p.id and w.week_start = date_trunc('week', now() at time zone 'Europe/London')::date and w.posted_at is not null);
$$;
select cron.schedule('klander-week-ready', '45 17 * * 0', 'select private.week_ready_nudge()');

alter publication supabase_realtime add table public.week_recaps;

-- ============================================================
-- 20261008142623  cleanup_memories_orphans
-- ============================================================
create or replace function public.memory_orphans(lim int default 500)
returns table (path text)
language sql stable security definer set search_path = '' as $$
  select o.name from storage.objects o
  where o.bucket_id = 'memories' and o.created_at < now() - interval '1 day'
    and not exists (select 1 from public.event_photos p where p.path = o.name)
  limit lim $$;
revoke execute on function public.memory_orphans(int) from public, anon, authenticated;
grant execute on function public.memory_orphans(int) to service_role;

-- ============================================================
-- 20261008142746  event_photos_select_fix
-- ============================================================
alter policy "See photos" on public.event_photos using (user_id = (select auth.uid()) or public.can_view_event(event_id) or public.can_view_photo(id));

-- ============================================================
-- 20261008144420  phase10b_family_shift_brief
-- ============================================================
create table public.family_feed_tokens (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  token text not null unique default encode(extensions.gen_random_bytes(18), 'hex'),
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.family_feed_tokens enable row level security;
create or replace function public.my_family_token(reset boolean default false) returns text
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); t text;
begin
  if me is null then raise exception 'Not signed in'; end if;
  insert into public.family_feed_tokens (user_id) values (me) on conflict (user_id) do nothing;
  if reset then
    update public.family_feed_tokens set token = encode(extensions.gen_random_bytes(18), 'hex'), active = true where user_id = me;
  else
    update public.family_feed_tokens set active = true where user_id = me;
  end if;
  select token into t from public.family_feed_tokens where user_id = me;
  return t;
end $$;
create or replace function public.stop_family_link() returns void
language sql security definer set search_path = '' as $$
  update public.family_feed_tokens set active = false, token = encode(extensions.gen_random_bytes(18), 'hex') where user_id = auth.uid() $$;
create or replace function public.family_link_on() returns boolean
language sql stable security definer set search_path = '' as $$ select coalesce((select active from public.family_feed_tokens where user_id = auth.uid()), false) $$;
revoke execute on function public.my_family_token(boolean), public.stop_family_link(), public.family_link_on() from public, anon;
grant execute on function public.my_family_token(boolean), public.stop_family_link(), public.family_link_on() to authenticated;

alter table public.categories add column is_shift boolean not null default false;
alter table public.categories add column default_reminder int check (default_reminder is null or default_reminder between -1 and 10080);
alter table public.profiles add column sleep_hours numeric(3,1) not null default 7 check (sleep_hours between 0 and 14);

create or replace function public.friend_busy_v2()
returns table (owner_id uuid, starts_at timestamptz, ends_at timestamptz, all_day boolean, rrule text, exdates timestamptz[], is_shift boolean, sleep_hours numeric)
language sql stable security definer set search_path = '' as $$
  select e.owner_id, e.starts_at, e.ends_at, e.all_day, e.rrule, e.exdates, coalesce(c.is_shift, false), p.sleep_hours
  from public.events e
  left join public.categories c on c.id = e.category_id
  join public.profiles p on p.id = e.owner_id
  where public.is_friend(e.owner_id)
    and (e.rrule is not null or e.ends_at > now() - interval '1 day');
$$;
revoke execute on function public.friend_busy_v2() from public, anon;
grant execute on function public.friend_busy_v2() to authenticated;

alter table public.notify_settings add column morning_brief boolean not null default false;
alter table public.notify_settings add column brief_time time not null default '08:00';
alter table public.notify_settings add column quiet_follow_sleep boolean not null default false;
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in
  ('friend_event','invite','rsvp','broadcast','broadcast_reply','request','accepted','reminder','test','poll','poll_vote','message','week','week_ready','week_reaction','brief'));
create unique index notifications_brief_once on public.notifications(user_id, ref) where kind = 'brief';

-- ============================================================
-- 20261008145748  notifications_dedupe_key
-- ============================================================
alter table public.notifications add column dedupe_key text;
create unique index notifications_dedupe_key_idx on public.notifications(dedupe_key);

-- ============================================================
-- 20261008153149  phase11_hangout_counts
-- ============================================================
create or replace function public.hangout_counts(p_from timestamptz, p_to timestamptz)
returns table (friend_id uuid, plans int, last_at timestamptz)
language sql stable security definer set search_path = '' as $$
  with me as (select (select auth.uid()) as id),
  ev as (
    select e.id, e.starts_at, e.owner_id
    from public.events e
    where e.starts_at >= p_from and e.starts_at < least(p_to, now())
      and e.starts_at > now() - interval '400 days'
      and e.source_id is null
  ),
  people as (
    select ev.id, ev.starts_at, ev.owner_id as uid from ev
    union
    select ev.id, ev.starts_at, i.user_id from ev join public.event_invites i on i.event_id = ev.id and i.status = 'going'
  ),
  mine as (select p.id from people p, me where p.uid = me.id)
  select p.uid, count(distinct p.id)::int, max(p.starts_at)
  from people p join mine m on m.id = p.id, me
  where p.uid <> me.id
    and exists (select 1 from public.friendships f where f.status = 'accepted'
                and ((f.requester = me.id and f.addressee = p.uid) or (f.addressee = me.id and f.requester = p.uid)))
    and not exists (select 1 from public.blocks b where (b.user_id = me.id and b.blocked_id = p.uid) or (b.user_id = p.uid and b.blocked_id = me.id))
  group by p.uid
$$;
revoke execute on function public.hangout_counts(timestamptz, timestamptz) from public, anon;
grant execute on function public.hangout_counts(timestamptz, timestamptz) to authenticated;

-- ============================================================
-- 20261103213625  gymnify_state_table
-- ============================================================
create table if not exists public.gymnify_state (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  data jsonb not null,
  updated bigint not null default 0,
  created_at timestamptz not null default now(),
  constraint gymnify_state_size check (pg_column_size(data) < 3000000)
);
alter table public.gymnify_state enable row level security;
create policy "own gymnify state" on public.gymnify_state
  for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));
comment on table public.gymnify_state is 'Gymnify app: one synced JSON state per user. Separate from Klander tables.';

-- ============================================================
-- 20261110075233  gym_group_sessions
-- ============================================================
create table if not exists public.gym_prefs (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  group_ok boolean not null default false,
  updated_at timestamptz not null default now()
);
create table if not exists public.gym_sessions (
  id uuid primary key default gen_random_uuid(),
  host_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null default 'Group session' check (char_length(title) between 1 and 60),
  plan jsonb not null default '[]'::jsonb check (jsonb_typeof(plan) = 'array' and jsonb_array_length(plan) <= 40),
  status text not null default 'open' check (status in ('open','ended')),
  created_at timestamptz not null default now(),
  ended_at timestamptz
);
create table if not exists public.gym_session_members (
  session_id uuid not null references public.gym_sessions(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'invited' check (status in ('invited','joined','declined','left')),
  invited_by uuid references auth.users(id) on delete set null,
  joined_at timestamptz,
  primary key (session_id, user_id)
);
create index if not exists gym_session_members_user_idx on public.gym_session_members(user_id, status);
create index if not exists gym_session_members_inv_idx on public.gym_session_members(invited_by);
create table if not exists public.gym_session_sets (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.gym_sessions(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  client_key text not null check (char_length(client_key) <= 80),
  exercise text not null check (char_length(exercise) <= 80),
  set_no int not null default 1,
  weight_kg numeric check (weight_kg is null or (weight_kg >= 0 and weight_kg < 2000)),
  reps numeric check (reps is null or (reps >= 0 and reps < 10000)),
  is_pr boolean not null default false,
  created_at timestamptz not null default now(),
  unique (session_id, user_id, client_key)
);
create index if not exists gym_session_sets_session_idx on public.gym_session_sets(session_id, created_at);
create index if not exists gym_session_sets_user_idx on public.gym_session_sets(user_id);
create table if not exists public.gym_session_hi5 (
  id bigint generated always as identity primary key,
  session_id uuid not null references public.gym_sessions(id) on delete cascade,
  from_user uuid not null default auth.uid() references auth.users(id) on delete cascade,
  to_user uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists gym_session_hi5_session_idx on public.gym_session_hi5(session_id, created_at);
create index if not exists gym_session_hi5_from_idx on public.gym_session_hi5(from_user);
create index if not exists gym_session_hi5_to_idx on public.gym_session_hi5(to_user);
create index if not exists gym_sessions_host_idx on public.gym_sessions(host_id);

alter table public.gym_prefs enable row level security;
alter table public.gym_sessions enable row level security;
alter table public.gym_session_members enable row level security;
alter table public.gym_session_sets enable row level security;
alter table public.gym_session_hi5 enable row level security;

create or replace function public.gym_is_member(sid uuid, statuses text[])
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.gym_session_members m
    where m.session_id = sid and m.user_id = (select auth.uid()) and m.status = any(statuses));
$$;
create or replace function public.gym_blocked(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.blocks x
    where (x.user_id = a and x.blocked_id = b) or (x.user_id = b and x.blocked_id = a));
$$;
create or replace function public.gym_friend_of(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.friendships f where f.status = 'accepted'
    and ((f.requester = a and f.addressee = b) or (f.requester = b and f.addressee = a)));
$$;

create policy gym_prefs_own on public.gym_prefs for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy gym_sessions_read on public.gym_sessions for select to authenticated
  using (host_id = (select auth.uid()) or public.gym_is_member(id, array['invited','joined','left']));
create policy gym_members_read on public.gym_session_members for select to authenticated
  using (user_id = (select auth.uid()) or public.gym_is_member(session_id, array['joined','left']));
create policy gym_sets_read on public.gym_session_sets for select to authenticated
  using (public.gym_is_member(session_id, array['joined','left']));
create policy gym_sets_insert on public.gym_session_sets for insert to authenticated
  with check (user_id = (select auth.uid()) and public.gym_is_member(session_id, array['joined'])
    and exists (select 1 from public.gym_sessions s where s.id = session_id and s.status = 'open'));
create policy gym_sets_update on public.gym_session_sets for update to authenticated
  using (user_id = (select auth.uid()) and public.gym_is_member(session_id, array['joined']))
  with check (user_id = (select auth.uid()) and public.gym_is_member(session_id, array['joined']));
create policy gym_sets_delete on public.gym_session_sets for delete to authenticated
  using (user_id = (select auth.uid()) and public.gym_is_member(session_id, array['joined']));
create policy gym_hi5_read on public.gym_session_hi5 for select to authenticated
  using (public.gym_is_member(session_id, array['joined','left']));
create policy gym_hi5_insert on public.gym_session_hi5 for insert to authenticated
  with check (from_user = (select auth.uid()) and to_user <> (select auth.uid())
    and public.gym_is_member(session_id, array['joined'])
    and exists (select 1 from public.gym_session_members m where m.session_id = gym_session_hi5.session_id
      and m.user_id = to_user and m.status in ('joined','left')));

revoke insert, update, delete on public.gym_sessions, public.gym_session_members from authenticated, anon;
revoke all on public.gym_prefs, public.gym_sessions, public.gym_session_members,
  public.gym_session_sets, public.gym_session_hi5 from anon;

create or replace function public.gym_friends()
returns table(id uuid, display_name text, username text, colour text)
language sql stable security definer set search_path = '' as $$
  select p.id, p.display_name, p.username::text, p.colour
  from public.friendships f
  join public.profiles p on p.id = case when f.requester = (select auth.uid()) then f.addressee else f.requester end
  join public.gym_prefs g on g.user_id = p.id and g.group_ok
  where f.status = 'accepted'
    and (f.requester = (select auth.uid()) or f.addressee = (select auth.uid()))
    and not public.gym_blocked((select auth.uid()), p.id)
  order by coalesce(p.display_name, p.username::text);
$$;

create or replace function public.gym_invite(sid uuid, ids uuid[])
returns int language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid()); n int := 0; u uuid; cnt int; st text;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from public.gym_session_members m join public.gym_sessions s on s.id = m.session_id
      where m.session_id = sid and m.user_id = me and m.status = 'joined' and s.status = 'open') then
    raise exception 'you are not in this open session';
  end if;
  foreach u in array coalesce(ids, '{}') loop
    if u = me then continue; end if;
    if not public.gym_friend_of(me, u) or public.gym_blocked(me, u) then continue; end if;
    if not exists (select 1 from public.gym_prefs g where g.user_id = u and g.group_ok) then continue; end if;
    select count(*) into cnt from public.gym_session_members m where m.session_id = sid and m.status in ('invited','joined');
    select m.status into st from public.gym_session_members m where m.session_id = sid and m.user_id = u;
    if st in ('invited','joined') then continue; end if;
    if cnt >= 8 then exit; end if;
    insert into public.gym_session_members(session_id, user_id, status, invited_by)
      values (sid, u, 'invited', me)
      on conflict (session_id, user_id) do update set status = 'invited', invited_by = me
      where public.gym_session_members.status in ('declined','left');
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.gym_create_session(p_title text, p_plan jsonb, p_invite uuid[])
returns uuid language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid()); sid uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if (select count(*) from public.gym_sessions s where s.host_id = me and s.status = 'open') >= 3 then
    raise exception 'too many open sessions: end one first';
  end if;
  insert into public.gym_sessions(host_id, title, plan)
    values (me, left(coalesce(nullif(trim(p_title), ''), 'Group session'), 60), coalesce(p_plan, '[]'::jsonb))
    returning id into sid;
  insert into public.gym_session_members(session_id, user_id, status, joined_at) values (sid, me, 'joined', now());
  perform public.gym_invite(sid, p_invite);
  return sid;
end $$;

create or replace function public.gym_respond(sid uuid, accept boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid());
begin
  if me is null then raise exception 'not signed in'; end if;
  update public.gym_session_members m
     set status = case when accept then 'joined' else 'declined' end,
         joined_at = case when accept then now() else m.joined_at end
   where m.session_id = sid and m.user_id = me and m.status = 'invited'
     and exists (select 1 from public.gym_sessions s where s.id = sid and s.status = 'open');
  if not found then raise exception 'no open invite'; end if;
end $$;

create or replace function public.gym_leave(sid uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid());
begin
  if me is null then raise exception 'not signed in'; end if;
  update public.gym_session_members m set status = 'left'
   where m.session_id = sid and m.user_id = me and m.status in ('joined','invited');
  if not exists (select 1 from public.gym_session_members m where m.session_id = sid and m.status = 'joined') then
    update public.gym_sessions s set status = 'ended', ended_at = now() where s.id = sid and s.status = 'open';
  end if;
end $$;

create or replace function public.gym_end(sid uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid());
begin
  update public.gym_sessions s set status = 'ended', ended_at = now()
   where s.id = sid and s.host_id = me and s.status = 'open';
  if not found then raise exception 'only the host can end an open session'; end if;
end $$;

create or replace function public.gym_my_sessions()
returns table(id uuid, title text, host_id uuid, status text, plan jsonb, created_at timestamptz,
              my_status text, members jsonb)
language sql stable security definer set search_path = '' as $$
  select s.id, s.title, s.host_id, s.status, s.plan, s.created_at, me.status,
    (select jsonb_agg(jsonb_build_object('id', m.user_id,
        'name', coalesce(nullif(p.display_name, ''), p.username::text, 'Friend'),
        'colour', p.colour, 'status', m.status) order by m.joined_at nulls last, p.username::text)
       from public.gym_session_members m left join public.profiles p on p.id = m.user_id
      where m.session_id = s.id and m.status in ('invited','joined','left'))
  from public.gym_session_members me
  join public.gym_sessions s on s.id = me.session_id
  where me.user_id = (select auth.uid()) and me.status in ('invited','joined','left')
    and (s.status = 'open' or s.ended_at > now() - interval '12 hours')
  order by s.created_at desc
  limit 20;
$$;

revoke execute on function public.gym_is_member(uuid, text[]), public.gym_blocked(uuid, uuid), public.gym_friend_of(uuid, uuid),
  public.gym_friends(), public.gym_invite(uuid, uuid[]), public.gym_create_session(text, jsonb, uuid[]),
  public.gym_respond(uuid, boolean), public.gym_leave(uuid), public.gym_end(uuid), public.gym_my_sessions() from public, anon;
grant execute on function public.gym_is_member(uuid, text[]), public.gym_friends(), public.gym_invite(uuid, uuid[]),
  public.gym_create_session(text, jsonb, uuid[]), public.gym_respond(uuid, boolean), public.gym_leave(uuid),
  public.gym_end(uuid), public.gym_my_sessions() to authenticated;

select cron.schedule('gym-session-cleanup', '23 3 * * *',
  $$delete from public.gym_sessions where created_at < now() - interval '30 days'$$);
comment on table public.gym_sessions is 'Gymnify group sessions: invite-only, friends only, auto-deleted after 30 days.';

-- ============================================================
-- 20261110075255  gym_group_sessions_lock_helpers
-- ============================================================
revoke execute on function public.gym_blocked(uuid, uuid), public.gym_friend_of(uuid, uuid) from authenticated, anon, public;

-- ============================================================
-- 20261112151708  schedule_tokens
-- ============================================================
create table if not exists public.schedule_tokens (
  user_id uuid primary key references auth.users(id) on delete cascade,
  token text not null unique default encode(extensions.gen_random_bytes(18), 'hex'),
  created_at timestamptz not null default now()
);
alter table public.schedule_tokens enable row level security;
-- no policies: only the service role (the schedule Edge Function) can read it
;

-- ============================================================
-- 20261207200539  flow_sync_secret
-- ============================================================
create schema if not exists private;
create table if not exists private.flow_sync (id int primary key default 1, secret text not null default encode(gen_random_bytes(24),'hex'));
insert into private.flow_sync (id) values (1) on conflict do nothing;
create or replace function public.flow_check_secret(s text) returns boolean language sql security definer set search_path = '' as $$ select exists(select 1 from private.flow_sync where secret = s) $$;
revoke all on function public.flow_check_secret(text) from public, anon, authenticated;
grant execute on function public.flow_check_secret(text) to service_role;

-- ============================================================
-- Not created by any migration: added so a rebuilt database sends notifications
-- ============================================================
select cron.schedule('klander-push', '* * * * *', 'select private.run_push()');
