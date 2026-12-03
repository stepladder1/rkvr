-- Referral tracking: who referred each new client, their free session, and the tenant's bonuses.
--
--   referrals         one row per referred person (matched on mobile number, and on their account once they have one)
--   referral_charges  each paid membership charge of a referred member, so a charge is counted once
--   referral_bonuses  what RKVR owes the tenant: the sign-up bonus (1st paid charge) and the month-3 bonus (3rd)
--
-- Bonus amounts come from HQ → Controls (config/settings: refJoin, refMonth3, in dollars).
-- A tenant who is an RKVR member is paid in membership credit (applied to their Stripe balance by the
-- website's functions) unless HQ switched that off (config/features: refCredit). Everyone else goes in
-- the weekly bank transfer batch, which a Super Admin approves in HQ.

create table if not exists public.referrals (
  id            uuid primary key default gen_random_uuid(),
  code_id       uuid not null references public.referral_codes (id) on delete cascade,
  spa_id        uuid references public.spas (id) on delete set null,
  client_id     uuid references public.profiles (id) on delete set null,
  guest_name    text,
  phone         text not null,                      -- 10 digits
  visit_id      uuid references public.visits (id) on delete set null,
  free_session  boolean not null default false,
  created_by    uuid references public.profiles (id) on delete set null,
  created_at    timestamptz not null default now(),
  joined_at     timestamptz,                        -- first paid membership charge
  month3_at     timestamptz,                        -- third paid membership charge
  charges       int not null default 0
);
create unique index if not exists referrals_one_per_phone on public.referrals (phone);
create unique index if not exists referrals_one_per_client on public.referrals (client_id) where client_id is not null;
create index if not exists referrals_code on public.referrals (code_id);

create table if not exists public.referral_charges (
  invoice_id    text primary key,                   -- Stripe invoice
  referral_id   uuid not null references public.referrals (id) on delete cascade,
  amount_cents  int not null,
  created_at    timestamptz not null default now()
);

create table if not exists public.referral_bonuses (
  id            uuid primary key default gen_random_uuid(),
  referral_id   uuid not null references public.referrals (id) on delete cascade,
  code_id       uuid not null references public.referral_codes (id) on delete cascade,
  milestone     text not null check (milestone in ('signup', 'month3')),
  amount_cents  int not null,
  method        text not null check (method in ('credit', 'cash')),
  -- scheduled: credit waiting to be applied · credited: on the tenant's next charge
  -- in_batch: in this week's bank transfer batch · on_hold: held out by HQ · paid: transfer approved · void: cancelled
  status        text not null check (status in ('scheduled', 'credited', 'in_batch', 'on_hold', 'paid', 'void')),
  stripe_txn    text,
  error         text,
  settled_by    uuid references public.profiles (id) on delete set null,
  settled_at    timestamptz,
  created_at    timestamptz not null default now(),
  unique (referral_id, milestone)
);
create index if not exists referral_bonuses_status on public.referral_bonuses (status, created_at);

alter table public.referrals enable row level security;
alter table public.referral_charges enable row level security;
alter table public.referral_bonuses enable row level security;
drop policy if exists "referrals read" on public.referrals;
create policy "referrals read" on public.referrals for select
  using (public.is_hq() or (spa_id is not null and public.is_my_spa(spa_id)));
drop policy if exists "referral bonuses read" on public.referral_bonuses;
create policy "referral bonuses read" on public.referral_bonuses for select
  using (public.is_hq() or exists (select 1 from public.referrals r where r.id = referral_id and r.spa_id is not null and public.is_my_spa(r.spa_id)));
grant select on public.referrals, public.referral_bonuses to authenticated;
grant all on public.referrals, public.referral_charges, public.referral_bonuses to service_role;

-- A free referral session is marked paid this way
alter table public.visits drop constraint if exists visits_paid_how_check;
alter table public.visits add constraint visits_paid_how_check check (paid_how in ('reader', 'desk', 'online', 'gift', 'referral'));

-- Can this code be used for this person? Staff of that spa (or HQ). Returns { tenant, code } or { error }.
create or replace function public.referral_check(spa_slug text, p_code text, p_phone text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  s public.spas := public.desk_spa(spa_slug);
  ph text := public.digits10(p_phone);
  c public.referral_codes; who text;
begin
  select * into c from public.referral_codes where code = upper(regexp_replace(coalesce(p_code, ''), '\s', '', 'g')) and status = 'active';
  if not found then return jsonb_build_object('error', 'We don’t recognize that code. Check the spelling, or ask the front desk.'); end if;
  if length(ph) <> 10 then return jsonb_build_object('error', 'Add a mobile number so we can credit ' || split_part(c.tenant_name, ' ', 1) || '.'); end if;
  if ph = c.phone then return jsonb_build_object('error', 'That’s your own code. Share it with your clients and friends.'); end if;
  select t.tenant_name into who from public.referrals r join public.referral_codes t on t.id = r.code_id where r.phone = ph;
  if who is not null then return jsonb_build_object('error', 'This mobile number was already referred by ' || split_part(who, ' ', 1) || '.'); end if;
  if exists (select 1 from public.profiles p join public.memberships m on m.client_id = p.id
             where public.digits10(p.phone) = ph and m.status in ('active', 'past_due', 'paused')) then
    return jsonb_build_object('error', 'Referral codes are for new clients. This number already has an RKVR membership.');
  end if;
  return jsonb_build_object('tenant', split_part(c.tenant_name, ' ', 1), 'code', c.code);
end $$;

-- Link a visit to a tenant's code. An à la carte visit of recovery services becomes the free session.
-- A visit where they join today is linked with no free session (membership covers it).
create or replace function public.referral_attach(p_visit uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v public.visits; s public.spas; chk jsonb; c public.referral_codes; ph text; nm text;
  paid_extra boolean; free boolean := false;
begin
  select * into v from public.visits where id = p_visit;
  if not found then raise exception 'Visit not found'; end if;
  select * into s from public.spas where id = v.spa_id;
  perform public.desk_spa(s.slug);
  if v.pay = 'member' then return jsonb_build_object('error', 'Referral codes are for new clients, not members.'); end if;
  select public.digits10(p.phone), p.full_name into ph, nm from public.profiles p where p.id = v.client_id;
  ph := coalesce(nullif(ph, ''), public.digits10(v.guest_phone));
  nm := coalesce(nm, v.guest_name);
  chk := public.referral_check(s.slug, p_code, ph);
  if chk ? 'error' then return chk; end if;
  select * into c from public.referral_codes where code = chk->>'code';

  if v.pay = 'alacarte' and v.paid_at is null then
    -- The free session covers recovery services (the ones a membership includes)
    select bool_or(not sv.member_included) into paid_extra from public.services sv
     where sv.id = any (coalesce(nullif(v.service_ids, '{}'),
       (select array_agg(bi.service_id) from public.booking_items bi where bi.booking_id = v.booking_id)));
    if coalesce(paid_extra, false) then
      return jsonb_build_object('error', 'The free session covers recovery services only. Take IV or other paid services off this visit, then add the code.');
    end if;
    update public.visits set amount_cents = 0, paid_at = now(), paid_how = 'referral',
      note = trim(both ' ' from coalesce(note, '') || ' Free referral session · ' || c.code)
     where id = v.id;
    free := true;
  end if;

  insert into public.referrals (code_id, spa_id, client_id, guest_name, phone, visit_id, free_session, created_by)
  values (c.id, v.spa_id, v.client_id, nm, ph, v.id, free, auth.uid());
  return jsonb_build_object('ok', true, 'free', free, 'tenant', chk->>'tenant', 'code', c.code);
end $$;

-- A referred member's membership charge went through (called by the Stripe webhook).
-- Counts each invoice once; the 1st paid charge earns the sign-up bonus, the 3rd the month-3 bonus.
-- Returns the bonuses it created.
create or replace function public.referral_charge_paid(p_client uuid, p_invoice text, p_amount int)
returns setof public.referral_bonuses language plpgsql security definer set search_path = public as $$
declare
  r public.referrals; c public.referral_codes; ph text; n int; st jsonb; ft jsonb;
  amt int; meth text; ms text; b public.referral_bonuses;
begin
  if coalesce(p_amount, 0) <= 0 or p_client is null or p_invoice is null then return; end if;
  select * into r from public.referrals where client_id = p_client;
  if not found then
    select public.digits10(phone) into ph from public.profiles where id = p_client;
    if length(coalesce(ph, '')) <> 10 then return; end if;
    update public.referrals set client_id = p_client where phone = ph and client_id is null returning * into r;
    if not found then return; end if;
  end if;
  insert into public.referral_charges (invoice_id, referral_id, amount_cents) values (p_invoice, r.id, p_amount)
  on conflict (invoice_id) do nothing;
  if not found then return; end if;
  update public.referrals set charges = charges + 1,
    joined_at = case when charges = 0 then now() else joined_at end,
    month3_at = case when charges = 2 then now() else month3_at end
   where id = r.id returning charges into n;
  if n = 1 then ms := 'signup'; elsif n = 3 then ms := 'month3'; else return; end if;

  select * into c from public.referral_codes where id = r.code_id;
  select data into st from public.hq_docs where path = 'config/settings';
  select data into ft from public.hq_docs where path = 'config/features';
  amt := round(coalesce(nullif(st->>(case when ms = 'signup' then 'refJoin' else 'refMonth3' end), '')::numeric, 50) * 100);
  -- Credit when the tenant is a member themselves and HQ hasn't switched automatic credit off
  meth := case when coalesce(ft->>'refCredit', 'true') <> 'false' and exists (
            select 1 from public.profiles p join public.memberships m on m.client_id = p.id
             where public.digits10(p.phone) = c.phone and m.status in ('active', 'past_due') and m.stripe_subscription_id is not null)
          then 'credit' else 'cash' end;
  insert into public.referral_bonuses (referral_id, code_id, milestone, amount_cents, method, status)
  values (r.id, c.id, ms, amt, meth, case when meth = 'credit' then 'scheduled' else 'in_batch' end)
  on conflict (referral_id, milestone) do nothing
  returning * into b;
  if b.id is not null then return next b; end if;
end $$;

-- HQ: hold a bonus out of the batch, or put it back
create or replace function public.referral_bonus_hold(p_id uuid, p_hold boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_hq() then raise exception 'Only a Super Admin can change payouts'; end if;
  update public.referral_bonuses set status = case when p_hold then 'on_hold' else 'in_batch' end
   where id = p_id and status in ('in_batch', 'on_hold');
end $$;

-- HQ: approve this week's batch. The transfers themselves are sent from RKVR's bank; this records them as paid.
create or replace function public.referral_batch_approve(p_ids uuid[])
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_hq() then raise exception 'Only a Super Admin can approve payouts'; end if;
  update public.referral_bonuses set status = 'paid', settled_by = auth.uid(), settled_at = now()
   where id = any (p_ids) and status = 'in_batch';
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function public.referral_check(text, text, text), public.referral_attach(uuid, text),
  public.referral_bonus_hold(uuid, boolean), public.referral_batch_approve(uuid[]) from public, anon;
grant execute on function public.referral_check(text, text, text), public.referral_attach(uuid, text),
  public.referral_bonus_hold(uuid, boolean), public.referral_batch_approve(uuid[]) to authenticated;
revoke all on function public.referral_charge_paid(uuid, text, int) from public, anon, authenticated;
grant execute on function public.referral_charge_paid(uuid, text, int) to service_role;

-- Credits waiting to go on a tenant's Stripe balance, with the tenant's live membership (if any).
-- Used by the website's referral-cron function.
create or replace function public.referral_credit_queue()
returns table (id uuid, amount_cents int, milestone text, code text, guest text, subscription text)
language sql stable security definer set search_path = public as $$
  select b.id, b.amount_cents, b.milestone, c.code, r.guest_name,
    (select m.stripe_subscription_id from public.profiles p join public.memberships m on m.client_id = p.id
      where public.digits10(p.phone) = c.phone and m.status in ('active', 'past_due') and m.stripe_subscription_id is not null
      order by m.created_at desc limit 1)
  from public.referral_bonuses b
  join public.referral_codes c on c.id = b.code_id
  join public.referrals r on r.id = b.referral_id
  where b.status = 'scheduled'
  order by b.created_at
  limit 25;
$$;
revoke all on function public.referral_credit_queue() from public, anon, authenticated;
grant execute on function public.referral_credit_queue() to service_role;
