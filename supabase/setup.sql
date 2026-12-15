-- Hunch database setup for Supabase (Postgres).
-- Players never touch tables directly: every table has RLS on with no policies,
-- and the browser only calls the public hunch_* functions below.
-- Owner jobs (midnight drop, grading, migration) use functions in the private
-- "admin" schema, which the public API cannot reach.

create extension if not exists pgcrypto with schema extensions;

-- ---------- tables ----------
create table if not exists public.days (
  date text primary key check (date ~ '^\d{4}-\d{2}-\d{2}$'),
  data jsonb not null,
  updated_at timestamptz not null default now()
);

create table if not exists public.players (
  id uuid primary key default gen_random_uuid(),
  name text not null check (name ~ '^[A-Za-z0-9_]{3,16}$'),
  pin_hash text,                       -- null = imported player who hasn't set a PIN yet
  joined bigint not null default (extract(epoch from now())*1000)::bigint,
  fails int not null default 0,
  locked_until timestamptz
);
create unique index if not exists players_name_key on public.players (lower(name));

create table if not exists public.sessions (
  token_hash text primary key,
  player_id uuid not null references public.players(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.picks (
  player_id uuid not null references public.players(id) on delete cascade,
  date text not null references public.days(date) on delete cascade,
  qid text not null check (qid ~ '^(q\d{1,2}|bonus)$'),
  pick jsonb not null,
  primary key (player_id, date, qid)
);

alter table public.days enable row level security;
alter table public.players enable row level security;
alter table public.sessions enable row level security;
alter table public.picks enable row level security;
revoke all on public.days, public.players, public.sessions, public.picks from anon, authenticated;

-- ---------- helpers ----------
create or replace function public._hunch_today() returns text
language sql stable set search_path = public as $$
  select to_char(now() at time zone 'America/New_York', 'YYYY-MM-DD')
$$;

create or replace function public._hunch_cutoff(d public.days) returns timestamptz
language sql stable set search_path = public as $$
  select coalesce((d.data->>'cutoff')::timestamptz,
                  ((d.date::date + time '13:00') at time zone 'America/New_York'))
$$;

create or replace function public._hunch_me(p_token text) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select s.player_id from public.sessions s
  where p_token is not null and s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
$$;

create or replace function public._hunch_new_session(p_player uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare t text := encode(gen_random_bytes(24), 'hex');
begin
  insert into public.sessions(token_hash, player_id) values (encode(digest(t, 'sha256'), 'hex'), p_player);
  return t;
end $$;

-- ---------- public API (browser) ----------

-- Everything the page needs. Before a day's cutoff, other players' picks stay
-- hidden (only "who has locked in" is shared) and the bonus answer is only
-- sent to players who have already answered the bonus.
create or replace function public.hunch_state(p_token text default null, p_ver text default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare
  me uuid := public._hunch_me(p_token);
  today text := public._hunch_today();
  ver text;
  out_days jsonb; out_players jsonb; out_picks jsonb; out_locked jsonb;
begin
  select md5(concat_ws('|', me, today,
      (select max(updated_at) from public.days), (select count(*) from public.days),
      (select count(*) from public.days d where now() >= public._hunch_cutoff(d)),
      (select count(*) from public.players), (select max(joined) from public.players),
      (select count(*) from public.picks)))
    into ver;
  if p_ver is not null and p_ver = ver then
    return jsonb_build_object('ver', ver, 'same', true);
  end if;

  select coalesce(jsonb_object_agg(d.date,
           case when now() < public._hunch_cutoff(d)
                 and d.data ? 'bonus'
                 and not exists (select 1 from public.picks p where p.player_id = me and p.date = d.date and p.qid = 'bonus')
                then jsonb_set(d.data, '{bonus}', (d.data->'bonus') - 'answer' - 'explain')
                else d.data end), '{}'::jsonb)
    into out_days
    from public.days d where d.date <= today;

  select coalesce(jsonb_object_agg(id, jsonb_build_object('name', name, 'joined', joined)), '{}'::jsonb)
    into out_players from public.players;

  select coalesce(jsonb_object_agg(player_id, dates), '{}'::jsonb) into out_picks from (
    select player_id, jsonb_object_agg(date, qs) as dates from (
      select p.player_id, p.date, jsonb_object_agg(p.qid, p.pick) as qs
      from public.picks p join public.days d on d.date = p.date
      where p.player_id = me or now() >= public._hunch_cutoff(d)
      group by p.player_id, p.date
    ) a group by player_id
  ) b;

  select coalesce(jsonb_object_agg(date, ids), '{}'::jsonb) into out_locked from (
    select p.date, jsonb_agg(distinct p.player_id) as ids
    from public.picks p join public.days d on d.date = p.date
    where now() < public._hunch_cutoff(d)
    group by p.date
  ) c;

  return jsonb_build_object('ver', ver, 'me', me, 'now', (extract(epoch from now())*1000)::bigint,
    'days', out_days, 'players', out_players, 'picks', out_picks, 'locked', out_locked);
end $$;

-- New player (or first sign-in for an imported player whose PIN isn't set yet).
create or replace function public.hunch_signup(p_name text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare pl public.players; n text := trim(coalesce(p_name, ''));
begin
  if n !~ '^[A-Za-z0-9_]{3,16}$' then return jsonb_build_object('error', '3 to 16 letters, numbers or underscores.'); end if;
  if lower(n) = 'claude' then return jsonb_build_object('error', 'That name is taken.'); end if;
  if coalesce(p_pin, '') !~ '^\d{4,6}$' then return jsonb_build_object('error', 'PIN is 4 to 6 digits.'); end if;
  select * into pl from public.players where lower(name) = lower(n);
  if found then
    if pl.pin_hash is not null then
      return jsonb_build_object('error', 'That name is taken. If it''s you, sign in instead.');
    end if;
    update public.players set pin_hash = crypt(p_pin, gen_salt('bf')), fails = 0, locked_until = null where id = pl.id;
  else
    insert into public.players(name, pin_hash) values (n, crypt(p_pin, gen_salt('bf'))) returning * into pl;
  end if;
  return jsonb_build_object('id', pl.id, 'name', pl.name, 'token', public._hunch_new_session(pl.id));
end $$;

-- Sign back in on a new phone/browser. 5 wrong PINs locks the name for 15 minutes.
create or replace function public.hunch_login(p_name text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare pl public.players;
begin
  select * into pl from public.players where lower(name) = lower(trim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('error', 'No player by that name.'); end if;
  if pl.pin_hash is null then return jsonb_build_object('error', 'That name has no PIN yet. Use "New here" to set one.'); end if;
  if pl.locked_until is not null and pl.locked_until > now() then
    return jsonb_build_object('error', 'Too many tries. Wait 15 minutes.');
  end if;
  if crypt(coalesce(p_pin, ''), pl.pin_hash) <> pl.pin_hash then
    update public.players
      set fails = case when fails + 1 >= 5 then 0 else fails + 1 end,
          locked_until = case when fails + 1 >= 5 then now() + interval '15 minutes' else locked_until end
      where id = pl.id;
    return jsonb_build_object('error', 'Wrong PIN.');
  end if;
  update public.players set fails = 0, locked_until = null where id = pl.id;
  return jsonb_build_object('id', pl.id, 'name', pl.name, 'token', public._hunch_new_session(pl.id));
end $$;

create or replace function public.hunch_logout(p_token text)
returns jsonb language sql security definer set search_path = public, extensions as $$
  delete from public.sessions where token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex');
  select '{"ok":true}'::jsonb;
$$;

-- Lock in one call. Only today's day, only before the cutoff, only once per call.
create or replace function public.hunch_save_pick(p_token text, p_date text, p_qid text, p_pick jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare me uuid := public._hunch_me(p_token); d public.days; ok boolean; n int;
begin
  if me is null then return jsonb_build_object('error', 'signin'); end if;
  select * into d from public.days where date = p_date;
  if not found or p_date <> public._hunch_today() then return jsonb_build_object('error', 'That day isn''t open.'); end if;
  if now() >= public._hunch_cutoff(d) then return jsonb_build_object('error', 'Too late, it''s past the cutoff.'); end if;
  if p_qid = 'bonus' then ok := d.data ? 'bonus';
  else ok := exists (select 1 from jsonb_array_elements(d.data->'questions') q where q->>'id' = p_qid); end if;
  if not ok then return jsonb_build_object('error', 'Unknown call.'); end if;
  if jsonb_typeof(p_pick) <> 'object' or length(p_pick::text) > 300 then return jsonb_build_object('error', 'Bad pick.'); end if;
  insert into public.picks(player_id, date, qid, pick)
    values (me, p_date, p_qid, p_pick || jsonb_build_object('at', (extract(epoch from now())*1000)::bigint))
    on conflict do nothing;
  get diagnostics n = row_count;
  if n = 0 then return jsonb_build_object('error', 'Already locked.'); end if;
  return jsonb_build_object('ok', true);
end $$;

grant usage on schema public to anon, authenticated;
revoke all on all functions in schema public from public, anon, authenticated;
grant execute on function public.hunch_state(text, text), public.hunch_signup(text, text),
  public.hunch_login(text, text), public.hunch_logout(text),
  public.hunch_save_pick(text, text, text, jsonb) to anon, authenticated;

-- ---------- owner-only (private schema, not reachable from the browser) ----------
create schema if not exists admin;
revoke all on schema admin from public, anon, authenticated;

-- Post a new day. Refuses to overwrite: published questions never change.
create or replace function admin.create_day(p_date text, p_data jsonb) returns text
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.days where date = p_date) then
    raise exception 'Day % already exists; published questions never change', p_date;
  end if;
  insert into public.days(date, data) values (p_date, p_data);
  return 'created ' || p_date;
end $$;

-- Grade: merges into results/notes, keeps earlier entries, touches nothing else.
create or replace function admin.grade(p_date text, p_results jsonb, p_notes jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  update public.days set
    data = data || jsonb_build_object(
      'results', coalesce(data->'results', '{}'::jsonb) || coalesce(p_results, '{}'::jsonb),
      'notes',   coalesce(data->'notes',   '{}'::jsonb) || coalesce(p_notes,   '{}'::jsonb)),
    updated_at = now()
  where date = p_date returning data->'results' into r;
  if r is null then raise exception 'No day %', p_date; end if;
  return r;
end $$;

-- Emergency/migration only: replace a whole day doc.
create or replace function admin.put_day(p_date text, p_data jsonb) returns text
language sql security definer set search_path = public as $$
  insert into public.days(date, data) values (p_date, p_data)
  on conflict (date) do update set data = excluded.data, updated_at = now();
  select 'saved ' || p_date;
$$;

-- Migration: create a player with no PIN; they claim it by signing up with the same name.
create or replace function admin.add_player(p_name text, p_joined bigint default null) returns uuid
language sql security definer set search_path = public as $$
  insert into public.players(name, joined)
  values (p_name, coalesce(p_joined, (extract(epoch from now())*1000)::bigint))
  returning id;
$$;

-- Migration: copy one player's picks for a day ({"q1":{...},"bonus":{...}}).
create or replace function admin.put_picks(p_player uuid, p_date text, p_picks jsonb) returns int
language sql security definer set search_path = public as $$
  insert into public.picks(player_id, date, qid, pick)
  select p_player, p_date, key, value from jsonb_each(p_picks)
  on conflict (player_id, date, qid) do update set pick = excluded.pick;
  select count(*)::int from public.picks where player_id = p_player and date = p_date;
$$;

-- Forgot PIN: clears it so the player can set a new one via "New here" with the same name.
create or replace function admin.reset_pin(p_name text) returns text
language sql security definer set search_path = public as $$
  delete from public.sessions where player_id = (select id from public.players where lower(name) = lower(p_name));
  update public.players set pin_hash = null, fails = 0, locked_until = null where lower(name) = lower(p_name);
  select 'reset ' || p_name;
$$;

-- Full backup in the same shape as the old claude.ai database.
create or replace function admin.dump() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'days', (select coalesce(jsonb_object_agg(date, data), '{}') from public.days),
    'players', (select coalesce(jsonb_object_agg(id, jsonb_build_object('name', name, 'joined', joined, 'has_pin', pin_hash is not null)), '{}') from public.players),
    'picks', (select coalesce(jsonb_object_agg(player_id, dates), '{}') from (
       select player_id, jsonb_object_agg(date, qs) dates from (
         select player_id, date, jsonb_object_agg(qid, pick) qs from public.picks group by player_id, date) a
       group by player_id) b));
$$;

revoke all on all functions in schema admin from public, anon, authenticated;

-- After this file, run migrate-002-bonus-timer.sql (30-second timed bonus, Dec 15 2026).
