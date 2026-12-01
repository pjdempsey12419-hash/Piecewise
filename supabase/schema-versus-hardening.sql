-- Piecewise  -  closing three holes in versus
--
-- Run after schema-versus.sql. Safe to run again.
--
-- Testing the live race turned up three things a modified client could do.
-- Two were my mistake in schema-compete.sql and schema-versus.sql: the write
-- policies were broad enough to let a player edit rows the functions were
-- supposed to be the only way in to.
--
--   1. PATCH challenges and set the OPPONENT's score to anything.
--   2. PATCH your own scores row and set rank_points to anything.
--   3. Call report_progress claiming five correct without answering anything.
--
-- 1 and 2 are closed completely below: the client loses direct write access to
-- both tables, and every legitimate write already goes through a SECURITY
-- DEFINER function, which is not subject to these policies.
--
-- 3 is raised, not closed. Genuinely closing it means the server checking each
-- answer, which means the question generator living in SQL as well as in the
-- app  -  two copies of the same logic that have to agree for ever. Instead a
-- score may now only move one step at a time, with a minimum gap between
-- steps, so winning still takes five separate calls spaced like real answers.
-- Somebody determined can still script that. For a study app's ladder that is
-- the right place to stop; if this ever matters more, the answer is to hand the
-- server the chosen option per question and check it there.


-- ============================================================ 1. challenges
--
-- find_match, report_progress and cancel_match are all SECURITY DEFINER, so
-- they keep working with no client write policy at all.

drop policy if exists "join or finish challenge" on public.challenges;
drop policy if exists "create own challenge" on public.challenges;

revoke insert, update, delete on public.challenges from anon, authenticated;
revoke insert, update, delete on public.challenge_results from anon, authenticated;


-- ============================================================ 2. scores
--
-- bump_score and report_progress write this table as definer. Nothing else
-- should, and rank_points above all: it was settable to 9999 by hand.

drop policy if exists "insert own scores" on public.scores;
drop policy if exists "update own scores" on public.scores;
drop policy if exists "insert own score_days" on public.score_days;
drop policy if exists "update own score_days" on public.score_days;

revoke insert, update, delete on public.scores from anon, authenticated;
revoke insert, update, delete on public.score_days from anon, authenticated;

-- bump_score was not definer, so with the policies gone it would now fail.
create or replace function public.bump_score(
  p_exam text, p_correct integer, p_answered integer, p_run integer
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;

  -- Deltas only, and never a rank point: those come from winning a match.
  insert into public.scores (user_id, exam, correct, answered, best_run, updated_at)
  values (me, p_exam, least(greatest(p_correct, 0), 1), least(greatest(p_answered, 0), 1), greatest(p_run, 0), now())
  on conflict (user_id, exam) do update
    set correct    = public.scores.correct  + least(greatest(p_correct, 0), 1),
        answered   = public.scores.answered + least(greatest(p_answered, 0), 1),
        best_run   = greatest(public.scores.best_run, greatest(p_run, 0)),
        updated_at = now();

  insert into public.score_days (user_id, day, exam, correct, answered)
  values (me, current_date, p_exam, least(greatest(p_correct, 0), 1), least(greatest(p_answered, 0), 1))
  on conflict (user_id, day, exam) do update
    set correct  = public.score_days.correct  + least(greatest(p_correct, 0), 1),
        answered = public.score_days.answered + least(greatest(p_answered, 0), 1);
end;
$$;


-- ============================================================ 3. one at a time

alter table public.challenges add column if not exists host_moved_at  timestamptz;
alter table public.challenges add column if not exists guest_moved_at timestamptz;

create or replace function public.report_progress(p_challenge uuid, p_correct integer)
returns public.challenges
language plpgsql
security definer
set search_path = public
as $$
declare
  me    uuid := auth.uid();
  c     public.challenges%rowtype;
  n     integer := greatest(coalesce(p_correct, 0), 0);
  gap   constant interval := interval '700 milliseconds';
begin
  select * into c from public.challenges where id = p_challenge;
  if c.id is null then raise exception 'no such match'; end if;
  if me is null or (me <> c.created_by and me <> coalesce(c.opponent, '00000000-0000-0000-0000-000000000000'::uuid)) then
    raise exception 'not your match';
  end if;
  if c.status = 'done' then return c; end if;

  if me = c.created_by then
    -- A score moves one step, no faster than somebody could actually answer.
    if c.host_moved_at is not null and now() - c.host_moved_at < gap then return c; end if;
    if n > c.host_correct then
      update public.challenges
         set host_correct = c.host_correct + 1, host_moved_at = now()
       where id = c.id returning * into c;
    end if;
  else
    if c.guest_moved_at is not null and now() - c.guest_moved_at < gap then return c; end if;
    if n > c.guest_correct then
      update public.challenges
         set guest_correct = c.guest_correct + 1, guest_moved_at = now()
       where id = c.id returning * into c;
    end if;
  end if;

  if c.winner is null and (c.host_correct >= c.target or c.guest_correct >= c.target) then
    update public.challenges
       set winner = case when host_correct >= target then created_by else opponent end,
           status = 'done',
           finished_at = now()
     where id = c.id and winner is null
    returning * into c;

    if c.winner is not null then
      insert into public.challenge_results (challenge_id, user_id, correct)
      values (c.id, c.created_by, c.host_correct), (c.id, c.opponent, c.guest_correct)
      on conflict do nothing;

      insert into public.scores (user_id, exam, rank_points)
        values (c.winner, c.exam, 25)
        on conflict (user_id, exam) do update set rank_points = public.scores.rank_points + 25;
      insert into public.scores (user_id, exam, rank_points)
        values (case when c.winner = c.created_by then c.opponent else c.created_by end, c.exam, 5)
        on conflict (user_id, exam) do update set rank_points = public.scores.rank_points + 5;
    end if;
  end if;

  return c;
end;
$$;
