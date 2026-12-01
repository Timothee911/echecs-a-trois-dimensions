-- Échecs à trois dimensions : mise à jour n°2 (profil public, succès, parties classées en ligne)
-- À coller dans Supabase > SQL Editor > New query, puis « Run ». Peut être relancé sans risque.

-- ============ 1. Profil public ============
alter table public.players
  add column if not exists streak int not null default 0,
  add column if not exists best_streak int not null default 0,
  add column if not exists puzzles int not null default 0,
  add column if not exists ach text[] not null default '{}';

create table if not exists public.game_log (
  id bigint generated always as identity primary key,
  player uuid not null references public.players(id) on delete cascade,
  opp text not null,
  res text not null check (res in ('w', 'l', 'd')),
  delta int not null default 0,
  kind text not null default 'bot' check (kind in ('bot', 'online')),
  moves int not null default 0,
  at timestamptz not null default now()
);
create index if not exists game_log_player on public.game_log (player, at desc);
alter table public.game_log enable row level security;
drop policy if exists "lecture publique" on public.game_log;
create policy "lecture publique" on public.game_log for select using (true);

-- report_game : comme avant, et garde en plus les parties récentes pour le profil
create or replace function public.report_game(res text, lvl int, moves int) returns public.players
language plpgsql security definer set search_path = public as $$
declare p public.players; rb int; ew float8; s float8; d int; old int;
begin
  if auth.uid() is null then raise exception 'non connecté'; end if;
  if res not in ('w', 'l', 'd') or lvl not in (1, 2, 3) then raise exception 'données invalides'; end if;
  if res = 'w' and coalesce(moves, 0) < 3 then raise exception 'partie trop courte'; end if;
  insert into public.players (id) values (auth.uid()) on conflict (id) do nothing;
  select * into p from public.players where id = auth.uid() for update;
  if p.last_game is not null and p.last_game > now() - interval '15 seconds' then raise exception 'trop rapide'; end if;
  rb := case lvl when 1 then 800 when 2 then 1200 else 1500 end;
  ew := 1 / (1 + power(10, (rb - p.elo) / 400.0));
  s := case res when 'w' then 1 when 'd' then 0.5 else 0 end;
  d := round(32 * (s - ew));
  old := p.elo;
  update public.players set
    elo = greatest(100, elo + d),
    best = greatest(best, elo + d),
    games = games + 1,
    wins = wins + (res = 'w')::int,
    losses = losses + (res = 'l')::int,
    draws = draws + (res = 'd')::int,
    last_game = now()
  where id = auth.uid()
  returning * into p;
  insert into public.game_log (player, opp, res, delta, kind, moves)
    values (auth.uid(), case lvl when 1 then 'Bot Facile' when 2 then 'Bot Moyen' else 'Bot Fort' end, res, p.elo - old, 'bot', coalesce(moves, 0));
  delete from public.game_log where player = auth.uid()
    and id not in (select id from public.game_log where player = auth.uid() order by at desc, id desc limit 30);
  return p;
end $$;

-- Série de puzzles et succès (cosmétique : affichés sur le profil)
create or replace function public.set_progress(st int, bs int, pz int, a text[]) returns public.players
language plpgsql security definer set search_path = public as $$
declare p public.players;
  known text[] := array['first_game','first_win','win_easy','win_mid','win_hard','quick_win','draw','games10','wins10','elo1400',
    'unicorn_mate','knight_mate','promo','capture_queen','big_jump','puz_first','puz_mate2','puz_total10','puz_streak7',
    'tuto','replay','share','online_game','online_win'];
begin
  if auth.uid() is null then raise exception 'non connecté'; end if;
  insert into public.players (id) values (auth.uid()) on conflict (id) do nothing;
  update public.players set
    streak = least(greatest(coalesce(st, 0), 0), 1000),
    best_streak = least(greatest(coalesce(bs, 0), 0), 1000),
    puzzles = least(greatest(coalesce(pz, 0), 0), 100000),
    ach = coalesce((select array_agg(distinct x) from unnest(coalesce(a, '{}')) x where x = any(known)), '{}')
  where id = auth.uid()
  returning * into p;
  return p;
end $$;

-- ============ Droits ============
grant usage on schema public to anon, authenticated;
grant select on public.players, public.game_log to anon, authenticated;
revoke all on function public.report_game(text, int, int) from public, anon;
revoke all on function public.set_progress(int, int, int, text[]) from public, anon;
grant execute on function public.report_game(text, int, int) to authenticated;
grant execute on function public.set_progress(int, int, int, text[]) to authenticated;
notify pgrst, 'reload schema';
