-- Drivers: every driver has their own license key and their own list of stops for each day.
-- Run once in Supabase (SQL Editor), before publishing the app version that uses it. App versions from
-- before keep working with it.
--
-- How lists are stored: the lists stay in table "kv", collection "days", one row per driver and day.
--   2026-12-30      the list of driver 0: every list made before drivers had their own
--   2026-12-30@3    the list of driver 3 for that day
-- The number is licenses.driver_no. It never changes, also when the driver's name or key does.
--
-- What this file changes:
--   * licenses gets the column driver_no, and the existing keys get general names (step 1)
--   * login, kv_list and kv_set: a driver key only sees and writes its own lists (steps 2 and 3)
--   * kv_set: two phones can no longer overwrite each other's changes, also on a shared list (step 3)
--   * auth_role: a key that was switched off no longer counts as a wrong guess (step 2)
--   * three new functions for the admin's tab "Shoferët" (step 4)
-- No place, day or key is deleted or changed. A removed driver or replaced key is only switched off
-- (active = false), so a mistake can be undone. Undo: see the end of this file.

-- ---------------------------------------------------------------------------------------------
-- STEP 1. A fixed number for every driver. The existing driver key becomes driver 0, so all lists so far
-- stay visible under it.
alter table public.licenses add column if not exists driver_no integer;

with nxt as (select coalesce(max(driver_no) + 1, 0) as base from public.licenses),
     x as (select code, row_number() over (order by created_at, code) - 1 as n
           from public.licenses where role = 'driver' and active and driver_no is null)
update public.licenses l set driver_no = nxt.base + x.n from nxt, x where l.code = x.code;

create unique index if not exists licenses_driver_no_key on public.licenses (driver_no);

-- New drivers get the next free number by themselves, also when a row is added by hand in Supabase.
create or replace function public.licenses_number()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if new.role = 'driver' and new.active and new.driver_no is null then
    select coalesce(max(l.driver_no) + 1, 0) into new.driver_no from licenses l;
  end if;
  return new;
end $function$;
revoke all on function public.licenses_number() from public, anon, authenticated;

drop trigger if exists licenses_number on public.licenses;
create trigger licenses_number before insert or update on public.licenses
  for each row execute function public.licenses_number();

-- General names, to be corrected in the app.
update public.licenses set name = 'Shofer 1' where role = 'driver' and driver_no = 0 and coalesce(trim(name), '') in ('', 'Shoferët');
update public.licenses set name = 'Depo' where role = 'manager' and active and coalesce(trim(name), '') in ('', 'Admin');
update public.licenses set name = 'Administratori' where role = 'admin' and active and coalesce(trim(name), '') = '';

-- ---------------------------------------------------------------------------------------------
-- STEP 2. Checking a key.
-- auth_role: same as before, plus the block marked NEW. Three wrong keys lock the whole internet
-- connection for an hour. A phone whose key was just changed keeps sending the old one for a moment, so
-- without this a few phones on the office Wi-Fi would lock everybody there out, the admin included.
create or replace function public.auth_role(lic text)
 returns text
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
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
  -- NEW: an old key that was switched off is refused, but it is not a guess.
  if exists (select 1 from licenses l where lower(l.code) = lower(trim(lic))) then
    return null;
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

-- Whose list a driver key may use: the part after "@" in the row id ('' for driver 0). Internal.
create or replace function public.auth_list(lic text)
 returns text
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select case when l.driver_no = 0 then '' else l.driver_no::text end
  from licenses l where lower(l.code) = lower(trim(lic)) and l.active limit 1;
$function$;
revoke all on function public.auth_list(text) from public, anon, authenticated;

