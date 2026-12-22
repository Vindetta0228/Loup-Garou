-- LA NUIT v2: secure-by-token RPC prototype. Run in Supabase SQL Editor.
create extension if not exists pgcrypto;
drop table if exists public.ln_events cascade;
drop table if exists public.ln_votes cascade;
drop table if exists public.ln_actions cascade;
drop table if exists public.ln_players cascade;
drop table if exists public.ln_games cascade;

create table public.ln_games(
 id uuid primary key default gen_random_uuid(), code text unique not null,
 status text not null default 'lobby', phase text not null default 'lobby',
 round_no int not null default 0, host_hash text not null, settings jsonb not null default '{}',
 created_at timestamptz default now()
);
create table public.ln_players(
 id uuid primary key default gen_random_uuid(), game_id uuid references public.ln_games on delete cascade,
 token_hash text not null, nickname text not null, is_host boolean default false,
 role text, alive boolean default true, heal_left boolean default true, poison_left boolean default true,
 joined_at timestamptz default now(), unique(game_id,token_hash)
);
create table public.ln_actions(
 game_id uuid references public.ln_games on delete cascade, round_no int, player_id uuid references public.ln_players on delete cascade,
 action text, target_id uuid references public.ln_players on delete set null,
 primary key(game_id,round_no,player_id,action)
);
create table public.ln_votes(
 game_id uuid references public.ln_games on delete cascade, round_no int, voter_id uuid references public.ln_players on delete cascade,
 target_id uuid references public.ln_players on delete set null, primary key(game_id,round_no,voter_id)
);
create table public.ln_events(
 id bigint generated always as identity primary key, game_id uuid references public.ln_games on delete cascade,
 message text not null, created_at timestamptz default now()
);
alter table public.ln_games enable row level security;
alter table public.ln_players enable row level security;
alter table public.ln_actions enable row level security;
alter table public.ln_votes enable row level security;
alter table public.ln_events enable row level security;
revoke all on all tables in schema public from anon, authenticated;
grant usage on schema public to anon,authenticated;

create or replace function public.ln_me(c text,t text) returns public.ln_players
language plpgsql security definer set search_path=public as $$
declare p ln_players;
begin
 select pl.* into p from ln_players pl join ln_games g on g.id=pl.game_id
 where g.code=upper(c) and pl.token_hash=encode(digest(t,'sha256'),'hex');
 if not found then raise exception 'Invalid room code or player session'; end if;
 return p;
end $$;

create or replace function public.ln_create(n text,t text,mx int,mins int,rs text[])
returns jsonb language plpgsql security definer set search_path=public as $$
declare c text; g ln_games; p ln_players;
begin
 if length(trim(n)) not between 1 and 18 then raise exception 'Nickname must be 1–18 characters'; end if;
 if mx not between 5 and 20 then raise exception 'Choose 5–20 players'; end if;
 c:=upper(substr(encode(gen_random_bytes(5),'hex'),1,6));
 insert into ln_games(code,host_hash,settings) values(c,encode(digest(t,'sha256'),'hex'),
 jsonb_build_object('max_players',mx,'discussion_minutes',mins,'roles',to_jsonb(coalesce(rs,array[]::text[])),'winner',null)) returning * into g;
 insert into ln_players(game_id,token_hash,nickname,is_host) values(g.id,encode(digest(t,'sha256'),'hex'),trim(n),true) returning * into p;
 return jsonb_build_object('code',c,'player_id',p.id);
end $$;

