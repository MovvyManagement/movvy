-- =============================================================================
-- Migration 0126 — close accepted jobs that were never started
--
-- A job a crew accepted but never started used to stay open forever once its
-- date passed: still in the crew's Scheduled list, still "upcoming" for the
-- customer, still holding the customer's deposit.
--
-- The founder's rule (Dec 2026):
--   1. When the move day ends (midnight, Alberta time) the job shows as a red
--      flag on the admin dashboard, so someone can step in: reschedule it,
--      reassign it, or start it.
--   2. If nothing has changed by noon the next day, 12 hours later, it is
--      cancelled automatically. The customer is told by the existing
--      status-change notification; the crew is told here.
--   3. The deposit is NOT refunded automatically. It stays 'paid', which puts
--      the move on the admin Refunds list (admin_refunds_owed, 0124) for a
--      one-click refund to the customer's card.
--
-- Only 'assigned' and 'confirmed' are touched. A crew that has pressed
-- "We've left HQ" is on_the_way or later and is never closed by this job.
--
-- Times are Alberta days because every market is in Alberta today. When a
-- second market launches, read the timezone from the booking's city instead.
-- =============================================================================

create or replace function close_unstarted_past_bookings()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count integer := 0;
  r record;
begin
  for r in
    update bookings b
       set status = 'cancelled',
           cancelled_at = now(),
           cancellation_reason = 'Closed automatically: the crew never started this move'
     where b.status in ('assigned', 'confirmed')
       -- Noon in Alberta on the day after the move date.
       and now() >= ((b.scheduled_for_date + 1)::timestamp + interval '12 hours') at time zone 'America/Edmonton'
    returning b.id, b.short_code, b.scheduled_for_date, b.assigned_driver_profile_id, b.assigned_team_id, b.assigned_company_id
  loop
    v_count := v_count + 1;

    -- Tell everyone on the crew side: the assigned driver, the active members
    -- of the assigned team, and the owners and admins of the assigned company
    -- (a company job may have no driver yet).
    insert into notifications (profile_id, channel, category, title, body, data)
    select distinct p.profile_id, 'in_app'::notification_channel, 'booking.cancelled',
           'Move closed',
           'Booking #' || coalesce(r.short_code, left(r.id::text, 8)) || ' on ' ||
             to_char(r.scheduled_for_date, 'Mon DD') ||
             ' was never started, so Movvy closed it. It no longer appears in your jobs.',
           jsonb_build_object('booking_id', r.id, 'short_code', r.short_code, 'cancelled_by', 'movvy')
      from (
        select r.assigned_driver_profile_id as profile_id
         where r.assigned_driver_profile_id is not null
        union
        select m.profile_id
          from partner_team_members m
         where r.assigned_team_id is not null
           and m.team_id = r.assigned_team_id
           and m.status = 'active'
           and m.removed_at is null
        union
        select cm.profile_id
          from company_members cm
         where r.assigned_company_id is not null
           and cm.company_id = r.assigned_company_id
           and (cm.role::text = 'owner' or cm.org_role::text = 'admin')
           and cm.status::text = 'active'
           and cm.removed_at is null
      ) p;
  end loop;

  return v_count;
end;
$$;

revoke all on function close_unstarted_past_bookings() from public;
grant execute on function close_unstarted_past_bookings() to service_role;

comment on function close_unstarted_past_bookings() is
  'Cancels accepted-but-never-started jobs at noon (Alberta) the day after their move date and notifies the crew. The deposit stays paid, so the move lands in admin_refunds_owed for a manual refund.';

-- Hourly, a few minutes after the searching-request expiry job.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule('movvy-close-unstarted-past')
      where exists (select 1 from cron.job where jobname = 'movvy-close-unstarted-past');
    perform cron.schedule(
      'movvy-close-unstarted-past',
      '22 * * * *',
      $cron$ select close_unstarted_past_bookings(); $cron$
    );
  end if;
end;
$$;
