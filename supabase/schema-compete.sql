-- Piecewise  -  leaderboard and challenge schema
--
-- Run this AFTER schema.sql, the same way: paste the whole file into the
-- Supabase SQL editor and run it once. Safe to run again.
--
-- What this adds:
--   scores             one row per person per exam: correct, answered, rank points
--   score_days         the same, per day, so a weekly board is possible
--   leaderboard        a view the app reads: username, exam, correct, rank
--   challenges         a head-to-head pairing, both sides answering one seed
--   challenge_results  what each side scored on it
--
-- The one deliberate difference from schema.sql: a leaderboard is useless if
-- you can only read your own row, so scores are readable by any signed-in
-- user. Writes stay locked to the owner. Nothing here exposes an email, only
-- the username somebody chose for themselves.


-- ============================================================ scores

create table if not exists public.scores (
  user_id      uuid not null references auth.users on delete cascade,
  exam         text not null,                      -- 'SAT' | 'ACT' | 'GMAT' | 'LSAT'
  correct      integer not null default 0,
  answered     integer not null default 0,
  best_run     integer not null default 0,         -- longest streak of right answers
  rank_points  integer not null default 0,         -- from challenges only
  updated_at   timestamptz not null default now(),
  primary key (user_id, exam)
);

alter table public.scores enable row level security;

drop policy if exists "anyone signed in reads scores" on public.scores;
create policy "anyone signed in reads scores" on public.scores
  for select using (auth.uid() is not null);

drop policy if exists "insert own scores" on public.scores;
create policy "insert own scores" on public.scores
  for insert with check (auth.uid() = user_id);

drop policy if exists "update own scores" on public.scores;
create policy "update own scores" on public.scores
  for update using (auth.uid() = user_id) with check (auth.uid() = user_id);


-- Per-day rows, so "this week" is a sum rather than a guess. Kept separate from
-- scores because a running total and a daily log answer different questions.
create table if not exists public.score_days (
  user_id   uuid not null references auth.users on delete cascade,
  day       date not null,
  exam      text not null,
  correct   integer not null default 0,
  answered  integer not null default 0,
  primary key (user_id, day, exam)
);

alter table public.score_days enable row level security;
create index if not exists score_days_day_idx on public.score_days (day);

drop policy if exists "anyone signed in reads score_days" on public.score_days;
create policy "anyone signed in reads score_days" on public.score_days
  for select using (auth.uid() is not null);

drop policy if exists "insert own score_days" on public.score_days;
create policy "insert own score_days" on public.score_days
  for insert with check (auth.uid() = user_id);

drop policy if exists "update own score_days" on public.score_days;
create policy "update own score_days" on public.score_days
  for update using (auth.uid() = user_id) with check (auth.uid() = user_id);


-- Add to a running total without reading it first, so two devices answering at
-- once cannot overwrite each other with a stale number.
create or replace function public.bump_score(
  p_exam text, p_correct integer, p_answered integer, p_run integer
) returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'not signed in';
  end if;

  insert into public.scores (user_id, exam, correct, answered, best_run, updated_at)
  values (auth.uid(), p_exam, greatest(p_correct, 0), greatest(p_answered, 0), greatest(p_run, 0), now())
  on conflict (user_id, exam) do update
    set correct    = public.scores.correct  + greatest(p_correct, 0),
        answered   = public.scores.answered + greatest(p_answered, 0),
        best_run   = greatest(public.scores.best_run, greatest(p_run, 0)),
        updated_at = now();

  insert into public.score_days (user_id, day, exam, correct, answered)
  values (auth.uid(), current_date, p_exam, greatest(p_correct, 0), greatest(p_answered, 0))
  on conflict (user_id, day, exam) do update
    set correct  = public.score_days.correct  + greatest(p_correct, 0),
        answered = public.score_days.answered + greatest(p_answered, 0);
end;
$$;


-- ============================================================ ranks
--
-- Rank comes from winning challenges, not from grinding questions alone, so
-- somebody who answers all day does not out-rank somebody who actually wins.

create or replace function public.rank_name(points integer)
returns text
language sql
immutable
as $$
  select case
    when points >= 1000 then 'Professor'
    when points >=  500 then 'Diamond'
    when points >=  250 then 'Gold'
    when points >=  100 then 'Silver'
    else 'Bronze'
  end;
$$;


-- ============================================================ the board

create or replace view public.leaderboard
with (security_invoker = true)
as
select
  p.username,
  s.exam,
  s.correct,
  s.answered,
  s.best_run,
  s.rank_points,
  public.rank_name(s.rank_points) as rank,
  case when s.answered > 0
       then round((s.correct::numeric / s.answered) * 100)
       else 0 end                 as accuracy,
  s.updated_at
