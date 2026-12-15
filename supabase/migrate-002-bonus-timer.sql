-- Hunch migration 002 (Dec 15, 2026): 30-second timed bonus.
-- Adds one table (bonus_starts) and one function (hunch_start_bonus); updates hunch_state and hunch_save_pick.
-- Existing tables and data are untouched. Safe to run more than once.

create table if not exists public.bonus_starts (
  player_id uuid not null references public.players(id) on delete cascade,
  date text not null,
  started_at timestamptz not null default now(),
  primary key (player_id, date)
);
alter table public.bonus_starts enable row level security;
revoke all on public.bonus_starts from anon, authenticated;

-- The bonus as the browser may see it: no answer/explain until you've answered or the cutoff passed,
-- and no question text until you've pressed Start (then "started" = epoch ms, "secs" = time allowed).
create or replace function public._hunch_bonus_view(d public.days, me uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select case
    when not (d.data ? 'bonus') then null
    when now() >= public._hunch_cutoff(d)
      or exists (select 1 from public.picks p where p.player_id = me and p.date = d.date and p.qid = 'bonus')
      then d.data->'bonus'
    when exists (select 1 from public.bonus_starts b where b.player_id = me and b.date = d.date)
      then ((d.data->'bonus') - 'answer' - 'explain')
           || jsonb_build_object('secs', 30, 'started',
                (select (extract(epoch from b.started_at)*1000)::bigint from public.bonus_starts b where b.player_id = me and b.date = d.date))
    else ((d.data->'bonus') - 'answer' - 'explain' - 'q' - 'hint') || jsonb_build_object('secs', 30, 'timed', true)
  end
$$;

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
      (select count(*) from public.picks),
      (select count(*) from public.bonus_starts b where b.player_id = me)))
    into ver;
  if p_ver is not null and p_ver = ver then
    return jsonb_build_object('ver', ver, 'same', true);
  end if;

  select coalesce(jsonb_object_agg(d.date,
           case when d.data ? 'bonus' then jsonb_set(d.data, '{bonus}', public._hunch_bonus_view(d, me)) else d.data end), '{}'::jsonb)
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

-- Press Start on the bonus: records the start time once (pressing again keeps the first time) and returns the question.
create or replace function public.hunch_start_bonus(p_token text, p_date text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare me uuid := public._hunch_me(p_token); d public.days;
begin
  if me is null then return jsonb_build_object('error', 'signin'); end if;
  select * into d from public.days where date = p_date;
  if not found or p_date <> public._hunch_today() or not (d.data ? 'bonus') then return jsonb_build_object('error', 'That day isn''t open.'); end if;
  if now() >= public._hunch_cutoff(d) then return jsonb_build_object('error', 'Too late, it''s past the cutoff.'); end if;
  insert into public.bonus_starts(player_id, date) values (me, p_date) on conflict do nothing;
  return jsonb_build_object('ok', true, 'now', (extract(epoch from now())*1000)::bigint, 'bonus', public._hunch_bonus_view(d, me));
end $$;

-- Save a pick. Bonus: must be started; anything arriving more than 40 s after Start (30 s + 10 s grace) locks as "late" (scores 0).
create or replace function public.hunch_save_pick(p_token text, p_date text, p_qid text, p_pick jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare me uuid := public._hunch_me(p_token); d public.days; ok boolean; n int; st timestamptz; late boolean := false;
begin
  if me is null then return jsonb_build_object('error', 'signin'); end if;
  select * into d from public.days where date = p_date;
  if not found or p_date <> public._hunch_today() then return jsonb_build_object('error', 'That day isn''t open.'); end if;
  if now() >= public._hunch_cutoff(d) then return jsonb_build_object('error', 'Too late, it''s past the cutoff.'); end if;
  if p_qid = 'bonus' then ok := d.data ? 'bonus';
  else ok := exists (select 1 from jsonb_array_elements(d.data->'questions') q where q->>'id' = p_qid); end if;
  if not ok then return jsonb_build_object('error', 'Unknown call.'); end if;
  if jsonb_typeof(p_pick) <> 'object' or length(p_pick::text) > 300 then return jsonb_build_object('error', 'Bad pick.'); end if;
  if p_qid = 'bonus' then
    select started_at into st from public.bonus_starts where player_id = me and date = p_date;
    if st is null then return jsonb_build_object('error', 'Hit Start on the bonus first.'); end if;
    if now() > st + interval '40 seconds' then late := true; p_pick := jsonb_build_object('late', true); end if;
    p_pick := p_pick || jsonb_build_object('secs', round(extract(epoch from now() - st)::numeric, 1));
  end if;
  insert into public.picks(player_id, date, qid, pick)
    values (me, p_date, p_qid, p_pick || jsonb_build_object('at', (extract(epoch from now())*1000)::bigint))
    on conflict do nothing;
  get diagnostics n = row_count;
  if n = 0 then return jsonb_build_object('error', 'Already locked.'); end if;
  return jsonb_build_object('ok', true, 'late', late);
end $$;

revoke all on function public._hunch_bonus_view(public.days, uuid) from public, anon, authenticated;
grant execute on function public.hunch_state(text, text), public.hunch_start_bonus(text, text),
  public.hunch_save_pick(text, text, text, jsonb) to anon, authenticated;
