-- Piecewise  -  admin views
--
-- Run this last, after schema.sql and schema-compete.sql. Safe to run again.
--
-- Two read-only views that answer "who is using this and what are they doing",
-- named admin_users and admin_activity so the walkthrough that refers to them
-- works. They are views, not tables, so they hold nothing themselves: each one
-- reads the tables that already exist.
--
-- Both are security_invoker, which means the row-level security on the
-- underlying tables still applies. An ordinary person sees only their own row.
-- An admin sees everyone, because is_admin() is written into those policies.
-- Nothing here lets anyone make themselves an admin; that is still one line
-- run by hand at the bottom of schema.sql.


-- ============================================================ who

create or replace view public.admin_users
with (security_invoker = true)
as
select
  p.username,
  p.is_admin,
  p.created_at::date                        as joined,
  count(distinct u.day)                     as days_used,
  coalesce(sum(u.seconds), 0) / 60          as minutes,
  coalesce(sum(u.cards), 0)                 as cards,
  coalesce(sum(u.opens), 0)                 as opens,
  max(u.day)                                as last_active
from public.profiles p
left join public.usage_daily u on u.user_id = p.id
group by p.id, p.username, p.is_admin, p.created_at
order by max(u.day) desc nulls last;


-- ============================================================ what
--
-- user_events is created by the tracking build rather than by schema.sql, so
-- everything below is skipped rather than failing if it is not there yet.

do $$
begin
  if to_regclass('public.user_events') is null then
    raise notice 'user_events does not exist yet - skipping admin_activity';
    return;
  end if;

  -- An admin needs to read everyone's events, not just their own. Added here
  -- rather than assumed, since the table was not created by this folder.
  execute 'alter table public.user_events enable row level security';
  execute 'drop policy if exists "read own events or admin" on public.user_events';
  execute $p$
    create policy "read own events or admin" on public.user_events
      for select using (auth.uid() = user_id or public.is_admin())
  $p$;
  execute 'drop policy if exists "insert own events" on public.user_events';
  execute $p$
    create policy "insert own events" on public.user_events
      for insert with check (auth.uid() = user_id)
  $p$;

  execute $v$
    create or replace view public.admin_activity
    with (security_invoker = true)
    as
    select
      p.username,
      e.event,
      e.detail,
      e.created_at
    from public.user_events e
    join public.profiles p on p.id = e.user_id
  $v$;
end
$$;


-- ============================================================ is it all there?
--
-- Run this on its own to see every table and view the app expects. Anything
-- missing is a file in this folder that has not been run yet.
--
--   select table_name, table_type
--   from information_schema.tables
--   where table_schema = 'public'
--   order by table_type, table_name;
--
-- The full set, once all three files have run:
--   tables  challenge_results, challenges, profiles, score_days, scores,
--           usage_daily, user_events
--   views   admin_activity, admin_users, leaderboard, usage_summary