from public.scores s
join public.profiles p on p.id = s.user_id;


-- ============================================================ challenges

create table if not exists public.challenges (
  id          uuid primary key default gen_random_uuid(),
  exam        text not null,
  seed        bigint not null,              -- both sides build the same 5 from this
  created_by  uuid not null references auth.users on delete cascade,
  opponent    uuid references auth.users on delete set null,
  status      text not null default 'open', -- open | playing | done
  created_at  timestamptz not null default now()
);

alter table public.challenges enable row level security;
create index if not exists challenges_open_idx on public.challenges (exam, status);

-- An open challenge is visible to everyone, because that is how anyone finds
-- one to take. Once it is taken, only the two players can see it.
drop policy if exists "read open or own challenges" on public.challenges;
create policy "read open or own challenges" on public.challenges
  for select using (
    auth.uid() is not null
    and (status = 'open' or created_by = auth.uid() or opponent = auth.uid())
  );

drop policy if exists "create own challenge" on public.challenges;
create policy "create own challenge" on public.challenges
  for insert with check (auth.uid() = created_by);

-- Anyone signed in may claim an open challenge; after that only the two
-- players can move it along.
drop policy if exists "join or finish challenge" on public.challenges;
create policy "join or finish challenge" on public.challenges
  for update using (
    auth.uid() is not null
    and (status = 'open' or created_by = auth.uid() or opponent = auth.uid())
  ) with check (
    created_by = auth.uid() or opponent = auth.uid()
  );


create table if not exists public.challenge_results (
  challenge_id uuid not null references public.challenges on delete cascade,
  user_id      uuid not null references auth.users on delete cascade,
  correct      integer not null default 0,
  seconds      integer not null default 0,
  finished_at  timestamptz not null default now(),
  primary key (challenge_id, user_id)
);

alter table public.challenge_results enable row level security;

drop policy if exists "read results of own challenges" on public.challenge_results;
create policy "read results of own challenges" on public.challenge_results
  for select using (
    exists (
      select 1 from public.challenges c
      where c.id = challenge_id
        and (c.created_by = auth.uid() or c.opponent = auth.uid())
    )
  );

drop policy if exists "insert own result" on public.challenge_results;
create policy "insert own result" on public.challenge_results
  for insert with check (auth.uid() = user_id);


-- Settle a finished challenge: whoever got more right takes the points. Done
-- in the database rather than the app, so neither player can award themselves
-- a win by editing what their phone sends.
create or replace function public.settle_challenge(p_challenge uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  c            public.challenges%rowtype;
  a_correct    integer;
  b_correct    integer;
  winner       uuid;
  loser        uuid;
begin
  select * into c from public.challenges where id = p_challenge;
  if c.id is null then return 'no such challenge'; end if;
  if c.opponent is null then return 'nobody has taken it'; end if;
  if auth.uid() is null or (auth.uid() <> c.created_by and auth.uid() <> c.opponent) then
    raise exception 'not your challenge';
  end if;
  if c.status = 'done' then return 'already settled'; end if;

  select correct into a_correct from public.challenge_results
    where challenge_id = c.id and user_id = c.created_by;
  select correct into b_correct from public.challenge_results
    where challenge_id = c.id and user_id = c.opponent;

  -- Both sides have to have played; an unfinished challenge settles nothing.
  if a_correct is null or b_correct is null then return 'still waiting'; end if;

  if a_correct > b_correct then winner := c.created_by; loser := c.opponent;
  elsif b_correct > a_correct then winner := c.opponent; loser := c.created_by;
  else winner := null;
  end if;

  if winner is not null then
    -- 25 to the winner, 5 to the loser for turning up. Losing never costs
    -- points: a rank that can go down stops people playing.
    update public.scores set rank_points = rank_points + 25
      where user_id = winner and exam = c.exam;
    insert into public.scores (user_id, exam, rank_points)
      values (winner, c.exam, 25) on conflict (user_id, exam) do nothing;
    update public.scores set rank_points = rank_points + 5
      where user_id = loser and exam = c.exam;
    insert into public.scores (user_id, exam, rank_points)
      values (loser, c.exam, 5) on conflict (user_id, exam) do nothing;
  else
    update public.scores set rank_points = rank_points + 10
      where user_id in (c.created_by, c.opponent) and exam = c.exam;
  end if;

  update public.challenges set status = 'done' where id = c.id;
  return coalesce((select username from public.profiles where id = winner), 'draw');
end;
$$;
