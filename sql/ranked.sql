-- 007 – Zéro, zéro, sept : base du mode classé (Supabase / Postgres)
-- Toute la logique (Elo, pièces, boutique, bonus, anti-farm) est exécutée ici, côté serveur.
-- Le site n'a accès qu'aux fonctions publiques ci-dessous, avec la clé "anon" : jamais aux tables.

create extension if not exists pgcrypto with schema extensions;
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table public.items(
  id text primary key,
  kind text not null check (kind in ('c','a','t')),
  price int not null check (price > 0),
  icon text not null
);
insert into public.items(id,kind,price,icon) values
 ('res','c',40,'🔋'),('vest','c',100,'🦺'),('dbl','c',60,'🛡️'),
 ('av_fox','a',60,'🦊'),('av_wolf','a',80,'🐺'),('av_rocket','a',120,'🚀'),('av_dragon','a',150,'🐉'),('av_crown','a',300,'👑'),
 ('tt_sniper','t',100,'🎯'),('tt_wall','t',100,'🧱'),('tt_legend','t',250,'⭐');

create table public.players(
  id uuid primary key default gen_random_uuid(),
  secret_hash text not null,
  name text not null default 'Agent' check (char_length(name) between 1 and 16),
  elo int not null default 1000 check (elo between 0 and 4000),
  best int not null default 1000,
  games int not null default 0,
  wins int not null default 0,
  losses int not null default 0,
  streak int not null default 0,
  coins int not null default 50 check (coins >= 0),
  inv jsonb not null default '{"res":0,"vest":0,"dbl":0}',
  own text[] not null default '{}',
  avatar text not null default '🕵️',
  title text not null default '',
  eq text[] not null default '{}',
  created_at timestamptz not null default now(),
  seen_at timestamptz not null default now(),
  bot_done boolean not null default false
);

create table public.queue(
  player_id uuid primary key references public.players(id) on delete cascade,
  elo int not null,
  joined_at timestamptz not null default now(),
  polled_at timestamptz not null default now(),
  match_id uuid
);

create table public.matches(
  id uuid primary key default gen_random_uuid(),
  p1 uuid not null references public.players(id),
  p2 uuid not null references public.players(id),
  e1 int not null, e2 int not null,
  n1 text not null, n2 text not null,
  av1 text not null, av2 text not null,
  tt1 text not null default '', tt2 text not null default '',
  perks1 text[] not null default '{}', perks2 text[] not null default '{}',
  r1 text check (r1 in ('w','l')), r2 text check (r2 in ('w','l')),
  r1_at timestamptz, r2_at timestamptz,
  s1w smallint, s1l smallint, s2w smallint, s2l smallint,
  status text not null default 'active' check (status in ('active','done','disputed','void')),
  winner smallint,
  counted boolean not null default false,
  d1 int not null default 0, d2 int not null default 0,
  c1 int not null default 0, c2 int not null default 0,
  created_at timestamptz not null default now(),
  check (p1 <> p2)
);
create index on public.matches(p1, status);
create index on public.matches(p2, status);
create index on public.queue(polled_at);

alter table public.items enable row level security;
alter table public.players enable row level security;
alter table public.queue enable row level security;
alter table public.matches enable row level security;
revoke all on public.items, public.players, public.queue, public.matches from anon, authenticated;

-- ---------- fonctions internes (schéma private, non exposé) ----------
create or replace function private.tier(e int) returns int language sql immutable set search_path = '' as $$
  select case when e>=1700 then 5 when e>=1500 then 4 when e>=1300 then 3 when e>=1100 then 2 when e>=900 then 1 else 0 end
$$;

create or replace function private.auth(p_id uuid, p_secret text) returns public.players
language plpgsql security definer set search_path = public, extensions as $$
declare r public.players;
begin
  select * into r from public.players
   where id = p_id and secret_hash = encode(extensions.digest(coalesce(p_secret,''),'sha256'),'hex');
  if not found then raise exception 'auth' using errcode = '28000'; end if;
  update public.players set seen_at = now() where id = p_id;
  return r;
end $$;

