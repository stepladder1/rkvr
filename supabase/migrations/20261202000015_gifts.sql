-- Digital gifts: someone buys "a month of RKVR" or "a session" for someone else.
-- Paid by card (Stripe), emailed to the recipient with a code (on a date the buyer picks),
-- and redeemed at checkout: a month gift when joining (adds a free month), a session gift when paying for a visit.

create table if not exists public.gifts (
  id              uuid primary key default gen_random_uuid(),
  code            text not null unique,              -- e.g. RKVR-7KQ4-M2XD, shown to the buyer and emailed to the recipient
  kind            text not null check (kind in ('month', 'session')),
  amount_cents    int  not null,                     -- what the buyer paid
  buyer_name      text,
  buyer_email     text not null,
  recipient_name  text,
  recipient_email text not null,
  message         text,
  deliver_on      date,                              -- null = as soon as it's paid
  status          text not null default 'pending' check (status in ('pending', 'paid', 'sent', 'redeemed', 'refunded', 'void')),
  stripe_session_id text,
  stripe_payment_intent_id text,
  paid_at         timestamptz,
  sent_at         timestamptz,
  send_error      text,
  redeemed_at     timestamptz,
  redeemed_by     uuid references public.profiles (id) on delete set null,
  redeemed_for    text,                              -- 'membership' or 'booking:<id>' / 'visit:<id>'
  spa_id          uuid references public.spas (id) on delete set null,
  created_at      timestamptz not null default now()
);
create index if not exists gifts_recent on public.gifts (created_at desc);

alter table public.gifts enable row level security;
drop policy if exists "gifts hq read" on public.gifts;
create policy "gifts hq read" on public.gifts for select using (public.is_hq_staff());
drop policy if exists "gifts super" on public.gifts;
create policy "gifts super" on public.gifts for update using (public.is_super()) with check (public.is_super());
grant select, update on public.gifts to authenticated;
grant all on public.gifts to service_role;

-- Visits paid with a gift
alter table public.visits drop constraint if exists visits_paid_how_check;
alter table public.visits add constraint visits_paid_how_check check (paid_how in ('reader', 'desk', 'online', 'gift'));

-- Claim a gift for one use, safely (two people can't redeem the same code). Returns the gift, or nothing.
create or replace function public.redeem_gift(p_code text, p_kind text, p_client uuid, p_for text) returns public.gifts
language plpgsql security definer set search_path = public as $$
declare g public.gifts;
begin
  update public.gifts set status = 'redeemed', redeemed_at = now(), redeemed_by = p_client, redeemed_for = p_for
   where upper(code) = upper(trim(p_code)) and kind = p_kind and status in ('paid', 'sent')
  returning * into g;
  return g;
end $$;
revoke all on function public.redeem_gift(text, text, uuid, text) from public, anon, authenticated;
grant execute on function public.redeem_gift(text, text, uuid, text) to service_role;
