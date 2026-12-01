-- Piecewise  -  an accuracy floor on the event board
--
-- Run after schema-events.sql, in project fsldcjuazfwlfnyrhthx. Safe to run again.
--
-- The problem this closes: the board ranks whoever has the most RIGHT answers,
-- and nothing stopped somebody tapping through hundreds of questions at speed.
-- Guessing one option every time still lands roughly a quarter of them, so with
-- enough taps a guesser out-scores somebody actually studying. With $20 on it,
-- that is the first thing anyone will try.
--
-- Two gates, both deliberately visible so nobody is ranked by a rule they could
-- not see:
--
--   1. At least 70% of your answers must be right.
--   2. At least 20 answered, so a single lucky 1-for-1 is not 100%.
--
-- Below either, you keep answering and keep your score - you are simply not
-- ranked for the prize. Nothing is taken away, which matters: a board that
-- deletes your progress for a bad run teaches people to stop playing.

-- Dropped rather than replaced: CREATE OR REPLACE VIEW cannot change the column
-- list, and this adds `accuracy` in the middle of it. Nothing else reads this
-- view, so dropping it costs nothing  -  but the grants go with it, which is
-- why they are reapplied below.
drop view if exists public.event_leaderboard;

create view public.event_leaderboard
with (security_invoker = false)
as
select
  e.id                                   as event_id,
  rank() over (partition by e.id
               order by s.correct desc, s.answered asc, s.updated_at asc) as place,
  p.username,
  s.correct,
  s.answered,
  round((s.correct::numeric / nullif(s.answered, 0)) * 100) as accuracy,
  e.ends_at
from public.event_scores s
join public.events   e on e.id = s.event_id
join public.profiles p on p.id = s.user_id
where s.correct > 0
  and s.answered >= 20
  and (s.correct::numeric / nullif(s.answered, 0)) >= 0.70
  and not p.is_admin
  and p.username not ilike 'claude\_%'
  and (auth.uid() is not null or current_user in ('postgres', 'service_role'));

revoke all on public.event_leaderboard from anon;
grant select on public.event_leaderboard to authenticated;


-- Your own standing, ranked or not, so the app can tell somebody they are at
-- 61% and need 70% rather than silently leaving them off the board.
drop view if exists public.event_me;

create view public.event_me
with (security_invoker = false)
as
select
  e.id        as event_id,
  s.correct,
  s.answered,
  round((s.correct::numeric / nullif(s.answered, 0)) * 100) as accuracy,
  (s.answered >= 20 and (s.correct::numeric / nullif(s.answered, 0)) >= 0.70) as eligible,
  20          as min_answered,
  70          as min_accuracy
from public.event_scores s
join public.events e on e.id = s.event_id
where s.user_id = auth.uid();

revoke all on public.event_me from anon;
grant select on public.event_me to authenticated;
