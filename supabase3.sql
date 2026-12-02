-- Échecs à trois dimensions : saisons mensuelles (script n°3)
-- À coller dans Supabase > SQL Editor > New query, puis « Run ». Peut être relancé sans risque.
--
-- Chaque mois est une saison. Les points de saison sont la somme des ELO gagnés ou perdus
-- pendant le mois (on part de 0 le 1er du mois). Un déclencheur sur la table players
-- les calcule tout seul à chaque partie classée : rien à changer dans les autres fonctions.

alter table public.players add column if not exists season text not null default '';
alter table public.players add column if not exists season_pts int not null default 0;
alter table public.players add column if not exists season_games int not null default 0;
alter table public.players add column if not exists prev_season text not null default '';
alter table public.players add column if not exists prev_pts int not null default 0;
alter table public.players add column if not exists prev_games int not null default 0;
create index if not exists players_season on public.players (season, season_pts desc);
create index if not exists players_prev_season on public.players (prev_season, prev_pts desc);

-- saison en cours, à l'heure de Paris : « 2026-12 »
create or replace function public.cur_season() returns text
language sql stable as $$ select to_char(now() at time zone 'Europe/Paris', 'YYYY-MM') $$;

create or replace function public.season_track() returns trigger
language plpgsql as $$
declare s text := public.cur_season();
begin
  if tg_op = 'INSERT' then
    if new.games > 0 then
      new.season := s; new.season_pts := new.elo - 1200; new.season_games := new.games;
    end if;
    return new;
  end if;
  if new.games is distinct from old.games or new.elo is distinct from old.elo then
    if new.season is distinct from s then
      if coalesce(new.season, '') <> '' then
        new.prev_season := new.season; new.prev_pts := new.season_pts; new.prev_games := new.season_games;
      end if;
      new.season := s; new.season_pts := 0; new.season_games := 0;
    end if;
    new.season_pts := new.season_pts + (new.elo - old.elo);
    if new.games > old.games then new.season_games := new.season_games + (new.games - old.games); end if;
  end if;
  return new;
end $$;

drop trigger if exists season_track on public.players;
create trigger season_track before insert or update on public.players
  for each row execute function public.season_track();

-- classement d'une saison (en cours ou passée)
create or replace function public.season_board(p_season text, p_limit int default 50)
returns table (id uuid, name text, pts int, games int, elo int)
language sql stable security definer set search_path = public as $$
  select t.id, t.name, t.pts, t.g, t.elo from (
    select p.id, p.name, p.season_pts as pts, p.season_games as g, p.elo
      from public.players p where p.season = p_season and p.season_games > 0
    union all
    select p.id, p.name, p.prev_pts, p.prev_games, p.elo
      from public.players p where p.prev_season = p_season and p.prev_games > 0
  ) t order by t.pts desc, t.g desc, t.id
  limit least(greatest(coalesce(p_limit, 50), 1), 100)
$$;

revoke all on function public.season_board(text, int) from public;
grant execute on function public.season_board(text, int) to anon, authenticated;
revoke all on function public.season_track() from public, anon, authenticated;
grant select on public.players to anon, authenticated;

notify pgrst, 'reload schema';
