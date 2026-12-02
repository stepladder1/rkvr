-- The new RKVR offer (matches the new website):
--   • Founding membership $99/mo for anyone who joins by Feb 28, 2027; $149/mo after.
--   • Members pay nothing until opening day, Feb 1, 2027 (Stripe holds the first charge until then).
--   • Four rooms, $39 a session: whole-body cryotherapy, red light, compression, massage chairs.
--     Everything else is switched off (kept, so it can come back).
--   • Mission Valley takes bookings from Feb 1, 2027.

-- Membership
alter table public.membership_plans add column if not exists billing_starts date;   -- first charge for members who join before this
update public.membership_plans set
  name = 'RKVR Unlimited', price_cents = 14900, founding_price_cents = 9900, founding_cutoff = '2027-02-28',
  billing_starts = '2027-02-01', services_per_month = null,
  stripe_price_id = null, stripe_founding_price_id = null      -- old saved Stripe prices were $129; prices are now set at checkout
 where id = 'rkvr';

-- When each location starts taking bookings
alter table public.spas add column if not exists booking_opens date;
update public.spas set booking_opens = '2027-02-01' where slug = 'mission-valley';

-- The four rooms at $39
update public.services set price_cents = 3900, minutes = 15, active = true, member_included = true where name = 'Whole-Body Cryotherapy';
update public.services set name = 'Red Light Therapy', price_cents = 3900, minutes = 20, active = true, member_included = true where name in ('Full-Body Red Light', 'Red Light Therapy');
update public.services set price_cents = 3900, minutes = 30, active = true, member_included = true where name = 'Compression Therapy';
update public.services set name = 'Massage Chairs', price_cents = 3900, minutes = 20, active = true, member_included = true where name in ('Massage Chair', 'Massage Chairs');
update public.services set active = false
 where name not in ('Whole-Body Cryotherapy', 'Red Light Therapy', 'Compression Therapy', 'Massage Chairs');

-- No online bookings before a location's booking date (staff at the desk aren't affected)
create or replace function public.guard_booking_opens() returns trigger
language plpgsql set search_path = public as $$   -- not security definer: current_user must be the caller
declare opens date;
begin
  if current_user in ('anon', 'authenticated') and tg_op = 'INSERT' then
    select booking_opens into opens from public.spas where id = new.spa_id;
    if opens is not null and (now() at time zone 'America/Los_Angeles')::date < opens then
      raise exception 'booking_not_open' using hint = 'Booking opens ' || to_char(opens, 'FMMonth FMDD, YYYY');
    end if;
  end if;
  return new;
end $$;
drop trigger if exists bookings_open_guard on public.bookings;
create trigger bookings_open_guard before insert on public.bookings for each row execute function public.guard_booking_opens();
