-- Run in the existing Secret Santa Supabase project, not a new project.
-- Existing rooms, participant records and draw assignments are preserved.
begin;
alter table public.santa_players add column if not exists photo text;
alter table public.santa_players add column if not exists email text;
alter table public.santa_players add column if not exists email_sent_at timestamptz;
create unique index if not exists santa_room_email_unique on public.santa_players(room,lower(email)) where email is not null;
alter table public.santa_rooms add column if not exists moderator_key_hash text;
alter table public.santa_rooms add column if not exists max_players integer check(max_players is null or max_players>=2);
alter table public.santa_rooms add column if not exists registration_deadline timestamptz;
alter table public.santa_players add column if not exists wishlist_version bigint not null default 0;
alter table public.santa_players add column if not exists wishlist_updated_at timestamptz;
alter table public.santa_players add column if not exists notified_version bigint not null default 0;
alter table public.santa_players add column if not exists wishlist_notified_at timestamptz;
alter table public.santa_players add column if not exists login_uid uuid;
create unique index if not exists santa_room_login_unique on public.santa_players(room,coalesce(login_uid,uid));
create table if not exists public.santa_recovery(room uuid not null, player uuid not null, token_hash text not null, expires_at timestamptz not null, requested_at timestamptz not null default now(), primary key(room,player), foreign key(room,player) references public.santa_players(room,uid) on delete cascade);
alter table public.santa_recovery enable row level security;
revoke all on public.santa_recovery from public,anon,authenticated;
create table if not exists public.santa_recovery_limits(actor_id uuid primary key, window_start timestamptz not null, attempts integer not null);
alter table public.santa_recovery_limits enable row level security;
revoke all on public.santa_recovery_limits from public,anon,authenticated;
create or replace function public.santa_game(action text, payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare actor uuid:=auth.uid(); me uuid:=auth.uid(); r public.santa_rooms; p public.santa_players; ids uuid[]; n int; i int; pic text; secret text; mail text;
begin
if me is null then raise exception 'Sign in first'; end if;
if action in ('create','create_registration') then
 secret:=replace(gen_random_uuid()::text,'-','');
 insert into santa_rooms(code,host,title,budget,moderator_key_hash)
 values(upper(substr(replace(gen_random_uuid()::text,'-',''),1,10)),me,left(coalesce(nullif(trim(payload->>'title'),''),'Strategy Secret Santa'),100),left(coalesce(payload->>'budget','RM50'),50),encode(sha256(convert_to(secret,'UTF8')),'hex')) returning * into r;
 return jsonb_build_object('code',r.code,'moderator_key',secret,'registration_only',true);
end if;
select * into r from santa_rooms where code=upper(trim(payload->>'code')) for update;
if not found then raise exception 'Room not found'; end if;
select * into p from santa_players where room=r.id and coalesce(login_uid,uid)=actor;
if found then me:=p.uid; elsif exists(select 1 from santa_players where room=r.id and uid=actor) and actor<>r.host then raise exception 'This registration was recovered on another device'; end if;
if action='moderator_login' then
 secret:=trim(coalesce(payload->>'key',''));
 if r.moderator_key_hash is null or length(secret)<>32 or r.moderator_key_hash<>encode(sha256(convert_to(secret,'UTF8')),'hex') then raise exception 'Incorrect moderator access key'; end if;
 update santa_rooms set host=actor where id=r.id returning * into r;
elsif action in ('join','register') then
 if p.uid is null then
 if exists(select 1 from santa_players where room=r.id and uid=actor) then raise exception 'Recover your existing registration first'; end if;
 if r.phase<>'lobby' or (r.registration_deadline is not null and now()>=r.registration_deadline) then raise exception 'Registration is closed'; end if;
 if r.max_players is not null and (select count(*) from santa_players where room=r.id)>=r.max_players then raise exception 'Room is full'; end if;
 end if;
 if coalesce(length(trim(payload->>'name')),0)=0 then raise exception 'Enter your name'; end if;
 mail:=lower(trim(coalesce(payload->>'email',p.email,'')));
 if length(mail)>254 or mail !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' then raise exception 'Enter a valid email address'; end if;
 if p.uid is not null and r.phase<>'lobby' and (p.email is distinct from mail or p.name is distinct from left(trim(payload->>'name'),60)) then raise exception 'Name and email are locked after the draw'; end if;
 if payload ? 'photo' then
  pic:=nullif(payload->>'photo','');
  if pic is not null and (length(pic)>350000 or pic !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$') then raise exception 'Invalid or oversized photo'; end if;
 else pic:=p.photo; end if;
 insert into santa_players(room,uid,name,wish,photo,email) values(r.id,me,left(trim(payload->>'name'),60),left(coalesce(payload->>'wish',''),300),pic,mail)
 on conflict(room,uid) do update set name=excluded.name,wish=excluded.wish,photo=excluded.photo,email=excluded.email,
 wishlist_version=santa_players.wishlist_version+case when santa_players.wish is distinct from excluded.wish or santa_players.photo is distinct from excluded.photo then 1 else 0 end,
 wishlist_updated_at=case when santa_players.wish is distinct from excluded.wish or santa_players.photo is distinct from excluded.photo then now() else santa_players.wishlist_updated_at end;
elsif actor<>r.host and p.uid is null then raise exception 'Join this room first';
elsif action='settings' then
 if actor<>r.host or r.phase<>'lobby' then raise exception 'Moderator only; settings locked after draw'; end if;
 n:=nullif(payload->>'max_players','')::integer;
 if n is not null and (n<2 or n<(select count(*) from santa_players where room=r.id)) then raise exception 'Maximum must be at least two and not below current registrations'; end if;
 if coalesce(length(trim(payload->>'budget')),0)=0 then raise exception 'Enter gift budget'; end if;
 update santa_rooms set max_players=n,registration_deadline=nullif(payload->>'deadline','')::timestamptz,budget=left(trim(payload->>'budget'),50) where id=r.id returning * into r;
elsif action='remove_player' then
 if actor<>r.host or r.phase<>'lobby' then raise exception 'Only moderator can remove before draw'; end if;
 delete from santa_players where room=r.id and uid=(payload->>'uid')::uuid;
elsif action='draw' then
 if actor<>r.host or r.phase<>'lobby' then raise exception 'Only the moderator can draw once'; end if;
 if exists(select 1 from santa_players where room=r.id and email is null) then raise exception 'All participants must add their email before the draw'; end if;
 select array_agg(uid order by random()) into ids from santa_players where room=r.id;
 n:=coalesce(array_length(ids,1),0); if n<2 then raise exception 'At least two participants required'; end if;
 for i in 1..n loop update santa_players set recipient=ids[(i%n)+1] where room=r.id and uid=ids[i]; end loop;
 update santa_rooms set phase='drawn' where id=r.id returning * into r;
elsif action='mark_sent' then
 if actor<>r.host or r.phase not in ('drawn','revealed') then raise exception 'Moderator only'; end if;
 update santa_players set email_sent_at=coalesce(email_sent_at,now()) where room=r.id and uid=(payload->>'uid')::uuid and recipient is not null;
elsif action<>'state' then raise exception 'This action is no longer available';
end if;
select * into p from santa_players where room=r.id and coalesce(login_uid,uid)=actor;
return jsonb_build_object('code',r.code,'title',r.title,'budget',r.budget,'phase',r.phase,'host',actor=r.host,'joined',p.uid is not null,'registration_only',true,'moderator_tools',true,'wishlist_updates',true,'max_players',r.max_players,'deadline',r.registration_deadline,
'own',case when p.uid is not null then jsonb_build_object('name',p.name,'wish',p.wish,'photo',p.photo,'email',p.email,'updated_at',p.wishlist_updated_at) else null end,
'count',(select count(*) from santa_players where room=r.id),
'players',case when actor=r.host then coalesce((select jsonb_agg(jsonb_build_object('uid',a.uid,'name',a.name,'wish',a.wish,'photo',a.photo,'email',a.email,'sent_at',a.email_sent_at,'recipient',b.name,'recipient_wish',b.wish,'recipient_photo',b.photo,'wishlist_updated_at',a.wishlist_updated_at,'update_pending',a.email_sent_at is not null and a.notified_version<b.wishlist_version,'wishlist_notified_at',a.wishlist_notified_at) order by a.name) from santa_players a left join santa_players b on b.room=a.room and b.uid=a.recipient where a.room=r.id),'[]'::jsonb) else '[]'::jsonb end);
end $$;
revoke all on function public.santa_game(text,jsonb) from public,anon;
grant execute on function public.santa_game(text,jsonb) to authenticated;
-- Existing sent assignments are baselined at version zero on first upgrade.
-- These functions are callable only with the server-side service role.
create or replace function public.santa_email_jobs(room_code text, caller uuid, update_only boolean)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare r public.santa_rooms; result jsonb;
begin
 select * into r from santa_rooms where code=upper(trim(room_code));
 if not found then raise exception 'Room not found'; end if;
 if update_only then
  if not exists(select 1 from santa_players where room=r.id and coalesce(login_uid,uid)=caller) then raise exception 'Registration required'; end if;
 elsif r.host<>caller then raise exception 'Moderator required'; end if;
 if r.phase='lobby' then return '[]'::jsonb; end if;
 select coalesce(jsonb_agg(jsonb_build_object('uid',a.uid,'name',a.name,'email',a.email,'recipient',b.name,'recipient_wish',b.wish,'recipient_photo',b.photo,'version',b.wishlist_version,'is_update',a.email_sent_at is not null,'budget',r.budget,'title',r.title) order by a.uid),'[]'::jsonb)
 into result from santa_players a join santa_players b on b.room=a.room and b.uid=a.recipient
 where a.room=r.id and ((a.email_sent_at is null and not update_only) or (a.email_sent_at is not null and a.notified_version<b.wishlist_version))
 and (not update_only or coalesce(b.login_uid,b.uid)=caller);
 return result;
end $$;
revoke all on function public.santa_email_jobs(text,uuid,boolean) from public,anon,authenticated;
grant execute on function public.santa_email_jobs(text,uuid,boolean) to service_role;
create or replace function public.santa_email_ack(room_code text, giver uuid, revision bigint, was_update boolean)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 update santa_players a set email_sent_at=coalesce(a.email_sent_at,now()),notified_version=greatest(a.notified_version,revision),
 wishlist_notified_at=case when was_update and revision>a.notified_version then now() else a.wishlist_notified_at end
 from santa_rooms r where r.code=upper(trim(room_code)) and a.room=r.id and a.uid=giver and a.recipient is not null;
end $$;
revoke all on function public.santa_email_ack(text,uuid,bigint,boolean) from public,anon,authenticated;
grant execute on function public.santa_email_ack(text,uuid,bigint,boolean) to service_role;
create or replace function public.santa_recovery_request(room_code text, email_address text, caller uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare r public.santa_rooms; p public.santa_players; secret text; tries integer;
begin
 insert into santa_recovery_limits as l(actor_id,window_start,attempts) values(caller,now(),1)
 on conflict(actor_id) do update set attempts=case when l.window_start<now()-interval '1 hour' then 1 else l.attempts+1 end,window_start=case when l.window_start<now()-interval '1 hour' then now() else l.window_start end returning attempts into tries;
 if tries>5 then return null; end if;
 select * into r from santa_rooms where code=upper(trim(room_code)) for update;
 if not found then return null; end if;
 select * into p from santa_players where room=r.id and lower(email)=lower(trim(email_address));
 if not found then return null; end if;
 if exists(select 1 from santa_recovery where room=r.id and player=p.uid and requested_at>now()-interval '2 minutes') then return null; end if;
 secret:=replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-','');
 insert into santa_recovery(room,player,token_hash,expires_at,requested_at) values(r.id,p.uid,encode(sha256(convert_to(secret,'UTF8')),'hex'),now()+interval '15 minutes',now())
 on conflict(room,player) do update set token_hash=excluded.token_hash,expires_at=excluded.expires_at,requested_at=excluded.requested_at;
 return jsonb_build_object('email',p.email,'token',secret);
end $$;
revoke all on function public.santa_recovery_request(text,text,uuid) from public,anon,authenticated;
grant execute on function public.santa_recovery_request(text,text,uuid) to service_role;
create or replace function public.santa_recovery_claim(room_code text, recovery_token text)
returns boolean language plpgsql security definer set search_path=public,pg_temp as $$
declare r public.santa_rooms; rec public.santa_recovery; actor uuid:=auth.uid();
begin
 if actor is null or recovery_token is null or recovery_token !~ '^[a-f0-9]{64}$' then return false; end if;
 select * into r from santa_rooms where code=upper(trim(room_code)) for update;
 if not found then return false; end if;
 select * into rec from santa_recovery where room=r.id and token_hash=encode(sha256(convert_to(recovery_token,'UTF8')),'hex') and expires_at>now() for update;
 if not found then return false; end if;
 if exists(select 1 from santa_players where room=r.id and (uid=actor or coalesce(login_uid,uid)=actor) and uid<>rec.player) then raise exception 'Use a separate browser profile for this participant'; end if;
 update santa_players set login_uid=actor where room=r.id and uid=rec.player;
 delete from santa_recovery where room=r.id and player=rec.player;
 return true;
end $$;
revoke all on function public.santa_recovery_claim(text,text) from public,anon;
grant execute on function public.santa_recovery_claim(text,text) to authenticated;
commit;
