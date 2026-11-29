-- Tappy (first called Computah Mobile): anonymous telemetry table.
-- Run once in the Supabase SQL editor (or with `supabase db query -f supabase/telemetry.sql`).
-- Spec: docs/specs/2026-11-29-task-pipeline-design.md, section 7.
--
-- Access model:
--   anon (the app, with the publishable key) can only INSERT. It cannot read, change or delete rows.
--   You read the data in the dashboard or with the service role.
-- Rows hold step shapes only: no request text, typed text, slot values, element labels or screen text.

create table if not exists public.telemetry_runs (
  id            uuid primary key,
  install_id    text        not null check (char_length(install_id) between 1 and 64),
  ran_at        timestamptz not null,
  received_at   timestamptz not null default now(),
  task_class    text        not null check (task_class in ('oneOff', 'safe', 'needsReview')),
  path          text        not null check (path in ('cache', 'kev', 'cache+kev')),
  attempts      smallint    not null check (attempts between 0 and 10),
  outcome       text        not null check (outcome in ('completed', 'uncertain', 'declined', 'cancelled', 'failed')),
  seconds       real        not null check (seconds >= 0 and seconds < 86400),
  model         text        not null check (char_length(model) between 1 and 64),
  confirmations smallint    not null check (confirmations between 0 and 100),
  steps         jsonb       not null default '[]'::jsonb
                check (jsonb_typeof(steps) = 'array' and jsonb_array_length(steps) <= 100 and pg_column_size(steps) < 16384)
);

comment on table public.telemetry_runs is
  'Anonymous Tappy runs: task class, path, attempts, outcome, timing and step shapes. No user content.';

create index if not exists telemetry_runs_ran_at_idx on public.telemetry_runs (ran_at desc);
create index if not exists telemetry_runs_failures_idx on public.telemetry_runs (ran_at desc)
  where outcome in ('uncertain', 'failed');

-- Row Level Security: required, because public is an exposed schema.
alter table public.telemetry_runs enable row level security;

-- New tables are not exposed to the Data API by default (changelog 2026-04-28), so grant INSERT explicitly.
-- Revoke everything else in case the project still has the old default grants.
revoke all on table public.telemetry_runs from anon, authenticated;
grant insert on table public.telemetry_runs to anon;

drop policy if exists "apps can add anonymous runs" on public.telemetry_runs;
create policy "apps can add anonymous runs"
  on public.telemetry_runs for insert
  to anon
  with check (true); -- the column checks above limit what a row can hold

-- Failed runs, for building new eval cases. Not granted to anon or authenticated.
create or replace view public.telemetry_failures
  with (security_invoker = true) as
  select id, ran_at, task_class, path, attempts, outcome, model, steps
  from public.telemetry_runs
  where outcome in ('uncertain', 'failed');

revoke all on public.telemetry_failures from anon, authenticated;
