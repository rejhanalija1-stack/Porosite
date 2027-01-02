-- Login lock: three wrong keys lock the connection they came from for an hour (see auth_role in drivers.sql).
-- This changes how the database recognises "the connection", because the old way could be tricked.
--
-- Before, it took the FIRST address in the x-forwarded-for header. That one is written by the sender, so a
-- program could make up a new address for every try and never reach three. Now it takes the address that
-- Cloudflare (the network in front of Supabase) records itself: the sender cannot change it, and a request
-- that tries to is refused. Checked on 2 Jan 2027 with real requests.
--
-- Nothing else changes: same keys, same app, same rule of three tries. Undo: see the end of this file.
create or replace function public.client_ip()
 returns text
 language sql
 stable
 set search_path to 'public'
as $function$
  with h as (
    select nullif(current_setting('request.headers', true), '')::json as j
  ), a as (
    -- Without Cloudflare's header: the LAST address in the list, which the network adds itself.
    select trim(coalesce(nullif(j ->> 'cf-connecting-ip', ''), split_part(j ->> 'x-forwarded-for', ',', -1))) as ip from h
  )
  select coalesce(nullif(
    case when pg_input_is_valid(ip, 'inet') then
      -- One IPv6 connection owns a huge range of addresses, so the whole range counts as one connection.
      case when family(ip::inet) = 6 then network(set_masklen(ip::inet, 48))::text else host(ip::inet) end
    else ip end, ''), 'unknown')
  from a;
$function$;

-- ---------------------------------------------------------------------------------------------
-- UNDO: the function as it was before.
-- create or replace function public.client_ip()
--  returns text
--  language sql
--  stable
-- as $function$
--   select coalesce(nullif(trim(split_part(coalesce(
--     (nullif(current_setting('request.headers', true), '')::json ->> 'x-forwarded-for'), ''), ',', 1)), ''), 'unknown');
-- $function$;
