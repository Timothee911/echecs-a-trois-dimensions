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

-- ============ 2. Parties en ligne classées ============
-- Chaque joueur envoie le résultat de la partie ; l'ELO ne bouge que si les DEUX joueurs
-- envoient le même résultat. Aucun accès direct à la table : tout passe par la fonction.
create table if not exists public.online_games (
  gid text primary key check (gid ~ '^[a-z0-9]{6,40}$'),
  white uuid,
  black uuid,
  wres text check (wres in ('w', 'b', 'd')),
  bres text check (bres in ('w', 'b', 'd')),
  wmoves int,
  bmoves int,
  status text not null default 'pending' check (status in ('pending', 'done', 'disputed', 'void', 'capped')),
  wdelta int,
  bdelta int,
  created_at timestamptz not null default now(),
  done_at timestamptz
);
create index if not exists online_games_pair on public.online_games (white, black, done_at desc);
alter table public.online_games enable row level security;

create or replace function public.report_online(p_gid text, p_me text, p_opp uuid, p_res text, p_moves int) returns json
language plpgsql security definer set search_path = public as $$
declare g public.online_games; uid uuid := auth.uid(); mine public.players; mv int;
  wp public.players; bp public.players; ew float8; sw float8; dw int; db int; recent int;
begin
  if uid is null then raise exception 'non connecté'; end if;
  if p_me not in ('w', 'b') or p_res not in ('w', 'b', 'd') or p_opp is null or p_opp = uid then raise exception 'données invalides'; end if;
  if p_gid is null or p_gid !~ '^[a-z0-9]{6,40}$' then raise exception 'données invalides'; end if;
  mv := least(greatest(coalesce(p_moves, 0), 0), 1000);
  delete from public.online_games where created_at < now() - interval '3 days';
  insert into public.players (id) values (uid) on conflict (id) do nothing;
  insert into public.online_games (gid) values (p_gid) on conflict (gid) do nothing;
  select * into g from public.online_games where gid = p_gid for update;
  -- les deux joueurs doivent se désigner mutuellement
  if p_me = 'w' then
    if (g.white is not null and g.white <> uid) or (g.black is not null and g.black <> p_opp) then raise exception 'conflit'; end if;
    if g.wres is not null and g.wres <> p_res then raise exception 'déjà envoyé'; end if;
    update public.online_games set white = uid, black = p_opp, wres = p_res, wmoves = mv where gid = p_gid;
  else
    if (g.black is not null and g.black <> uid) or (g.white is not null and g.white <> p_opp) then raise exception 'conflit'; end if;
    if g.bres is not null and g.bres <> p_res then raise exception 'déjà envoyé'; end if;
    update public.online_games set black = uid, white = p_opp, bres = p_res, bmoves = mv where gid = p_gid;
  end if;
  select * into g from public.online_games where gid = p_gid;

  if g.status = 'pending' and g.wres is not null and g.bres is not null then
    if g.wres <> g.bres then
      update public.online_games set status = 'disputed', done_at = now() where gid = p_gid;
    elsif least(g.wmoves, g.bmoves) < 6 then
      update public.online_games set status = 'void', done_at = now() where gid = p_gid;
    else
      select count(*) into recent from public.online_games o
        where o.status = 'done' and o.done_at > now() - interval '24 hours'
          and ((o.white = g.white and o.black = g.black) or (o.white = g.black and o.black = g.white));
      if recent >= 3 then
        update public.online_games set status = 'capped', done_at = now() where gid = p_gid;
      else
        insert into public.players (id) values (g.white) on conflict (id) do nothing;
        insert into public.players (id) values (g.black) on conflict (id) do nothing;
        -- verrouillage dans un ordre fixe pour éviter les blocages croisés
        perform 1 from public.players where id in (g.white, g.black) order by id for update;
        select * into wp from public.players where id = g.white;
        select * into bp from public.players where id = g.black;
        ew := 1 / (1 + power(10, (bp.elo - wp.elo) / 400.0));
        sw := case g.wres when 'w' then 1 when 'b' then 0 else 0.5 end;
        dw := round(32 * (sw - ew)); db := -dw;
        update public.players set elo = greatest(100, elo + dw), best = greatest(best, elo + dw), games = games + 1,
          wins = wins + (g.wres = 'w')::int, losses = losses + (g.wres = 'b')::int, draws = draws + (g.wres = 'd')::int, last_game = now()
          where id = g.white;
        update public.players set elo = greatest(100, elo + db), best = greatest(best, elo + db), games = games + 1,
          wins = wins + (g.wres = 'b')::int, losses = losses + (g.wres = 'w')::int, draws = draws + (g.wres = 'd')::int, last_game = now()
          where id = g.black;
        insert into public.game_log (player, opp, res, delta, kind, moves) values
          (g.white, bp.name, case g.wres when 'w' then 'w' when 'b' then 'l' else 'd' end, dw, 'online', g.wmoves),
          (g.black, wp.name, case g.wres when 'b' then 'w' when 'w' then 'l' else 'd' end, db, 'online', g.bmoves);
        delete from public.game_log where player in (g.white, g.black) and id not in (
          select x.id from (select l.id, row_number() over (partition by l.player order by l.at desc, l.id desc) rn
                            from public.game_log l where l.player in (g.white, g.black)) x where x.rn <= 30);
        update public.online_games set status = 'done', wdelta = dw, bdelta = db, done_at = now() where gid = p_gid;
      end if;
    end if;
    select * into g from public.online_games where gid = p_gid;
  end if;
  select * into mine from public.players where id = uid;
  return json_build_object('status', g.status, 'delta', case when p_me = 'w' then g.wdelta else g.bdelta end, 'me', to_jsonb(mine));
end $$;

-- ============ Droits ============
grant usage on schema public to anon, authenticated;
grant select on public.players, public.game_log to anon, authenticated;
revoke all on function public.report_game(text, int, int) from public, anon;
revoke all on function public.set_progress(int, int, int, text[]) from public, anon;
revoke all on function public.report_online(text, text, uuid, text, int) from public, anon;
grant execute on function public.report_game(text, int, int) to authenticated;
grant execute on function public.set_progress(int, int, int, text[]) to authenticated;
grant execute on function public.report_online(text, text, uuid, text, int) to authenticated;
notify pgrst, 'reload schema';
