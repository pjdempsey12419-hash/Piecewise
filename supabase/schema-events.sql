-- Piecewise  -  limited-time events (run after schema-fair-play.sql)
--
-- An event is a window of time with its own board: only questions answered
-- correctly INSIDE the window count, through the same bump_score (with all its
-- fair-play limits). The normal Ranks board is untouched.
--
-- To run another event later, insert a new row into public.events.
-- Safe to run again.

create table if not exists public.events (
  id         text primary key,
  title      text not null,
  prize      text,
  starts_at  timestamptz not null,
  ends_at    timestamptz not null
);
alter table public.events enable row level security;
drop policy if exists "signed in reads events" on public.events;
create policy "signed in reads events" on public.events
  for select to authenticated using (true);
revoke insert, update, delete on public.events from anon, authenticated;

create table if not exists public.event_scores (
  event_id    text not null references public.events on delete cascade,
  user_id     uuid not null references auth.users on delete cascade,
  correct     integer not null default 0,
  answered    integer not null default 0,
  updated_at  timestamptz not null default now(),
  primary key (event_id, user_id)
);
alter table public.event_scores enable row level security;   -- no client policies: read through the view
revoke insert, update, delete on public.event_scores from anon, authenticated;

-- The first event: most questions right, from now until the end of Saturday Dec 5 (Eastern).
insert into public.events (id, title, prize, starts_at, ends_at)
values ('most-right-2026-12', 'Most Questions Right', '$20', now(),
        timestamptz '2026-12-05 23:59:59 America/New_York')
on conflict (id) do update set title = excluded.title, prize = excluded.prize, ends_at = excluded.ends_at;


-- bump_score: same fair-play rules as before, plus the running event tally.
create or replace function public.bump_score(
  p_exam text, p_correct integer, p_answered integer, p_run integer
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me  uuid    := auth.uid();
  a   integer := least(greatest(coalesce(p_answered, 0), 0), 1);
  c   integer := least(greatest(coalesce(p_correct, 0), 0), a);
  run integer := greatest(coalesce(p_run, 0), 0);
begin
  if me is null then raise exception 'not signed in'; end if;
  if a = 0 or p_exam is null or p_exam not in ('SAT', 'ACT', 'GMAT', 'LSAT', 'MCAT') then return; end if;
  perform pg_advisory_xact_lock(hashtext('bump_score:' || me::text));
  if exists (select 1 from public.scores
              where user_id = me and last_answer_at > now() - interval '700 milliseconds') then
    return;
  end if;
  if (select coalesce(sum(answered), 0) from public.score_days
       where user_id = me and day = current_date) >= 1500 then
    return;
  end if;

  insert into public.scores (user_id, exam, correct, answered, best_run, updated_at, last_answer_at)
  values (me, p_exam, c, a, least(run, c), now(), now())
  on conflict (user_id, exam) do update
    set correct        = public.scores.correct  + c,
        answered       = public.scores.answered + a,
        best_run       = greatest(public.scores.best_run, least(run, public.scores.correct + c)),
        updated_at     = now(),
        last_answer_at = now();

  insert into public.score_days (user_id, day, exam, correct, answered)
  values (me, current_date, p_exam, c, a)
  on conflict (user_id, day, exam) do update
    set correct  = public.score_days.correct  + c,
        answered = public.score_days.answered + a;

  insert into public.event_scores (event_id, user_id, correct, answered, updated_at)
  select e.id, me, c, a, now()
    from public.events e
   where now() >= e.starts_at and now() <= e.ends_at
  on conflict (event_id, user_id) do update
    set correct    = public.event_scores.correct  + excluded.correct,
        answered   = public.event_scores.answered + excluded.answered,
        updated_at = case when excluded.correct > 0 then now() else public.event_scores.updated_at end;
end;
$$;


-- The event board everyone sees. Admins and test accounts are not eligible.
-- Ties: fewer questions answered wins (better accuracy), then whoever got there first.
create or replace view public.event_leaderboard
with (security_invoker = false)
as
select
  e.id                                   as event_id,
  rank() over (partition by e.id
               order by s.correct desc, s.answered asc, s.updated_at asc) as place,
  p.username,
  s.correct,
  s.answered,
  e.ends_at
from public.event_scores s
join public.events   e on e.id = s.event_id
join public.profiles p on p.id = s.user_id
where s.correct > 0
  and not p.is_admin
  and p.username not ilike 'claude\_%'
  and (auth.uid() is not null or current_user in ('postgres', 'service_role'));

revoke all on public.event_leaderboard from anon;
grant select on public.event_leaderboard to authenticated;