-- login: also returns the name, the driver number, and v = 2: this database understands "base" (step 3).
create or replace function public.login(lic text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  return (select jsonb_build_object('ok', true, 'role', r, 'name', l.name, 'no', l.driver_no, 'v', 2)
          from licenses l where lower(l.code) = lower(trim(lic)) and l.active limit 1);
end $function$;

-- ---------------------------------------------------------------------------------------------
-- STEP 3. Reading and saving: same as before for admin and manager keys. A driver key only gets, and can
-- only save, the lists of that driver. Places are still read by everybody.
create or replace function public.kv_list(lic text, coll text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r text; mine text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  if r not in ('admin', 'manager') and coll = 'days' then
    mine := auth_list(lic);
    return jsonb_build_object('ok', true, 'rows', coalesce(
      (select jsonb_agg(jsonb_build_object('id', k.id, 'data', k.data))
       from kv k where k.collection = coll and split_part(k.id, '@', 2) = mine), '[]'::jsonb));
  end if;
  return jsonb_build_object('ok', true, 'rows', coalesce(
    (select jsonb_agg(jsonb_build_object('id', k.id, 'data', k.data))
     from kv k where k.collection = coll), '[]'::jsonb));
end $function$;

-- New in kv_set: "base", the version of the row the phone has seen ({} = it does not exist yet). With it, the
-- row is only saved if it still is that version. Otherwise somebody else saved in between: the phone gets
-- 'stale', reads again, adds its own change and repeats. Without "base" (app versions from before) saving
-- works as until now.
drop function if exists public.kv_set(text, text, text, jsonb);
create or replace function public.kv_set(lic text, coll text, kid text, d jsonb, base jsonb default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r text; cur jsonb;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  if r not in ('admin', 'manager') and (coll <> 'days'
      or kid !~ '^\d{4}-\d{2}-\d{2}(@[1-9]\d*)?$'
      or split_part(kid, '@', 2) is distinct from auth_list(lic)) then
    return jsonb_build_object('ok', false, 'err', 'perm');
  end if;
  if base is not null then
    perform pg_advisory_xact_lock(hashtext(coll || '/' || kid));
    select k.data into cur from kv k where k.collection = coll and k.id = kid for update;
    if coalesce(cur, '{}'::jsonb) <> base then
      return jsonb_build_object('ok', false, 'err', 'stale');
    end if;
  end if;
  insert into kv(collection, id, data, updated_at) values (coll, kid, d, now())
  on conflict (collection, id)
  do update set data = excluded.data, updated_at = now();
  return jsonb_build_object('ok', true);
end $function$;
grant execute on function public.kv_set(text, text, text, jsonb, jsonb) to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------------------------
-- STEP 4. The tab "Shoferët".
-- lic_list: the admin gets every key in use, plus the names of removed drivers (for their old lists).
-- A manager only gets the drivers' names and numbers, never a key. Drivers get nothing.
create or replace function public.lic_list(lic text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  if r not in ('admin', 'manager') then return jsonb_build_object('ok', false, 'err', 'perm'); end if;
  return jsonb_build_object('ok', true, 'rows', coalesce(
    (select jsonb_agg(
       jsonb_build_object('name', l.name, 'role', l.role, 'no', l.driver_no, 'active', l.active is true)
       || case when r = 'admin' and l.active then jsonb_build_object('code', l.code) else '{}'::jsonb end
       order by l.driver_no nulls last, l.code)
     from licenses l
     where (l.role = 'driver' and l.driver_no is not null) or (r = 'admin' and l.active)), '[]'::jsonb));
end $function$;

-- lic_set: add a driver (old_code is null), or change the name and/or key of any key in use. Roles cannot
-- be changed here, and nothing here can remove the admin key.
-- Errors: 'name', 'code' (not valid), 'taken' (key in use), 'gone' (changed or removed meanwhile).
create or replace function public.lic_set(lic text, old_code text, new_code text, new_name text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  r text;
  cur licenses;
  c text := trim(coalesce(new_code, ''));
  n text := trim(coalesce(new_name, ''));
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  if r <> 'admin' then return jsonb_build_object('ok', false, 'err', 'perm'); end if;

  if n = '' or length(n) > 60 then return jsonb_build_object('ok', false, 'err', 'name'); end if;
  if c !~ '^[A-Za-z0-9-]{6,40}$' then return jsonb_build_object('ok', false, 'err', 'code'); end if;

  -- One change at a time, so two admins can never end up giving out the same key. Logins are not blocked.
  lock table licenses in share row exclusive mode;

  if old_code is not null then
    select * into cur from licenses l where l.code = old_code and l.active;
    if not found then return jsonb_build_object('ok', false, 'err', 'gone'); end if;
  else
    -- The key of a removed driver: that driver comes back, together with their lists.
    update licenses l set active = true, name = n
      where lower(l.code) = lower(c) and l.role = 'driver' and l.active is not true and l.driver_no is not null;
    if found then return jsonb_build_object('ok', true); end if;
  end if;

  -- The key must be free (capital and small letters are the same key). Only a driver's replaced key may
  -- be used again; its switched-off row then makes room.
  if exists (select 1 from licenses l
             where lower(l.code) = lower(c) and l.code is distinct from old_code
               and (l.active or l.role <> 'driver' or l.driver_no is not null)) then
    return jsonb_build_object('ok', false, 'err', 'taken');
  end if;
  delete from licenses l where lower(l.code) = lower(c) and l.code is distinct from old_code;

  if old_code is null then
    insert into licenses (code, name, active, role) values (c, n, true, 'driver');
  else
    update licenses l set code = c, name = n where l.code = old_code;
    if lower(c) <> lower(old_code) then
      insert into licenses (code, name, active, created_at, role)
      values (cur.code, cur.name, false, cur.created_at, cur.role);
    end if;
  end if;
  return jsonb_build_object('ok', true);
end $function$;

-- lic_del: remove a driver. The key stops working at once; the driver's lists stay.
create or replace function public.lic_del(lic text, old_code text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r text;
begin
  r := auth_role(lic);
  if r = 'locked' then return jsonb_build_object('ok', false, 'err', 'locked'); end if;
  if r is null then return jsonb_build_object('ok', false, 'err', 'license'); end if;
  if r <> 'admin' then return jsonb_build_object('ok', false, 'err', 'perm'); end if;
  update licenses l set active = false where l.code = old_code and l.role = 'driver' and l.active;
  if not found then return jsonb_build_object('ok', false, 'err', 'gone'); end if;
  return jsonb_build_object('ok', true);
end $function$;

-- Only the app's public role may call these (each one checks the key itself).
revoke all on function public.lic_list(text), public.lic_set(text, text, text, text), public.lic_del(text, text)
  from public, authenticated;
grant execute on function public.lic_list(text), public.lic_set(text, text, text, text), public.lic_del(text, text)
  to anon;

-- ---------------------------------------------------------------------------------------------
-- UNDO
--   Bring a removed driver back: add a driver with the same key in the app, or set active = true on the
--   row in Table Editor -> licenses.
--   Go back to one shared list for everybody: publish the app version from before, then run drivers-undo.sql.
