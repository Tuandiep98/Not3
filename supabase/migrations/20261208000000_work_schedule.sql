-- "Lịch làm việc": check-in at each user's own working rhythm instead of 12:00 every day.
--
-- profiles.schedule_mode
--   'fixed' → checkin_hour:checkin_minute every day (the behaviour before this migration)
--   'auto'  → the working week the app learned from Lịch / GitHub / Jira / tasks (work_schedule),
--             and each day's moments the app planned (day_plans): the midday break moved off
--             meetings, days off / holidays / leave skipped, one reminder if nobody answered.
-- The calendar stays on the device (README §11), so the app sends only times, never events.

alter table public.profiles
  add column schedule_mode text not null default 'fixed' check (schedule_mode in ('fixed', 'auto')),
  -- {"days":[{"work":true,"start":540,"end":1080}, … Monday first ×7],"lunch":720,…} (minutes)
  add column work_schedule jsonb;

create table public.day_plans (
  user_id uuid not null references auth.users on delete cascade,
  day date not null,
  is_workday boolean not null default true,
  -- Null: no check-in that day. tick skips users who already checked in.
  checkin_at timestamptz,
  -- One reminder when the check-in went unanswered, outside meetings.
  checkin_retry_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (user_id, day)
);
alter table public.day_plans enable row level security;
create policy "own rows" on public.day_plans for all to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

-- Today's check-in moment per user, in their time zone:
--   a day plan from the app   → its checkin_at (none on a day off)
--   'auto' without a day plan → work_schedule: none on a day off, else at the break ("lunch")
--   otherwise                 → checkin_hour:checkin_minute
create or replace function public.checkin_moments()
returns table (user_id uuid, local_day date, timezone text, checkin_at timestamptz)
language sql stable security definer set search_path = public as $$
  with local as (
    select p.user_id, p.timezone, p.schedule_mode, p.work_schedule,
           p.checkin_hour * 60 + p.checkin_minute as fixed_minute,
           (now() at time zone p.timezone)::date as today
    from profiles p
  )
  select l.user_id, l.today, l.timezone,
    case
      when d.user_id is not null then
        case when d.is_workday then d.checkin_at end
      when l.schedule_mode = 'auto' and l.work_schedule is not null then
        case
          when coalesce((l.work_schedule -> 'days' -> (extract(isodow from l.today)::int - 1) ->> 'work')::boolean, true)
          then (l.today + make_interval(mins => coalesce((l.work_schedule ->> 'lunch')::int, l.fixed_minute)))
               at time zone l.timezone
        end
      else (l.today + make_interval(mins => l.fixed_minute)) at time zone l.timezone
    end
  from local l
  left join day_plans d on d.user_id = l.user_id and d.day = l.today;
$$;
revoke execute on function public.checkin_moments() from public, anon, authenticated;

-- Users whose check-in moment minus `offset_minutes` falls in this 5-minute tick
-- (same window as before: [current minute, +5 min)).
create or replace function public.users_due(offset_minutes integer)
returns table (user_id uuid, local_day date, timezone text)
language sql stable security definer set search_path = public as $$
  select m.user_id, m.local_day, m.timezone
  from checkin_moments() m
  where m.checkin_at is not null
    and m.checkin_at - make_interval(mins => offset_minutes) >= date_trunc('minute', now())
    and m.checkin_at - make_interval(mins => offset_minutes) < date_trunc('minute', now()) + interval '5 minutes';
$$;
revoke execute on function public.users_due(integer) from public, anon, authenticated;

-- Users whose one "Vẫn kịp check-in" reminder falls in this tick (tick skips those already done).
create or replace function public.users_checkin_retry_due()
returns table (user_id uuid, local_day date, timezone text)
language sql stable security definer set search_path = public as $$
  select d.user_id, d.day, p.timezone
  from day_plans d
  join profiles p on p.user_id = d.user_id
  where d.is_workday
    and d.checkin_retry_at is not null
    and d.day = (now() at time zone p.timezone)::date
    and d.checkin_retry_at >= date_trunc('minute', now())
    and d.checkin_retry_at < date_trunc('minute', now()) + interval '5 minutes';
$$;
revoke execute on function public.users_checkin_retry_due() from public, anon, authenticated;

-- poll-active: GitHub / Jira every 15 minutes. 'auto': from an hour before work starts to an hour
-- after it ends on working days, hourly 08:00–20:00 on days off. 'fixed': 08:00–20:00 as before.
create or replace function public.users_poll_active()
returns table (user_id uuid, local_day date, timezone text)
language sql stable security definer set search_path = public as $$
  with local as (
    select distinct p.user_id, p.timezone, p.schedule_mode, p.work_schedule,
           (now() at time zone p.timezone) as local_now
    from profiles p
    join integrations i on i.user_id = p.user_id
  ), day as (
    select l.*, d.is_workday as planned_workday,
           l.work_schedule -> 'days' -> (extract(isodow from l.local_now)::int - 1) as wday,
           (extract(hour from l.local_now) * 60 + extract(minute from l.local_now))::int as minute_of_day
    from local l
    left join day_plans d on d.user_id = l.user_id and d.day = l.local_now::date
  )
  select x.user_id, x.local_now::date, x.timezone
  from day x
  where x.minute_of_day % 15 < 5
    and case
      when x.schedule_mode = 'auto' and x.wday is not null then
        case
          when coalesce(x.planned_workday, (x.wday ->> 'work')::boolean, true) then
            x.minute_of_day between coalesce((x.wday ->> 'start')::int, 480) - 60
                                and coalesce((x.wday ->> 'end')::int, 1200) + 60
          else x.minute_of_day between 480 and 1199 and x.minute_of_day % 60 < 5
        end
      else x.minute_of_day between 480 and 1199
    end;
$$;
revoke execute on function public.users_poll_active() from public, anon, authenticated;

-- Past day plans are of no use after a couple of weeks.
select cron.schedule('cleanup-day-plans', '50 3 * * *', $$
  delete from public.day_plans where day < current_date - 14;
$$);
