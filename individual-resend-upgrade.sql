-- Individual resend only. Run after email-recovery-upgrade.sql.
-- No changes to room phase, participant IDs or recipient assignments.
begin;
alter table public.santa_players add column if not exists assignment_resent_at timestamptz;
create or replace function public.santa_resend_job(room_code text, caller uuid, selected_giver uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare r public.santa_rooms; job jsonb;
begin
 select * into r from santa_rooms where code=upper(trim(room_code));
 if not found or caller is null or r.host<>caller then raise exception 'Moderator required'; end if;
 if r.phase not in ('drawn','revealed') then raise exception 'No existing assignment'; end if;
 select jsonb_build_object('uid',a.uid,'name',a.name,'email',a.email,'recipient',b.name,'recipient_wish',b.wish,'recipient_photo',b.photo,'version',b.wishlist_version,'is_update',false,'budget',r.budget,'title',r.title)
 into job from santa_players a join santa_players b on b.room=a.room and b.uid=a.recipient
 where a.room=r.id and a.uid=selected_giver and a.email is not null;
 if job is null then raise exception 'No existing assignment or email'; end if;
 return job;
end $$;
revoke all on function public.santa_resend_job(text,uuid,uuid) from public,anon,authenticated;
grant execute on function public.santa_resend_job(text,uuid,uuid) to service_role;
create or replace function public.santa_resend_ack(room_code text, giver uuid, revision bigint)
returns timestamptz language plpgsql security definer set search_path=public,pg_temp as $$
declare stamp timestamptz;
begin
 update santa_players a set email_sent_at=coalesce(a.email_sent_at,now()),assignment_resent_at=now(),notified_version=greatest(a.notified_version,revision)
 from santa_rooms r where r.code=upper(trim(room_code)) and a.room=r.id and a.uid=giver and a.recipient is not null
 returning a.assignment_resent_at into stamp;
 return stamp;
end $$;
revoke all on function public.santa_resend_ack(text,uuid,bigint) from public,anon,authenticated;
grant execute on function public.santa_resend_ack(text,uuid,bigint) to service_role;
create or replace function public.santa_resend_status(room_code text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare r public.santa_rooms;
begin
 select * into r from santa_rooms where code=upper(trim(room_code));
 if not found or auth.uid() is null or r.host<>auth.uid() then raise exception 'Moderator required'; end if;
 return coalesce((select jsonb_object_agg(uid::text,assignment_resent_at) from santa_players where room=r.id and assignment_resent_at is not null),'{}'::jsonb);
end $$;
revoke all on function public.santa_resend_status(text) from public,anon;
grant execute on function public.santa_resend_status(text) to authenticated;
commit;