create or replace function public.ln_join(c text,n text,t text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare g ln_games; p ln_players; cnt int;
begin
 select * into g from ln_games where code=upper(c) and status='lobby';
 if not found then raise exception 'Room not found or already started'; end if;
 if length(trim(n)) not between 1 and 18 then raise exception 'Nickname must be 1–18 characters'; end if;
 select count(*) into cnt from ln_players where game_id=g.id;
 if cnt >= (g.settings->>'max_players')::int then raise exception 'Room is full'; end if;
 if exists(select 1 from ln_players where game_id=g.id and lower(nickname)=lower(trim(n))) then raise exception 'Nickname already used'; end if;
 insert into ln_players(game_id,token_hash,nickname) values(g.id,encode(digest(t,'sha256'),'hex'),trim(n)) returning * into p;
 return jsonb_build_object('code',g.code,'player_id',p.id);
end $$;

create or replace function public.ln_state(c text,t text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p ln_players; g ln_games; ppl jsonb; acts jsonb; ev jsonb; wolfnames jsonb;
begin
 p:=ln_me(c,t); select * into g from ln_games where id=p.game_id;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',nickname,'alive',alive,'host',is_host) order by joined_at),'[]') into ppl from ln_players where game_id=g.id;
 select coalesce(jsonb_agg(jsonb_build_object('action',action,'target',target_id)),'[]') into acts from ln_actions where game_id=g.id and round_no=g.round_no and player_id=p.id;
 select coalesce(jsonb_agg(message order by id desc),'[]') into ev from (select id,message from ln_events where game_id=g.id order by id desc limit 10) q;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',nickname)),'[]') into wolfnames from ln_players where game_id=g.id and role='werewolf' and alive and p.role in ('werewolf','little_girl');
 return jsonb_build_object('code',g.code,'status',g.status,'phase',g.phase,'round',g.round_no,'settings',g.settings,
 'players',ppl,'me',jsonb_build_object('id',p.id,'name',p.nickname,'host',p.is_host,'alive',p.alive,'role',p.role,'heal',p.heal_left,'poison',p.poison_left),
 'my_actions',acts,'wolves',wolfnames,'events',ev);
end $$;

create or replace function public.ln_start(c text,t text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p ln_players; g ln_games; n int; deck text[]; selected text[]; wolves int; i int; j int; tmp text; pid uuid;
begin
 p:=ln_me(c,t); select * into g from ln_games where id=p.game_id;
 if not p.is_host then raise exception 'Only host can start'; end if;
 if g.status<>'lobby' then raise exception 'Already started'; end if;
 select count(*) into n from ln_players where game_id=g.id;
 if n<5 then raise exception 'At least five players are needed'; end if;
 selected:=array(select jsonb_array_elements_text(g.settings->'roles'));
 wolves:=greatest(1,ceil(n::numeric/4)::int);
 deck:=array_fill('villager'::text,array[n]);
 for i in 1..wolves loop deck[i]:='werewolf'; end loop;
 foreach tmp in array array['seer','witch','hunter','cupid','guardian','little_girl','thief','elder'] loop
   if tmp=any(selected) and array_position(deck,'villager') is not null then deck[array_position(deck,'villager')]:=tmp; end if;
 end loop;
 for i in reverse n..2 loop j:=1+floor(random()*i)::int; tmp:=deck[i]; deck[i]:=deck[j]; deck[j]:=tmp; end loop;
 i:=0;
 for pid in select id from ln_players where game_id=g.id order by joined_at loop
   i:=i+1; update ln_players set role=deck[i] where id=pid;
 end loop;
 update ln_games set status='playing',phase='night',round_no=1 where id=g.id;
 insert into ln_events(game_id,message) values(g.id,'The village falls asleep.');
 return jsonb_build_object('ok',true);
end $$;

create or replace function public.ln_action(c text,t text,a text,target uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p ln_players; g ln_games; tp ln_players; valid boolean:=false;
begin
 p:=ln_me(c,t); select * into g from ln_games where id=p.game_id;
 if g.phase<>'night' or not p.alive then raise exception 'Night action unavailable'; end if;
 if target is not null then select * into tp from ln_players where id=target and game_id=g.id and alive; if not found or target=p.id then raise exception 'Invalid target'; end if; end if;
 valid:=(p.role='werewolf' and a='wolf') or (p.role='seer' and a='inspect') or (p.role='guardian' and a='protect') or
 (p.role='witch' and a in ('heal','poison')) or (p.role='cupid' and a='love');
 if not valid then raise exception 'This action is not available to your role'; end if;
 if a='heal' and not p.heal_left then raise exception 'Healing potion already used'; end if;
 if a='poison' and not p.poison_left then raise exception 'Poison potion already used'; end if;
 insert into ln_actions(game_id,round_no,player_id,action,target_id)
 values(g.id,case when a='love' then 0 else g.round_no end,p.id,a,target)
 on conflict(game_id,round_no,player_id,action) do update set target_id=excluded.target_id;
 if a='heal' then update ln_players set heal_left=false where id=p.id; end if;
 if a='poison' then update ln_players set poison_left=false where id=p.id; end if;
 return jsonb_build_object('ok',true);
end $$;

create or replace function public.ln_vote(c text,t text,target uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p ln_players; g ln_games;
begin
 p:=ln_me(c,t); select * into g from ln_games where id=p.game_id;
 if g.phase<>'vote' or not p.alive then raise exception 'Voting unavailable'; end if;
 if not exists(select 1 from ln_players where id=target and game_id=g.id and alive and id<>p.id) then raise exception 'Invalid target'; end if;
 insert into ln_votes(game_id,round_no,voter_id,target_id) values(g.id,g.round_no,p.id,target)
 on conflict(game_id,round_no,voter_id) do update set target_id=excluded.target_id;
 return jsonb_build_object('ok',true);
end $$;

create or replace function public.ln_advance(c text,t text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p ln_players; g ln_games; victim uuid; protect_id uuid; heal_id uuid; poison_id uuid; lovers uuid[]; msg text; evil int; good int; maxv int;
begin
 p:=ln_me(c,t); select * into g from ln_games where id=p.game_id;
 if not p.is_host then raise exception 'Only host can advance phases'; end if;
 if g.phase='night' then
   select target_id into victim from ln_actions where game_id=g.id and round_no=g.round_no and action='wolf' group by target_id order by count(*) desc limit 1;
   select target_id into protect_id from ln_actions where game_id=g.id and round_no=g.round_no and action='protect' limit 1;
   select target_id into heal_id from ln_actions where game_id=g.id and round_no=g.round_no and action='heal' limit 1;
   select target_id into poison_id from ln_actions where game_id=g.id and round_no=g.round_no and action='poison' limit 1;
   if victim is not null and (protect_id is null or victim<>protect_id) and (heal_id is null or victim<>heal_id) then update ln_players set alive=false where id=victim; end if;
   if poison_id is not null then update ln_players set alive=false where id=poison_id; end if;
   select array_agg(target_id) into lovers from ln_actions where game_id=g.id and round_no=0 and action='love';
   if array_length(lovers,1)=2 and (exists(select 1 from ln_players where id=lovers[1] and not alive) or exists(select 1 from ln_players where id=lovers[2] and not alive)) then
     update ln_players set alive=false where id=any(lovers);
   end if;
   insert into ln_events(game_id,message) values(g.id,'Night actions resolved. The village wakes up.');
   update ln_games set phase='day' where id=g.id;
 elsif g.phase='day' then update ln_games set phase='vote' where id=g.id;
 elsif g.phase='vote' then
   select target_id,count(*) into victim,maxv from ln_votes where game_id=g.id and round_no=g.round_no group by target_id order by count(*) desc limit 1;
   if victim is not null and maxv > (select coalesce(max(vote_count),0) from
      (select count(*) as vote_count from ln_votes where game_id=g.id and round_no=g.round_no group by target_id having target_id<>victim) q) then
      update ln_players set alive=false where id=victim;
   else victim:=null;
   end if;
   insert into ln_events(game_id,message) values(g.id,case when victim is null then 'The vote ended in a tie.' else 'The village has voted. An elimination has taken place.' end);
   update ln_games set phase='night',round_no=round_no+1 where id=g.id;
 end if;
 select count(*) into evil from ln_players where game_id=g.id and alive and role='werewolf';
 select count(*) into good from ln_players where game_id=g.id and alive and role<>'werewolf';
 if evil=0 then update ln_games set status='finished',phase='finished',settings=jsonb_set(settings,'{winner}','"village"') where id=g.id;
 elsif evil>=good then update ln_games set status='finished',phase='finished',settings=jsonb_set(settings,'{winner}','"werewolves"') where id=g.id; end if;
 return jsonb_build_object('ok',true);
end $$;

create or replace function public.ln_leave(c text,t text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p ln_players; g ln_games;
begin p:=ln_me(c,t); select * into g from ln_games where id=p.game_id;
 if g.status='lobby' then delete from ln_players where id=p.id; else update ln_players set alive=false where id=p.id; end if;
 return jsonb_build_object('ok',true); end $$;

grant execute on function public.ln_create(text,text,int,int,text[]) to anon,authenticated;
grant execute on function public.ln_join(text,text,text) to anon,authenticated;
grant execute on function public.ln_state(text,text) to anon,authenticated;
grant execute on function public.ln_start(text,text) to anon,authenticated;
grant execute on function public.ln_action(text,text,text,uuid) to anon,authenticated;
grant execute on function public.ln_vote(text,text,uuid) to anon,authenticated;
grant execute on function public.ln_advance(text,text) to anon,authenticated;
grant execute on function public.ln_leave(text,text) to anon,authenticated;
