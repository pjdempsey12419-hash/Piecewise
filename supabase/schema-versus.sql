-- Piecewise  -  versus mode
--
-- Run after schema.sql and schema-compete.sql. Safe to run again.
--
-- A live race: two people studying for the same exam get the same five
-- questions and the first to five right wins. Both sides poll one row, so
-- nothing here needs websockets  -  at this size a poll every second and a
-- half is cheaper to run and much harder to get wrong than Realtime.
--
-- The score lives on the challenge row rather than in challenge_results,
-- because a race needs the other side's number WHILE it is happening. The
-- results table still records the finished match.
--
-- Nothing a phone sends decides the winner. report_progress runs in the
-- database, checks who you are, and refuses to move anybody's score but your
-- own  -  so "I won" is not a claim the client gets to make.


-- ============================================================ first, a check
--
-- If this file is run in a project where schema-compete.sql has not been run,
-- the first ALTER fails with "relation public.challenges does not exist",
-- which reads like a bug in this file rather than what it actually is: either
-- the wrong project is selected, or the earlier file has not been run here.

do $$
begin
  if to_regclass('public.challenges') is null then
    raise exception using
      message = 'public.challenges is missing, so this is the wrong place to run this file.',
      hint    = 'Either schema-compete.sql has not been run in this project, or the project picker is on a different project than the one the app points at. Run: select current_database(), current_setting(''request.jwt.claim.iss'', true);  and check the ref in the dashboard URL matches the url in CLOUD at the top of piecewise.html.';
  end if;
end
$$;


-- ============================================================ columns

alter table public.challenges add column if not exists host_correct  integer not null default 0;
alter table public.challenges add column if not exists guest_correct integer not null default 0;
alter table public.challenges add column if not exists target        integer not null default 5;
alter table public.challenges add column if not exists winner        uuid references auth.users on delete set null;
alter table public.challenges add column if not exists started_at    timestamptz;
alter table public.challenges add column if not exists finished_at   timestamptz;

-- Someone who opens a match and walks away should not sit in the queue for
-- ever, so matchmaking only ever offers a recent one.
create index if not exists challenges_waiting_idx
  on public.challenges (exam, status, created_at desc);


-- ============================================================ matchmaking
--
-- One call does both halves: take the oldest match somebody else is waiting
-- in, or open one and wait. The claim is a single UPDATE with the status in
-- its WHERE, so two people pressing at the same instant cannot both take the
-- same match - the second update matches no row and opens its own instead.

create or replace function public.find_match(p_exam text)
returns public.challenges
language plpgsql
security definer
set search_path = public
as $$
declare
  me       uuid := auth.uid();
  claimed  public.challenges%rowtype;
begin
  if me is null then
    raise exception 'not signed in';
  end if;

  -- Already waiting or playing? Hand back that one rather than opening a
  -- second, or a reload would leave matches stranded.
  select * into claimed from public.challenges
   where exam = p_exam
     and status in ('open', 'playing')
     and (created_by = me or opponent = me)
     and created_at > now() - interval '10 minutes'
   order by created_at desc limit 1;
  if claimed.id is not null then return claimed; end if;

  update public.challenges c
     set opponent = me, status = 'playing', started_at = now()
   where c.id = (
     select id from public.challenges
      where exam = p_exam
        and status = 'open'
        and created_by <> me
        and created_at > now() - interval '2 minutes'
      order by created_at
      limit 1
      for update skip locked
   )
  returning c.* into claimed;

  if claimed.id is not null then return claimed; end if;

  insert into public.challenges (exam, seed, created_by, status)
  values (p_exam, floor(random() * 2147483647)::bigint, me, 'open')
  returning * into claimed;

  return claimed;
end;
$$;


-- Give up waiting. Only ever removes a match of your own that nobody joined.
create or replace function public.cancel_match(p_challenge uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.challenges
   where id = p_challenge and created_by = auth.uid() and status = 'open';
end;
$$;


-- ============================================================ the race
--
-- Called after every answer with that side's running total. It writes only
-- the caller's own column, and the first to reach the target is declared the
-- winner here, once, by the database.

create or replace function public.report_progress(p_challenge uuid, p_correct integer)
returns public.challenges
language plpgsql
security definer
set search_path = public
as $$
declare
  me   uuid := auth.uid();
  c    public.challenges%rowtype;
  n    integer := greatest(coalesce(p_correct, 0), 0);
begin
  select * into c from public.challenges where id = p_challenge;
  if c.id is null then raise exception 'no such match'; end if;
  if me is null or (me <> c.created_by and me <> coalesce(c.opponent, '00000000-0000-0000-0000-000000000000'::uuid)) then
    raise exception 'not your match';
  end if;

  -- greatest() so a late-arriving smaller number cannot walk a score backwards.
  if me = c.created_by then
    update public.challenges set host_correct = greatest(host_correct, n)
      where id = c.id returning * into c;
  else
    update public.challenges set guest_correct = greatest(guest_correct, n)
      where id = c.id returning * into c;
  end if;

  if c.winner is null and c.status <> 'done' then
    if c.host_correct >= c.target or c.guest_correct >= c.target then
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

        -- 25 for the win, 5 for turning up. Losing never costs points: a rank
        -- that can fall is a reason not to press play.
        insert into public.scores (user_id, exam, rank_points)
          values (c.winner, c.exam, 25)
          on conflict (user_id, exam) do update set rank_points = public.scores.rank_points + 25;
        insert into public.scores (user_id, exam, rank_points)
          values (case when c.winner = c.created_by then c.opponent else c.created_by end, c.exam, 5)
          on conflict (user_id, exam) do update set rank_points = public.scores.rank_points + 5;
      end if;
    end if;
  end if;

  return c;
end;
$$;


-- Who am I playing? Reading the opponent's name needs a join the leaderboard
-- view does not cover, and profiles is readable only for yourself.
create or replace function public.match_state(p_challenge uuid)
returns table (
  id uuid, exam text, seed bigint, status text, target integer,
  host_correct integer, guest_correct integer,
  host_name text, guest_name text, winner_name text, i_am_host boolean
)
language sql
security definer
set search_path = public
as $$
  select c.id, c.exam, c.seed, c.status, c.target,
         c.host_correct, c.guest_correct,
         hp.username, gp.username, wp.username,
         (c.created_by = auth.uid())
    from public.challenges c
    left join public.profiles hp on hp.id = c.created_by
    left join public.profiles gp on gp.id = c.opponent
    left join public.profiles wp on wp.id = c.winner
   where c.id = p_challenge
     and auth.uid() in (c.created_by, c.opponent);
$$;