create or replace function private.profile_json(pid uuid) returns json
language sql security definer set search_path = public as $$
  select json_build_object('id',id,'name',name,'elo',elo,'best',best,'games',games,'wins',wins,'losses',losses,
    'streak',streak,'coins',coins,'inv',inv,'own',own,'avatar',avatar,'title',title,'eq',eq)
  from public.players where id = pid
$$;

create or replace function private.settle(mid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  m public.matches; win int; age double precision; pair int;
  wp uuid; lp uuid; we int; le int; pw public.players; pl public.players;
  kw int; kl int; ew double precision; dw int; dl int; nw int; nl int; cw int; cl int;
  mult double precision := 1.0; ww int; wl int; lw int; ll int;
  rr record; run int := 0; tot int := 0;
begin
  select * into m from public.matches where id = mid for update;
  if not found or m.status <> 'active' then return; end if;
  age := extract(epoch from (now() - m.created_at));
  win := null;
  if m.r1='w' and m.r2='l' and age>=15 then win:=1;
  elsif m.r1='l' and m.r2='w' and age>=15 then win:=2;
  -- défaite déclarée seule : réglée tout de suite pour un abandon (sans score), sinon on laisse 6 s au gagnant pour confirmer le score
  elsif m.r1='l' and m.r2 is null and (m.s1w is null or now() - m.r1_at >= interval '6 seconds') then win:=2;
  elsif m.r2='l' and m.r1 is null and (m.s2w is null or now() - m.r2_at >= interval '6 seconds') then win:=1;
  elsif m.r1='w' and m.r2='w' then
    update public.matches set status='disputed' where id=m.id; return;
  elsif m.r1='l' and m.r2='l' then
    update public.matches set status='void' where id=m.id; return;
  elsif m.r1='w' and m.r2 is null and now()-m.r1_at >= interval '45 seconds' then win:=1;
  elsif m.r2='w' and m.r1 is null and now()-m.r2_at >= interval '45 seconds' then win:=2;
  elsif m.r1 is null and m.r2 is null and age > 900 then
    update public.matches set status='void' where id=m.id; return;
  end if;
  if win is null then return; end if;

  perform 1 from public.players where id in (m.p1, m.p2) order by id for update;
  if win=1 then wp:=m.p1; lp:=m.p2; we:=m.e1; le:=m.e2; else wp:=m.p2; lp:=m.p1; we:=m.e2; le:=m.e1; end if;

  -- anti-farm : on limite les VICTOIRES contre un même joueur (sur 24 h), pas le nombre de parties
  --   * au plus 5 victoires d'affilée contre lui, * au plus 10 victoires au total
  for rr in select winner, p1, p2 from public.matches
             where counted and created_at > now() - interval '24 hours'
               and ((p1=m.p1 and p2=m.p2) or (p1=m.p2 and p2=m.p1))
             order by created_at desc loop
    if (case when rr.winner=1 then rr.p1 else rr.p2 end) = wp then tot := tot + 1; end if;
  end loop;
  for rr in select winner, p1, p2 from public.matches
             where counted and created_at > now() - interval '24 hours'
               and ((p1=m.p1 and p2=m.p2) or (p1=m.p2 and p2=m.p1))
             order by created_at desc loop
    exit when (case when rr.winner=1 then rr.p1 else rr.p2 end) <> wp;
    run := run + 1;
  end loop;
  if run >= 5 or tot >= 10 then
    update public.matches set status='done', winner=win, counted=false where id=m.id; return;
  end if;

  select * into pw from public.players where id = wp;
  select * into pl from public.players where id = lp;
  kw := case when pw.games < 10 then 40 else 32 end;
  kl := case when pl.games < 10 then 40 else 32 end;
  -- écart d'Elo plafonné à 500 points dans le calcul
  ew := 1 / (1 + power(10::double precision, greatest(-500, least(500, le - we)) / 400.0));
  -- score des manches : pris en compte seulement si les DEUX joueurs l'ont déclaré et sont d'accord
  if win=1 then ww:=m.s1w; wl:=m.s1l; lw:=m.s2w; ll:=m.s2l; else ww:=m.s2w; wl:=m.s2l; lw:=m.s1w; ll:=m.s1l; end if;
  if m.r1 is not null and m.r2 is not null and ww=2 and ll=2 and wl=lw and wl in (0,1) then
    mult := case wl when 0 then 1.25 else 0.8 end;   -- 2-0 : écart plus fort ; 2-1 : match serré
  end if;
  dw := round(kw * (1 - ew) * mult)::int;
  dl := round(kl * (0 - (1 - ew)) * mult)::int;
  nw := least(4000, pw.elo + dw);
  nl := greatest(0, pl.elo + dl);
  cw := 20 + 10 * private.tier(we) + least(pw.streak + 1, 5) * 5;
  cl := 5 + 2 * private.tier(le);

  update public.players set elo=nw, best=greatest(best,nw), games=games+1, wins=wins+1, streak=streak+1, coins=coins+cw where id=wp;
  update public.players set elo=nl, games=games+1, losses=losses+1, streak=0, coins=coins+cl where id=lp;
  update public.matches set status='done', winner=win, counted=true,
    d1 = case when win=1 then dw else dl end, d2 = case when win=2 then dw else dl end,
    c1 = case when win=1 then cw else cl end, c2 = case when win=2 then cw else cl end
   where id = m.id;
end $$;

create or replace function private.settle_open(pid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare x uuid;
begin
  for x in select id from public.matches where status='active' and (p1=pid or p2=pid) loop
    perform private.settle(x);
  end loop;
end $$;

create or replace function private.result_json(mid uuid, pid uuid) returns json
language sql security definer set search_path = public as $$
  select json_build_object('status',m.status,'me',case when m.p1=pid then 1 else 2 end,'winner',m.winner,
    'counted',m.counted,'delta',case when m.p1=pid then m.d1 else m.d2 end,'coins',case when m.p1=pid then m.c1 else m.c2 end,
    'profile',private.profile_json(pid))
  from public.matches m where m.id = mid and (m.p1=pid or m.p2=pid)
$$;

create or replace function private.match_json(mid uuid, pid uuid) returns json
language sql security definer set search_path = public as $$
  select json_build_object('match_id',m.id,'me',case when m.p1=pid then 1 else 2 end,'host',(m.p1=pid),
    'elo_me',case when m.p1=pid then m.e1 else m.e2 end,
    'my_perks',case when m.p1=pid then m.perks1 else m.perks2 end,
    'opp',json_build_object('name',case when m.p1=pid then m.n2 else m.n1 end,'elo',case when m.p1=pid then m.e2 else m.e1 end,
      'av',case when m.p1=pid then m.av2 else m.av1 end,'tt',case when m.p1=pid then m.tt2 else m.tt1 end,
      'perks',case when m.p1=pid then m.perks2 else m.perks1 end))
  from public.matches m where m.id = mid
$$;

create or replace function private.take_perks(pid uuid) returns text[]
language plpgsql security definer set search_path = public as $$
declare p public.players; k text; got text[] := '{}'; inv2 jsonb;
begin
  select * into p from public.players where id = pid;
  inv2 := p.inv;
  foreach k in array p.eq loop
    if k in ('res','vest','dbl') and coalesce((inv2->>k)::int,0) > 0 and array_length(got,1) is distinct from 2 then
      got := got || k;
      inv2 := jsonb_set(inv2, array[k], to_jsonb((inv2->>k)::int - 1));
    end if;
  end loop;
  update public.players set inv = inv2,
    eq = (select coalesce(array_agg(x),'{}') from unnest(p.eq) x where coalesce((inv2->>x)::int,0) > 0)
   where id = pid;
  return got;
end $$;

create or replace function private.void_match(mid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m public.matches; k text;
begin
  select * into m from public.matches where id = mid for update;
  if not found or m.status <> 'active' or m.r1 is not null or m.r2 is not null then return; end if;
  perform 1 from public.players where id in (m.p1, m.p2) order by id for update;
  foreach k in array m.perks1 loop
    update public.players set inv = jsonb_set(inv, array[k], to_jsonb(coalesce((inv->>k)::int,0) + 1)) where id = m.p1;
  end loop;
  foreach k in array m.perks2 loop
    update public.players set inv = jsonb_set(inv, array[k], to_jsonb(coalesce((inv->>k)::int,0) + 1)) where id = m.p2;
  end loop;
  update public.matches set status = 'void' where id = m.id;
end $$;

-- ---------- fonctions publiques (appelées par le jeu avec la clé anon) ----------
create or replace function public.register_player(p_name text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare s text; nm text; pid uuid;
begin
  nm := left(btrim(regexp_replace(coalesce(p_name,''), '[^[:alnum:] _.-]', '', 'g')), 16);
  if nm = '' then nm := 'Agent'; end if;
  s := encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.players(secret_hash, name) values (encode(extensions.digest(s,'sha256'),'hex'), nm) returning id into pid;
  return json_build_object('id', pid, 'secret', s);
end $$;

create or replace function public.get_profile(p_id uuid, p_secret text) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform private.auth(p_id, p_secret);
  perform private.settle_open(p_id);
  return private.profile_json(p_id);
end $$;

create or replace function public.set_profile(p_id uuid, p_secret text, p_name text, p_avatar text, p_title text, p_eq text[]) returns json
language plpgsql security definer set search_path = public as $$
declare pl public.players; nm text; av text; tt text; eqn text[] := '{}'; k text;
begin
  pl := private.auth(p_id, p_secret);
  nm := left(btrim(regexp_replace(coalesce(p_name,''), '[^[:alnum:] _.-]', '', 'g')), 16);
  if nm = '' then nm := pl.name; end if;
  av := coalesce(p_avatar, '🕵️');
  if av <> '🕵️' and not exists (select 1 from public.items i where i.kind='a' and i.icon=av and i.id = any(pl.own)) then av := pl.avatar; end if;
  tt := coalesce(p_title, '');
  if tt <> '' and not exists (select 1 from public.items i where i.kind='t' and i.id=tt and i.id = any(pl.own)) then tt := pl.title; end if;
  foreach k in array coalesce(p_eq,'{}') loop
    if k in ('res','vest','dbl') and coalesce((pl.inv->>k)::int,0) > 0 and not (k = any(eqn)) and coalesce(array_length(eqn,1),0) < 2 then eqn := eqn || k; end if;
  end loop;
  update public.players set name=nm, avatar=av, title=tt, eq=eqn where id = p_id;
  return private.profile_json(p_id);
end $$;

create or replace function public.buy_item(p_id uuid, p_secret text, p_item text) returns json
language plpgsql security definer set search_path = public as $$
declare pl public.players; it public.items;
begin
  perform private.auth(p_id, p_secret);
  select * into pl from public.players where id = p_id for update;
  select * into it from public.items where id = p_item;
  if not found then raise exception 'item'; end if;
  if pl.coins < it.price then raise exception 'coins'; end if;
  if it.kind = 'c' then
    update public.players set coins = coins - it.price,
      inv = jsonb_set(inv, array[it.id], to_jsonb(coalesce((inv->>it.id)::int,0) + 1)) where id = p_id;
  else
    if it.id = any(pl.own) then raise exception 'owned'; end if;
    update public.players set coins = coins - it.price, own = own || it.id where id = p_id;
  end if;
  return private.profile_json(p_id);
end $$;

create or replace function public.queue_join(p_id uuid, p_secret text) returns json
language plpgsql security definer set search_path = public as $$
declare pl public.players; x record;
begin
  pl := private.auth(p_id, p_secret);
  for x in select id, created_at, r1, r2 from public.matches where status='active' and (p1=p_id or p2=p_id) loop
    if x.r1 is null and x.r2 is null and now() - x.created_at < interval '45 seconds' then
      perform private.void_match(x.id);
    else
      update public.matches set
        r1 = case when p1=p_id and r1 is null then 'l' else r1 end, r1_at = case when p1=p_id and r1 is null then now() else r1_at end,
        r2 = case when p2=p_id and r2 is null then 'l' else r2 end, r2_at = case when p2=p_id and r2 is null then now() else r2_at end
       where id = x.id;
      perform private.settle(x.id);
    end if;
  end loop;
  delete from public.queue where polled_at < now() - interval '1 minute';
  select * into pl from public.players where id = p_id;
  insert into public.queue(player_id, elo, joined_at, polled_at, match_id) values (p_id, pl.elo, now(), now(), null)
  on conflict (player_id) do update set elo = excluded.elo, joined_at = now(), polled_at = now(), match_id = null;
  return json_build_object('ok', true, 'elo', pl.elo);
end $$;

create or replace function public.queue_poll(p_id uuid, p_secret text) returns json
language plpgsql security definer set search_path = public as $$
declare q public.queue; o public.queue; w double precision; a public.players; b public.players; mid uuid; pk1 text[]; pk2 text[];
begin
  perform private.auth(p_id, p_secret);
  select * into q from public.queue where player_id = p_id for update;
  if not found then return json_build_object('state','none'); end if;
  if q.match_id is not null then
    delete from public.queue where player_id = p_id;
    return json_build_object('state','matched','match',private.match_json(q.match_id, p_id));
  end if;
  update public.queue set polled_at = now() where player_id = p_id;
  w := least(500, 100 + 10 * floor(extract(epoch from (now() - q.joined_at))));
  select * into o from public.queue
   where player_id <> p_id and match_id is null and polled_at > now() - interval '10 seconds'
     and abs(elo - q.elo) <= greatest(w, least(500, 100 + 10 * floor(extract(epoch from (now() - joined_at)))))
   order by abs(elo - q.elo), joined_at
   limit 1 for update skip locked;
  if not found then
    return json_build_object('state','waiting','window',w,'waited',floor(extract(epoch from (now() - q.joined_at))));
  end if;
  perform 1 from public.players where id in (p_id, o.player_id) order by id for update;
  select * into a from public.players where id = p_id;
  select * into b from public.players where id = o.player_id;
  pk1 := private.take_perks(p_id);
  pk2 := private.take_perks(o.player_id);
  insert into public.matches(p1,p2,e1,e2,n1,n2,av1,av2,tt1,tt2,perks1,perks2)
   values (p_id, o.player_id, a.elo, b.elo, a.name, b.name, a.avatar, b.avatar, a.title, b.title, pk1, pk2)
   returning id into mid;
  update public.queue set match_id = mid where player_id = o.player_id;
  delete from public.queue where player_id = p_id;
  return json_build_object('state','matched','match',private.match_json(mid, p_id));
end $$;

create or replace function public.queue_leave(p_id uuid, p_secret text) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform private.auth(p_id, p_secret);
  delete from public.queue where player_id = p_id and match_id is null;
  return json_build_object('ok', true);
end $$;

drop function if exists public.report_result(uuid,text,uuid,boolean);
create or replace function public.report_result(p_id uuid, p_secret text, p_match uuid, p_won boolean, p_mine int default null, p_theirs int default null) returns json
language plpgsql security definer set search_path = public as $$
declare m public.matches; sm smallint := null; st smallint := null;
begin
  perform private.auth(p_id, p_secret);
  if p_mine is not null and p_theirs is not null and p_mine between 0 and 2 and p_theirs between 0 and 2
     and ((p_won and p_mine = 2 and p_theirs < 2) or (not p_won and p_theirs = 2 and p_mine < 2)) then
    sm := p_mine; st := p_theirs;
  end if;
  select * into m from public.matches where id = p_match and (p1 = p_id or p2 = p_id) for update;
  if not found then raise exception 'match'; end if;
  if m.status = 'active' then
    if m.p1 = p_id and m.r1 is null then
      update public.matches set r1 = case when p_won then 'w' else 'l' end, r1_at = now(), s1w = sm, s1l = st where id = m.id;
    elsif m.p2 = p_id and m.r2 is null then
      update public.matches set r2 = case when p_won then 'w' else 'l' end, r2_at = now(), s2w = sm, s2l = st where id = m.id;
    end if;
    perform private.settle(m.id);
  end if;
  return private.result_json(p_match, p_id);
end $$;

create or replace function public.get_match_result(p_id uuid, p_secret text, p_match uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform private.auth(p_id, p_secret);
  perform private.settle_open(p_id);
  return private.result_json(p_match, p_id);
end $$;

create or replace function public.cancel_match(p_id uuid, p_secret text, p_match uuid) returns json
language plpgsql security definer set search_path = public as $$
declare m public.matches;
begin
  perform private.auth(p_id, p_secret);
  select * into m from public.matches where id = p_match and (p1 = p_id or p2 = p_id);
  if not found then raise exception 'match'; end if;
  if m.status = 'active' and m.r1 is null and m.r2 is null and now() - m.created_at < interval '45 seconds' then
    perform private.void_match(m.id);
  end if;
  return private.result_json(p_match, p_id);
end $$;

create or replace function public.report_bot(p_id uuid, p_secret text, p_won boolean) returns json
language plpgsql security definer set search_path = public as $$
declare pl public.players;
begin
  pl := private.auth(p_id, p_secret);
  if not pl.bot_done then
    update public.players set bot_done = true, games = games + 1,
      wins = wins + (case when p_won then 1 else 0 end),
      losses = losses + (case when p_won then 0 else 1 end)
     where id = p_id;
  end if;
  return private.profile_json(p_id);
end $$;

create or replace function public.get_leaderboard() returns json
language sql security definer set search_path = public as $$
  select coalesce(json_agg(t), '[]'::json) from (
    select name, elo, wins, losses, avatar, title, (games - (case when bot_done then 1 else 0 end)) as real
      from public.players
     where games > 0 order by elo desc, wins desc, created_at limit 50) t
$$;

create table if not exists public.relay(
  id bigint generated always as identity primary key,
  match_id uuid not null references public.matches(id) on delete cascade,
  sender smallint not null check (sender in (1,2)),
  msg text not null check (char_length(msg) <= 4000),
  created_at timestamptz not null default now()
);
create index if not exists relay_match_idx on public.relay(match_id, id);
alter table public.relay enable row level security;
revoke all on public.relay from anon, authenticated;

create or replace function public.relay_send(p_id uuid, p_secret text, p_match uuid, p_msg text) returns json
language plpgsql security definer set search_path = public as $$
declare m public.matches; who smallint; n int;
begin
  perform private.auth(p_id, p_secret);
  select * into m from public.matches where id = p_match and (p1 = p_id or p2 = p_id);
  if not found or m.created_at < now() - interval '2 hours' then raise exception 'match'; end if;
  if p_msg is null or char_length(p_msg) > 4000 then raise exception 'size'; end if;
  who := case when m.p1 = p_id then 1 else 2 end;
  select count(*) into n from public.relay where match_id = p_match and sender = who;
  if n >= 3000 then raise exception 'quota'; end if;
  insert into public.relay(match_id, sender, msg) values (p_match, who, p_msg);
  if random() < 0.02 then delete from public.relay where created_at < now() - interval '1 day'; end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.relay_poll(p_id uuid, p_secret text, p_match uuid, p_after bigint) returns json
language plpgsql security definer set search_path = public as $$
declare m public.matches; who smallint; r json;
begin
  perform private.auth(p_id, p_secret);
  select * into m from public.matches where id = p_match and (p1 = p_id or p2 = p_id);
  if not found then raise exception 'match'; end if;
  who := case when m.p1 = p_id then 1 else 2 end;
  select coalesce(json_agg(json_build_object('i', x.id, 'm', x.msg) order by x.id), '[]'::json) into r
    from (select id, msg from public.relay
           where match_id = p_match and sender <> who and id > coalesce(p_after, 0)
           order by id limit 100) x;
  return json_build_object('msgs', r);
end $$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.register_player(text), public.get_profile(uuid,text), public.set_profile(uuid,text,text,text,text,text[]),
  public.buy_item(uuid,text,text), public.queue_join(uuid,text), public.queue_poll(uuid,text), public.queue_leave(uuid,text),
  public.report_result(uuid,text,uuid,boolean,int,int), public.get_match_result(uuid,text,uuid), public.cancel_match(uuid,text,uuid),
  public.get_leaderboard(), public.report_bot(uuid,text,boolean),
  public.relay_send(uuid,text,uuid,text), public.relay_poll(uuid,text,uuid,bigint)
to anon, authenticated;
