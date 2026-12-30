-- Undo supabase/drivers.sql: puts login, kv_list, kv_set and auth_role back exactly as they were on 30 Dec 2026
-- and removes the functions behind the tab "Shoferët". Publish the app version from before first.
-- Nothing is deleted: driver numbers, keys and the separate lists ("2026-12-30@3") stay in the tables, and
-- earlier app versions ignore those lists. Keys removed in the app stay switched off.

CREATE OR REPLACE FUNCTION public.login(lic text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  return jsonb_build_object('ok', true, 'role', r);
end $function$;

CREATE OR REPLACE FUNCTION public.kv_list(lic text, coll text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  return jsonb_build_object('ok', true, 'rows', coalesce(
    (select jsonb_agg(jsonb_build_object('id', k.id, 'data', k.data))
     from kv k where k.collection = coll), '[]'::jsonb));
end $function$;

drop function if exists public.kv_set(text, text, text, jsonb, jsonb);
CREATE OR REPLACE FUNCTION public.kv_set(lic text, coll text, kid text, d jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  if r not in ('admin', 'manager') and coll <> 'days' then
    return jsonb_build_object('ok', false, 'err', 'perm');
  end if;
  insert into kv(collection, id, data, updated_at) values (coll, kid, d, now())
  on conflict (collection, id)
  do update set data = excluded.data, updated_at = now();
  return jsonb_build_object('ok', true);
end $function$;

CREATE OR REPLACE FUNCTION public.auth_role(lic text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_ip text := client_ip(); a auth_attempts; r text; n int;
begin
  select * into a from auth_attempts where ip = v_ip;
  if a.locked_until is not null and a.locked_until > now() then
    return 'locked';
  end if;
  select l.role into r from licenses l
    where lower(l.code) = lower(trim(lic)) and l.active limit 1;
  if r is not null then
    update auth_attempts set fails = 0, locked_until = null where ip = v_ip;
    return r;
  end if;
  if a.locked_until is not null and a.locked_until <= now() then
    n := 1;
  elsif a.last_fail is not null and a.last_fail < now() - interval '1 day' then
    n := 1;
  else
    n := coalesce(a.fails, 0) + 1;
  end if;
  insert into auth_attempts(ip, fails, last_fail, locked_until)
  values (v_ip, n, now(), case when n >= 3 then now() + interval '1 hour' end)
  on conflict (ip) do update set
    fails = excluded.fails,
    last_fail = excluded.last_fail,
    locked_until = excluded.locked_until;
  return null;
end $function$;
grant execute on function public.kv_set(text, text, text, jsonb) to anon, authenticated, service_role;

drop function if exists public.lic_list(text);
drop function if exists public.lic_set(text, text, text, text);
drop function if exists public.lic_del(text, text);
drop function if exists public.auth_list(text);
