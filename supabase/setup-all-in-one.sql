-- RKVR database setup: run this whole file once in Supabase → SQL Editor → New query → Run.
-- It first removes any half-finished RKVR setup from an earlier attempt (this project has no
-- real data yet), then creates the tables, access rules and starting data.

drop trigger if exists on_auth_user_created on auth.users;
drop table if exists public.page_views, public.ad_campaigns, public.landing_pages, public.gifts, public.email_sends, public.drip_enrollments, public.drip_steps, public.drips, public.email_templates, public.leads, public.lead_partners, public.sms_log, public.hq_staff_spas, public.spa_waitlist, public.visits, public.team_invites, public.hq_items, public.hq_docs, public.audit_log, public.settings, public.feature_flags, public.campaigns,
  public.request_messages, public.service_requests, public.invoice_lines, public.invoices,
  public.order_items, public.prepaid_services, public.orders, public.products, public.booking_items,
  public.bookings, public.memberships, public.membership_plans, public.services, public.providers,
  public.spas, public.profiles cascade;
drop function if exists public.guard_booking_opens() cascade;
drop function if exists public.redeem_gift(text, text, uuid, text);
drop function if exists public.campaign_stats(), public.page_stats(), public.lead_attribution() cascade;
drop function if exists public.capture_lead(jsonb), public.sync_leads(), public.enroll_leads(), public.unsubscribe_lead(uuid);
drop function if exists public.sms_set_opt_in(text, boolean), public.guard_sms_markers() cascade;
drop function if exists public.is_hq(), public.my_spa_ids(), public.is_my_spa(uuid), public.is_my_client(uuid),
  public.member_services_used(uuid, date), public.handle_new_user(), public.guard_profile_update(),
  public.cancel_booking(uuid), public.my_membership_summary(), public.spa_busy(text, date), public.apply_team_invite(uuid, text), public.team_invite_added(),
  public.digits10(text), public.desk_spa(text), public.desk_today(text), public.desk_check_in(uuid, text, boolean),
  public.desk_walk_in(text, uuid[], text, text, text, text, boolean), public.desk_move(uuid, text, text), public.desk_waiver(uuid), public.client_check_in(uuid, boolean), public.join_waitlist(text, text), public.is_super(), public.is_hq_staff(), public.guard_spa_update() cascade;

-- RKVR core schema
-- One RKVR spa per Phenix Salon Suites location. Each spa is run by one operator
-- (a Wellness Pro) who rents 1–3 empty Phenix suites. Clients either hold an
-- RKVR Membership (12 services a month) or pay à la carte.
--
-- Roles (profiles.role):
--   client    – books, buys and manages their own account
--   operator  – runs one or more spas in RKVR Pro
--   hq_admin  – RKVR corporate, full access in RKVR HQ
--
-- Money is stored in cents. Times are timestamptz; each spa has its own time zone.

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- Profiles (one row per signed-in person)
-- ---------------------------------------------------------------------------
create table public.profiles (
  id            uuid primary key references auth.users (id) on delete cascade,
  role          text not null default 'client' check (role in ('client', 'operator', 'hq_admin')),
  full_name     text,
  email         text,
  phone         text,
  home_spa_id   uuid,
  sms_opt_in    boolean not null default false,
  email_opt_in  boolean not null default true,
  marketing_opt_out boolean not null default false,
  stripe_customer_id text unique,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Spas and what they offer
-- ---------------------------------------------------------------------------
create table public.spas (
  id              uuid primary key default gen_random_uuid(),
  slug            text not null unique,
  name            text not null,                 -- e.g. 'Mission Valley'
  market          text not null,                 -- e.g. 'San Diego'
  phenix_location text,                          -- the host Phenix Salon Suites location
  phenix_suites   text,                          -- e.g. '206–208'
  suite_count     int  not null default 1 check (suite_count between 1 and 3),
  address         text,
  city            text,
  state           text,
  zip             text,
  time_zone       text not null default 'America/Los_Angeles',
  lat             double precision,
  lng             double precision,
  hours           text,
  status          text not null default 'coming_soon'
                  check (status in ('interested', 'signed', 'buildout', 'coming_soon', 'open', 'paused', 'closed')),
  bookings_paused boolean not null default false,
  operator_id     uuid references public.profiles (id) on delete set null,
  rent_cycle      text not null default 'monthly' check (rent_cycle in ('monthly', 'weekly')),
  stripe_account_id text,                        -- Stripe Connect account of the operator
  created_at      timestamptz not null default now()
);

alter table public.profiles
  add constraint profiles_home_spa_fk foreign key (home_spa_id) references public.spas (id) on delete set null;

create table public.providers (
  id          uuid primary key default gen_random_uuid(),
  spa_id      uuid not null references public.spas (id) on delete cascade,
  profile_id  uuid references public.profiles (id) on delete set null,
  name        text not null,
  title       text,                              -- e.g. 'RN', 'NP'
  specialty   text,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

create table public.services (
  id          uuid primary key default gen_random_uuid(),
  spa_id      uuid not null references public.spas (id) on delete cascade,
  provider_id uuid references public.providers (id) on delete set null,
  name        text not null,
  category    text not null check (category in ('cryo', 'red', 'iv', 'tw', 'wl')),
  minutes     int  not null check (minutes > 0),
  price_cents int  not null check (price_cents >= 0),
  needs_review boolean not null default false,   -- e.g. IV drips need a provider review first
  active      boolean not null default true,
  sort        int not null default 0,
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Membership
-- ---------------------------------------------------------------------------
create table public.membership_plans (
  id                    text primary key,        -- e.g. 'rkvr'
  name                  text not null,
  price_cents           int  not null,           -- regular price
  founding_price_cents  int,                     -- locked-in price for founding members
  founding_cutoff       date,                    -- join by this date to get the founding price
  services_per_month    int  not null,
  stripe_price_id          text,
  stripe_founding_price_id text,
  active                boolean not null default true
);

create table public.memberships (
  id                 uuid primary key default gen_random_uuid(),
  client_id          uuid not null references public.profiles (id) on delete cascade,
  plan_id            text not null references public.membership_plans (id),
  home_spa_id        uuid references public.spas (id) on delete set null,
  rate_cents         int  not null,              -- what this member pays (founding or regular)
  is_founding        boolean not null default false,
  status             text not null default 'pending'
                     check (status in ('pending', 'active', 'past_due', 'paused', 'canceled')),
  current_period_start date,
  current_period_end   date,
  stripe_subscription_id text unique,
  started_at         timestamptz,
  canceled_at        timestamptz,
  created_at         timestamptz not null default now()
);
create unique index memberships_one_live_per_client
  on public.memberships (client_id) where status in ('pending', 'active', 'past_due', 'paused');

-- ---------------------------------------------------------------------------
-- Bookings: up to 3 services per visit, in the client's order
-- ---------------------------------------------------------------------------
create table public.bookings (
  id            uuid primary key default gen_random_uuid(),
  client_id     uuid not null references public.profiles (id) on delete cascade,
  spa_id        uuid not null references public.spas (id),
  starts_at     timestamptz not null,
  repeat        text not null default 'once' check (repeat in ('once', 'weekly', 'monthly')),
  repeat_until  date,
  pay_method    text not null check (pay_method in ('member', 'card', 'prepaid')),
  status        text not null default 'booked'
                check (status in ('pending_payment', 'booked', 'checked_in', 'completed', 'canceled', 'no_show')),
  deposit_cents int not null default 0,
  balance_cents int not null default 0,
  stripe_payment_intent_id text,
  note          text,
  canceled_at   timestamptz,
  created_at    timestamptz not null default now()
);
create index bookings_spa_time on public.bookings (spa_id, starts_at);
create index bookings_client on public.bookings (client_id, starts_at);

create table public.booking_items (
  id          uuid primary key default gen_random_uuid(),
  booking_id  uuid not null references public.bookings (id) on delete cascade,
  service_id  uuid not null references public.services (id),
  provider_id uuid references public.providers (id),
  position    int  not null check (position between 1 and 3),
  starts_at   timestamptz not null,
  minutes     int  not null,
  price_cents int  not null,
  uses_member_service boolean not null default false,
  unique (booking_id, position)
);

-- À la carte services bought ahead (from the website cart), booked later
create table public.prepaid_services (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid not null references public.profiles (id) on delete cascade,
  service_id  uuid not null references public.services (id),
  order_id    uuid,
  status      text not null default 'available' check (status in ('available', 'booked', 'used', 'refunded')),
  booking_id  uuid references public.bookings (id) on delete set null,
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Shop
-- ---------------------------------------------------------------------------
create table public.products (
  id          text primary key,                  -- e.g. 'b12'
  name        text not null,
  subtitle    text,
  category    text not null check (category in ('weightLoss', 'skin', 'supplements', 'beauty')),
  price_cents int  not null,
  wholesale_cents int,
  rx          boolean not null default false,
  image       text,
  active      boolean not null default true,
  sort        int not null default 0
);

create table public.orders (
  id           uuid primary key default gen_random_uuid(),
  number       text unique,
  client_id    uuid references public.profiles (id) on delete set null,
  spa_id       uuid references public.spas (id),   -- set for wholesale supply orders
  kind         text not null default 'retail' check (kind in ('retail', 'supply')),
  status       text not null default 'pending_payment'
               check (status in ('pending_payment', 'paid', 'provider_review', 'processing', 'shipped', 'delivered', 'canceled', 'refunded')),
  total_cents  int not null default 0,
  ship_to      jsonb,
  stripe_payment_intent_id text,
  created_at   timestamptz not null default now()
);

create table public.order_items (
  id          uuid primary key default gen_random_uuid(),
  order_id    uuid not null references public.orders (id) on delete cascade,
  product_id  text references public.products (id),
  service_id  uuid references public.services (id),
  plan_id     text references public.membership_plans (id),
  name        text not null,
  qty         int not null default 1,
  price_cents int not null
);

alter table public.prepaid_services
  add constraint prepaid_order_fk foreign key (order_id) references public.orders (id) on delete set null;

-- ---------------------------------------------------------------------------
-- Rent: Phenix suites used by each spa
-- ---------------------------------------------------------------------------
create table public.invoices (
  id           uuid primary key default gen_random_uuid(),
  spa_id       uuid not null references public.spas (id) on delete cascade,
  number       text not null unique,
  cycle        text not null check (cycle in ('monthly', 'weekly')),
  period_start date not null,
  period_end   date not null,
  due_date     date not null,
  total_cents  int  not null default 0,
  status       text not null default 'open' check (status in ('draft', 'open', 'paid', 'overdue', 'void')),
  paid_at      timestamptz,
  paid_method  text check (paid_method in ('ach', 'card')),
  stripe_invoice_id text,
  created_at   timestamptz not null default now()
);

create table public.invoice_lines (
  id          uuid primary key default gen_random_uuid(),
  invoice_id  uuid not null references public.invoices (id) on delete cascade,
  description text not null,
  detail      text,
  amount_cents int not null
);

-- ---------------------------------------------------------------------------
-- Service requests (repairs) between operators and RKVR
-- ---------------------------------------------------------------------------
create table public.service_requests (
  id          uuid primary key default gen_random_uuid(),
  number      text unique,
  spa_id      uuid not null references public.spas (id) on delete cascade,
  created_by  uuid references public.profiles (id) on delete set null,
  kind        text not null check (kind in ('plumbing', 'electrical', 'hvac', 'access', 'other')),
  title       text not null,
  note        text,
  urgency     text not null default 'routine' check (urgency in ('routine', 'soon', 'blocking')),
  status      text not null default 'open' check (status in ('open', 'scheduled', 'in_progress', 'done')),
  eta         text,
  photo_path  text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table public.request_messages (
  id          uuid primary key default gen_random_uuid(),
  request_id  uuid not null references public.service_requests (id) on delete cascade,
  author_id   uuid references public.profiles (id) on delete set null,
  from_rkvr   boolean not null default false,
  body        text not null,
  status      text check (status in ('open', 'scheduled', 'in_progress', 'done')),
  eta         text,
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Marketing
-- ---------------------------------------------------------------------------
create table public.campaigns (
  id           uuid primary key default gen_random_uuid(),
  spa_id       uuid references public.spas (id) on delete cascade,   -- null = network campaign from HQ
  created_by   uuid references public.profiles (id) on delete set null,
  name         text not null,
  channel      text not null check (channel in ('text', 'email', 'push')),
  audience     jsonb not null default '{}'::jsonb,
  body         text not null,
  email        jsonb,
  offer        jsonb,
  status       text not null default 'draft' check (status in ('draft', 'scheduled', 'sending', 'sent', 'blocked', 'canceled')),
  blocked_reason text,
  scheduled_at timestamptz,
  sent_at      timestamptz,
  stats        jsonb not null default '{}'::jsonb,
  created_at   timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- HQ controls
-- ---------------------------------------------------------------------------
create table public.feature_flags (
  key        text primary key,
  enabled    boolean not null,
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);

create table public.settings (
  key        text primary key,
  value      jsonb not null,
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);

create table public.audit_log (
  id         bigint generated always as identity primary key,
  actor_id   uuid references public.profiles (id) on delete set null,
  action     text not null,
  detail     jsonb,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Helper functions (security definer so policies can call them without recursion)
-- ---------------------------------------------------------------------------
create or replace function public.is_hq() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'hq_admin');
$$;

create or replace function public.my_spa_ids() returns setof uuid
language sql stable security definer set search_path = public as $$
  select id from public.spas where operator_id = auth.uid();
$$;

create or replace function public.is_my_spa(spa uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.spas where id = spa and operator_id = auth.uid());
$$;

-- Clients who have booked at, or call home, a spa the current operator runs
create or replace function public.is_my_client(client uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.bookings b where b.client_id = client and b.spa_id in (select public.my_spa_ids()))
      or exists (select 1 from public.profiles p where p.id = client and p.home_spa_id in (select public.my_spa_ids()));
$$;

-- Member services used in the calendar month containing `day`
create or replace function public.member_services_used(client uuid, day date default current_date) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int
  from public.booking_items i
  join public.bookings b on b.id = i.booking_id
  where b.client_id = client
    and (client = auth.uid() or public.is_hq() or public.is_my_client(client)
         or coalesce(current_setting('request.jwt.claims', true)::json ->> 'role', '') = 'service_role')
    and i.uses_member_service
    and b.status not in ('canceled')
    and date_trunc('month', i.starts_at) = date_trunc('month', day::timestamptz);
$$;

-- New sign-ups get a client profile automatically
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, phone, full_name)
  values (new.id, new.email, new.phone, coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name'))
  on conflict (id) do nothing;
  return new;
end;
$$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- People can edit their own profile, but only HQ can change roles or Stripe IDs
create or replace function public.guard_profile_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- auth.uid() is null when run from the SQL editor or a server job: allowed
  if auth.uid() is not null and not public.is_hq()
     and coalesce(current_setting('request.jwt.claims', true)::json ->> 'role', '') <> 'service_role' then
    new.role := old.role;
    new.stripe_customer_id := old.stripe_customer_id;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger profiles_guard before update on public.profiles
  for each row execute function public.guard_profile_update();

-- ---------------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------------
alter table public.profiles          enable row level security;
alter table public.spas              enable row level security;
alter table public.providers         enable row level security;
alter table public.services          enable row level security;
alter table public.membership_plans  enable row level security;
alter table public.memberships       enable row level security;
alter table public.bookings          enable row level security;
alter table public.booking_items     enable row level security;
alter table public.prepaid_services  enable row level security;
alter table public.products          enable row level security;
alter table public.orders            enable row level security;
alter table public.order_items       enable row level security;
alter table public.invoices          enable row level security;
alter table public.invoice_lines     enable row level security;
alter table public.service_requests  enable row level security;
alter table public.request_messages  enable row level security;
alter table public.campaigns         enable row level security;
alter table public.feature_flags     enable row level security;
alter table public.settings          enable row level security;
alter table public.audit_log         enable row level security;

-- Public catalog: anyone (including the website, signed out) can read
create policy "catalog read spas"     on public.spas             for select using (true);
create policy "catalog read providers" on public.providers       for select using (active or public.is_hq() or public.is_my_spa(spa_id));
create policy "catalog read services" on public.services         for select using (active or public.is_hq() or public.is_my_spa(spa_id));
create policy "catalog read plans"    on public.membership_plans for select using (true);
create policy "catalog read products" on public.products         for select using (active or public.is_hq());
create policy "flags read"            on public.feature_flags    for select using (true);
create policy "settings read"         on public.settings         for select using (true);

-- HQ manages the catalog and controls
create policy "hq writes spas"      on public.spas             for all using (public.is_hq()) with check (public.is_hq());
create policy "hq writes providers" on public.providers        for all using (public.is_hq()) with check (public.is_hq());
create policy "hq writes services"  on public.services         for all using (public.is_hq()) with check (public.is_hq());
create policy "hq writes plans"     on public.membership_plans for all using (public.is_hq()) with check (public.is_hq());
create policy "hq writes products"  on public.products         for all using (public.is_hq()) with check (public.is_hq());
create policy "hq writes flags"     on public.feature_flags    for all using (public.is_hq()) with check (public.is_hq());
create policy "hq writes settings"  on public.settings         for all using (public.is_hq()) with check (public.is_hq());
create policy "hq reads audit"      on public.audit_log        for select using (public.is_hq());
create policy "hq writes audit"     on public.audit_log        for insert with check (public.is_hq() and actor_id = auth.uid());

-- Operators keep their own spa's team and menu up to date
create policy "operator updates own spa" on public.spas for update using (public.is_my_spa(id)) with check (public.is_my_spa(id));
create policy "operator manages providers" on public.providers for all using (public.is_my_spa(spa_id)) with check (public.is_my_spa(spa_id));
create policy "operator manages services"  on public.services  for all using (public.is_my_spa(spa_id)) with check (public.is_my_spa(spa_id));

-- Profiles
create policy "own profile read"   on public.profiles for select using (id = auth.uid());
create policy "own profile update" on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());
create policy "hq profiles"        on public.profiles for all using (public.is_hq()) with check (public.is_hq());
create policy "operator reads clients" on public.profiles for select using (public.is_my_client(id));

-- Memberships: changed only by HQ and by the Stripe webhook (service role)
create policy "own membership read"      on public.memberships for select using (client_id = auth.uid());
create policy "operator membership read" on public.memberships for select using (public.is_my_client(client_id));
create policy "hq memberships"           on public.memberships for all using (public.is_hq()) with check (public.is_hq());

-- Bookings: clients create and see their own; operators run their spa's; HQ sees all.
-- Clients cancel through cancel_booking() so they can't change payment fields.
create policy "client reads own bookings"   on public.bookings for select using (client_id = auth.uid());
create policy "client creates own bookings" on public.bookings for insert
  with check (client_id = auth.uid() and status in ('pending_payment', 'booked'));
create policy "operator spa bookings" on public.bookings for all using (public.is_my_spa(spa_id)) with check (public.is_my_spa(spa_id));
create policy "hq bookings"           on public.bookings for all using (public.is_hq()) with check (public.is_hq());

create policy "booking items read" on public.booking_items for select using (
  exists (select 1 from public.bookings b where b.id = booking_id
          and (b.client_id = auth.uid() or public.is_my_spa(b.spa_id) or public.is_hq())));
create policy "client adds items to own booking" on public.booking_items for insert with check (
  exists (select 1 from public.bookings b where b.id = booking_id and b.client_id = auth.uid() and b.status in ('pending_payment', 'booked')));
create policy "operator or hq items" on public.booking_items for all using (
  exists (select 1 from public.bookings b where b.id = booking_id and (public.is_my_spa(b.spa_id) or public.is_hq())))
  with check (exists (select 1 from public.bookings b where b.id = booking_id and (public.is_my_spa(b.spa_id) or public.is_hq())));

create policy "own prepaid read" on public.prepaid_services for select using (client_id = auth.uid());
create policy "hq prepaid"       on public.prepaid_services for all using (public.is_hq()) with check (public.is_hq());

-- Orders: created by checkout (service role); clients read their own
create policy "own orders read"      on public.orders for select using (client_id = auth.uid());
create policy "operator supply orders" on public.orders for select using (kind = 'supply' and public.is_my_spa(spa_id));
create policy "hq orders"            on public.orders for all using (public.is_hq()) with check (public.is_hq());
create policy "order items read" on public.order_items for select using (
  exists (select 1 from public.orders o where o.id = order_id
          and (o.client_id = auth.uid() or (o.kind = 'supply' and public.is_my_spa(o.spa_id)) or public.is_hq())));
create policy "hq order items" on public.order_items for all using (public.is_hq()) with check (public.is_hq());

-- Rent invoices: operators see their own; HQ manages
create policy "operator invoices read" on public.invoices for select using (public.is_my_spa(spa_id));
create policy "hq invoices"            on public.invoices for all using (public.is_hq()) with check (public.is_hq());
create policy "invoice lines read" on public.invoice_lines for select using (
  exists (select 1 from public.invoices v where v.id = invoice_id and (public.is_my_spa(v.spa_id) or public.is_hq())));
create policy "hq invoice lines" on public.invoice_lines for all using (public.is_hq()) with check (public.is_hq());

-- Service requests
create policy "operator requests read"   on public.service_requests for select using (public.is_my_spa(spa_id));
create policy "operator requests create" on public.service_requests for insert with check (public.is_my_spa(spa_id) and created_by = auth.uid());
create policy "hq requests"              on public.service_requests for all using (public.is_hq()) with check (public.is_hq());
create policy "request messages read" on public.request_messages for select using (
  exists (select 1 from public.service_requests r where r.id = request_id and (public.is_my_spa(r.spa_id) or public.is_hq())));
create policy "operator replies" on public.request_messages for insert with check (
  author_id = auth.uid() and not from_rkvr
  and exists (select 1 from public.service_requests r where r.id = request_id and public.is_my_spa(r.spa_id)));
create policy "hq replies" on public.request_messages for insert with check (public.is_hq() and author_id = auth.uid());

-- Campaigns
create policy "operator campaigns" on public.campaigns for all
  using (spa_id is not null and public.is_my_spa(spa_id))
  with check (spa_id is not null and public.is_my_spa(spa_id) and status in ('draft', 'scheduled', 'canceled'));
create policy "hq campaigns" on public.campaigns for all using (public.is_hq()) with check (public.is_hq());

-- ---------------------------------------------------------------------------
-- Actions clients can take safely
-- ---------------------------------------------------------------------------
create or replace function public.cancel_booking(booking uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.bookings
     set status = 'canceled', canceled_at = now()
   where id = booking
     and client_id = auth.uid()
     and status in ('pending_payment', 'booked');
  if not found then
    raise exception 'Booking not found or can no longer be canceled';
  end if;
end;
$$;

-- What a signed-in member has left this month
create or replace function public.my_membership_summary() returns table (
  plan_name text, rate_cents int, is_founding boolean, status text,
  services_per_month int, used int, remaining int, period_end date)
language sql stable security definer set search_path = public as $$
  select p.name, m.rate_cents, m.is_founding, m.status, p.services_per_month,
         public.member_services_used(m.client_id),
         greatest(0, p.services_per_month - public.member_services_used(m.client_id)),
         m.current_period_end
  from public.memberships m
  join public.membership_plans p on p.id = m.plan_id
  where m.client_id = auth.uid() and m.status in ('active', 'past_due', 'paused')
  limit 1;
$$;

-- ---------------------------------------------------------------------------
-- Grants (Supabase applies RLS on top of these)
-- ---------------------------------------------------------------------------
grant select on public.spas, public.providers, public.services, public.membership_plans,
  public.products, public.feature_flags, public.settings to anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to authenticated, service_role;
grant execute on function public.cancel_booking(uuid), public.my_membership_summary(),
  public.member_services_used(uuid, date), public.is_hq(), public.my_spa_ids(),
  public.is_my_spa(uuid), public.is_my_client(uuid) to authenticated;
revoke execute on function public.member_services_used(uuid, date) from anon;

-- RKVR starting data: the first spa, the coming-soon spas, the service menu,
-- the membership plan, shop products and HQ defaults.
-- Prices are the current menu from the website and apps; change them in RKVR HQ
-- or here before launch. No sample clients or providers are created.

-- Spas -----------------------------------------------------------------------
insert into public.spas (slug, name, market, phenix_location, phenix_suites, suite_count, address, city, state, zip,
                         time_zone, lat, lng, hours, status)
values
  ('mission-valley', 'Mission Valley', 'San Diego', 'Phenix Salon Suites Mission Valley', '206', 1,
   '1640 Camino Del Rio N, Ste 206', 'San Diego', 'CA', '92108', 'America/Los_Angeles', 32.7695, -117.1530,
   'Mon–Sat 8 AM–8 PM · Sun 10 AM–6 PM', 'open'),
  ('austin-domain', 'The Domain', 'Austin', null, null, 1, null, 'Austin', 'TX', null, 'America/Chicago', 30.402, -97.725, null, 'coming_soon'),
  ('austin-soco', 'South Congress', 'Austin', null, null, 1, null, 'Austin', 'TX', null, 'America/Chicago', 30.247, -97.750, null, 'coming_soon'),
  ('dallas-uptown', 'Uptown', 'Dallas', null, null, 1, null, 'Dallas', 'TX', null, 'America/Chicago', 32.800, -96.801, null, 'coming_soon');

-- Mission Valley menu ------------------------------------------------------------
insert into public.services (spa_id, name, category, minutes, price_cents, needs_review, sort)
select s.id, m.name, m.category, m.minutes, m.price_cents, m.needs_review, m.sort
from public.spas s,
(values
  ('Whole-Body Cryotherapy',       'cryo', 15,  4500, false, 10),
  ('Localized Cryotherapy',        'cryo', 20,  4000, false, 11),
  ('Cryo + Compression',           'cryo', 45,  7900, false, 12),
  ('Full-Body Red Light',          'red',  20,  4900, false, 20),
  ('Red Light + Infrared Sauna',   'red',  40,  6900, false, 21),
  ('Red Light + Compression',      'red',  40,  7500, false, 22),
  ('Myers’ Cocktail',              'iv',   45, 19900, true,  30),
  ('Immunity Defense Drip',        'iv',   45, 18900, true,  31),
  ('Hydration and Hangover Drip',  'iv',   40, 15900, true,  32),
  ('Energy and Recovery Drip',     'iv',   45, 18900, true,  33),
  ('NAD+ Therapy',                 'iv',  120, 39900, true,  34),
  ('Beauty and Glow Drip',         'iv',   45, 21900, true,  35),
  ('B12 Shot',                     'iv',   15,  3500, false, 36),
  ('Weight Loss Consult',          'wl',   30,  9500, true,  40),
  ('Weight Loss Check-in',         'wl',   20,  4500, false, 41),
  ('TeleWellness Video Visit',     'tw',   20,  4500, false, 50)
) as m(name, category, minutes, price_cents, needs_review, sort)
where s.slug = 'mission-valley';

-- Membership -----------------------------------------------------------------
insert into public.membership_plans (id, name, price_cents, founding_price_cents, founding_cutoff, services_per_month)
values ('rkvr', 'RKVR Membership', 12900, 9900, '2026-12-31', 12);

-- Shop -----------------------------------------------------------------------
insert into public.products (id, name, subtitle, category, price_cents, wholesale_cents, rx, image, sort) values
  ('glp1', 'GLP-1 Program',          'Semaglutide · 4 weeks',  'weightLoss',  24900, 12900, true,  'glp1.webp', 10),
  ('tirz', 'Tirzepatide Program',    'Compounded · 4 weeks',   'weightLoss',  32900, 15900, true,  'tirz.webp', 11),
  ('ret',  'Retinol 0.5 Serum',      '30 ml',                  'skin',         6800,  3100, false, 'ret.webp',  20),
  ('eye',  'Brightening Eye Cream',  '15 ml',                  'skin',         6400,  2900, false, 'eye.webp',  21),
  ('nad',  'NAD+ Injectable',        '100 mg · 10 doses',      'supplements', 18900,  9600, true,  'nad.webp',  30),
  ('b12',  'B12 + MIC Shots',        '4 shots',                'supplements',  7500,  2400, false, 'b12.webp',  31),
  ('lash', 'Lash + Brow Serum',      'Growth serum · 4 ml',    'beauty',       5800,  2400, false, 'lash.webp', 40),
  ('lip',  'Lip Treatment',          'Overnight · 15 ml',      'beauty',       3200,  1200, false, 'lip.webp',  41);

-- HQ feature switches (all on except where noted) ----------------------------------
insert into public.feature_flags (key, enabled) values
  ('booking', true), ('textToBook', true), ('care', true),
  ('memberCredits', true), ('wallet', true), ('payWithCredits', true), ('creditCheckin', true),
  ('shop', true), ('catWeightLoss', true), ('catSkin', true), ('catSupplements', true), ('catBeauty', true),
  ('rent', true), ('rentAch', true), ('rentCard', true), ('rentAutopay', true), ('rentWeekly', true),
  ('supply', true), ('tap', true), ('marketing', true), ('requests', true),
  ('slots', true), ('promo', true), ('winback', true), ('news', true);

-- HQ settings ----------------------------------------------------------------------
insert into public.settings (key, value) values
  ('membership', '{"planPrice": 99, "regularPrice": 129, "servicesPerMonth": 12, "foundingCutoff": "2026-12-31"}'),
  ('payments',   '{"depositCents": 4000, "cardFeePct": 3, "operatorPayoutPerMemberServiceCents": 1200}'),
  ('marketing',  '{"perWeek": 2, "maxDiscount": 20, "quietStart": "21:00", "quietEnd": "09:00", "chText": true, "chPush": true, "chEmail": true, "approvePromos": false, "tplSlots": true, "tplPromo": true, "tplWinback": true, "tplNews": true}');

-- Storage for the RKVR HQ dashboard's own state: feature switches, settings,
-- paused spas, hidden products, recommendation history, request replies, the
-- change log and sent campaigns. Only HQ staff can read or write it.
-- Switches and settings are also copied into feature_flags and settings,
-- which the apps read.

create table if not exists public.hq_docs (
  path       text primary key,                 -- e.g. 'config/features'
  data       jsonb not null default '{}'::jsonb,
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);

create table if not exists public.hq_items (
  id         uuid primary key default gen_random_uuid(),
  collection text not null,                    -- e.g. 'campaigns'
  data       jsonb not null,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists hq_items_collection_time on public.hq_items (collection, created_at desc);

alter table public.hq_docs  enable row level security;
alter table public.hq_items enable row level security;

drop policy if exists "hq docs" on public.hq_docs;
drop policy if exists "hq items" on public.hq_items;
create policy "hq docs"  on public.hq_docs  for all using (public.is_hq()) with check (public.is_hq());
create policy "hq items" on public.hq_items for all using (public.is_hq()) with check (public.is_hq());

grant select, insert, update, delete on public.hq_docs, public.hq_items to authenticated;
grant all on public.hq_docs, public.hq_items to service_role;
-- Client sign-up and booking support for the website and client app.

-- 1. New accounts: copy the details given at sign-up (name, mobile, text opt-in,
--    home spa) from the sign-in request into the profile.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into public.profiles (id, email, phone, full_name, sms_opt_in, home_spa_id)
  values (
    new.id,
    new.email,
    coalesce(nullif(meta ->> 'phone', ''), new.phone),
    coalesce(nullif(meta ->> 'full_name', ''), nullif(meta ->> 'name', '')),
    coalesce((meta ->> 'sms_opt_in')::boolean, false),
    (select id from public.spas where slug = meta ->> 'home_spa')
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

-- 2. Busy times at a spa on one day, so booking can grey out taken slots without
--    revealing who booked. Includes weekly and monthly repeats.
drop function if exists public.spa_busy(text, date);
create or replace function public.spa_busy(spa_slug text, day date)
returns table (starts_at timestamptz, minutes int, category text)
language sql stable security definer set search_path = public as $$
  with s as (select id, time_zone from public.spas where slug = spa_slug),
  b as (
    select bk.id, bk.repeat, bk.repeat_until, (bk.starts_at at time zone s.time_zone) as local_start, s.time_zone
    from public.bookings bk join s on s.id = bk.spa_id
    where bk.status in ('pending_payment', 'booked', 'checked_in')
  ),
  hits as (
    select b.id, b.time_zone,
           ((day + (b.local_start::time)) - b.local_start) as shift
    from b
    where b.local_start::date <= day
      and (b.repeat_until is null or day <= b.repeat_until)
      and (
        (b.repeat = 'once' and b.local_start::date = day)
        or (b.repeat = 'weekly' and (day - b.local_start::date) % 7 = 0)
        or (b.repeat = 'monthly' and extract(day from b.local_start) = extract(day from day))
      )
  )
  select ((i.starts_at at time zone h.time_zone) + h.shift) at time zone h.time_zone, i.minutes, sv.category
  from hits h
  join public.booking_items i on i.booking_id = h.id
  join public.services sv on sv.id = i.service_id;
$$;
grant execute on function public.spa_busy(text, date) to anon, authenticated;

-- Team invites from the HQ dashboard.
-- HQ adds an email with a role (HQ staff or spa operator, with a spa). When that
-- person signs in for the first time, or right away if they already have an
-- account, they get that role. No SQL needed for each new team member.

create table if not exists public.team_invites (
  email       text primary key check (email = lower(email)),
  role        text not null check (role in ('hq_admin', 'operator')),
  spa_id      uuid references public.spas (id) on delete set null,
  invited_by  uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),
  accepted_at timestamptz
);

alter table public.team_invites enable row level security;
drop policy if exists "hq team invites" on public.team_invites;
create policy "hq team invites" on public.team_invites for all using (public.is_hq()) with check (public.is_hq());
grant select, insert, update, delete on public.team_invites to authenticated;
grant all on public.team_invites to service_role;

-- Give a profile the role waiting for its email, if any
create or replace function public.apply_team_invite(p_id uuid, p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare
  inv public.team_invites;
begin
  select * into inv from public.team_invites where email = lower(p_email) and accepted_at is null;
  if not found then return; end if;
  update public.profiles set role = inv.role where id = p_id;
  if inv.role = 'operator' and inv.spa_id is not null then
    update public.spas set operator_id = p_id where id = inv.spa_id;
  end if;
  update public.team_invites set accepted_at = now() where email = inv.email;
end;
$$;

-- New accounts: create the profile (as before), then apply any waiting invite
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into public.profiles (id, email, phone, full_name, sms_opt_in, home_spa_id)
  values (
    new.id,
    new.email,
    coalesce(nullif(meta ->> 'phone', ''), new.phone),
    coalesce(nullif(meta ->> 'full_name', ''), nullif(meta ->> 'name', '')),
    coalesce((meta ->> 'sms_opt_in')::boolean, false),
    (select id from public.spas where slug = meta ->> 'home_spa')
  )
  on conflict (id) do nothing;
  if new.email is not null then
    perform public.apply_team_invite(new.id, new.email);
  end if;
  return new;
end;
$$;

-- Someone who already has an account gets the role as soon as HQ adds them
create or replace function public.team_invite_added() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  pid uuid;
begin
  select id into pid from public.profiles where lower(email) = new.email limit 1;
  if pid is not null then
    perform public.apply_team_invite(pid, new.email);
  end if;
  return null;
end;
$$;
drop trigger if exists team_invite_added on public.team_invites;
create trigger team_invite_added after insert or update of role, spa_id on public.team_invites
  for each row when (new.accepted_at is null) execute function public.team_invite_added();

-- Unlimited membership, the combined menu, and the front-desk Check-In.
--
-- 1. RKVR Membership becomes unlimited: $99/mo founding (join by Dec 31, 2026), $129 after.
--    Each service says whether membership covers it (services.member_included).
-- 2. Adds Compression Therapy and Massage Chair to the menu.
-- 3. Visits: one row per person who arrives at the desk, from a booking or as a walk-in.
--    The Check-In iPad (signed in as the spa's operator or HQ) reads and moves these.

-- 1. Unlimited membership ------------------------------------------------------
alter table public.membership_plans alter column services_per_month drop not null;  -- null = unlimited
update public.membership_plans set name = 'RKVR Unlimited', services_per_month = null where id = 'rkvr';

alter table public.services add column if not exists member_included boolean not null default true;

-- 2. Combined menu --------------------------------------------------------------
alter table public.services drop constraint if exists services_category_check;
alter table public.services add constraint services_category_check
  check (category in ('cryo', 'red', 'comp', 'chair', 'iv', 'tw', 'wl'));

-- Recovery services are covered by membership; drips, weight loss and video visits are paid per visit
update public.services set member_included = (category in ('cryo', 'red', 'comp', 'chair'));

insert into public.services (spa_id, name, category, minutes, price_cents, needs_review, sort, member_included)
select s.id, m.name, m.category, m.minutes, m.price_cents, false, m.sort, true
from public.spas s,
(values ('Compression Therapy', 'comp', 30, 3900, 25), ('Massage Chair', 'chair', 20, 2500, 26))
  as m(name, category, minutes, price_cents, sort)
where s.slug = 'mission-valley'
  and not exists (select 1 from public.services x where x.spa_id = s.id and x.category = m.category);

create or replace function public.my_membership_summary() returns table (
  plan_name text, rate_cents int, is_founding boolean, status text,
  services_per_month int, used int, remaining int, period_end date)
language sql stable security definer set search_path = public as $$
  select p.name, m.rate_cents, m.is_founding, m.status, p.services_per_month,
         public.member_services_used(m.client_id),
         case when p.services_per_month is null then null
              else greatest(0, p.services_per_month - public.member_services_used(m.client_id)) end,
         m.current_period_end
  from public.memberships m
  join public.membership_plans p on p.id = m.plan_id
  where m.client_id = auth.uid() and m.status in ('active', 'past_due', 'paused')
  limit 1;
$$;

-- 3. Visits and the waiver ----------------------------------------------------------
alter table public.profiles add column if not exists waiver_signed_at timestamptz;

create table if not exists public.visits (
  id            uuid primary key default gen_random_uuid(),
  spa_id        uuid not null references public.spas (id) on delete cascade,
  day           date not null,                         -- the spa's local date
  booking_id    uuid references public.bookings (id) on delete set null,
  client_id     uuid references public.profiles (id) on delete set null,
  guest_name    text,                                  -- walk-ins without an account
  guest_phone   text,
  service_ids   uuid[] not null default '{}',          -- walk-ins; booked visits use booking_items
  pay           text not null default 'alacarte' check (pay in ('member', 'alacarte', 'join')),
  amount_cents  int not null default 0,                -- à la carte total
  status        text not null default 'checked_in' check (status in ('checked_in', 'in_room', 'done', 'no_show')),
  source        text not null default 'desk' check (source in ('desk', 'kiosk')),
  waiver_at     timestamptz,                           -- guests sign per visit
  paid_at       timestamptz,
  paid_how      text check (paid_how in ('reader', 'desk', 'online')),
  note          text,
  checked_in_at timestamptz not null default now(),
  in_room_at    timestamptz,
  done_at       timestamptz,
  unique (booking_id, day)
);
create index if not exists visits_spa_day on public.visits (spa_id, day);

alter table public.visits enable row level security;
drop policy if exists "desk visits" on public.visits;
create policy "desk visits" on public.visits for all
  using (public.is_my_spa(spa_id) or public.is_hq()) with check (public.is_my_spa(spa_id) or public.is_hq());
drop policy if exists "own visits read" on public.visits;
create policy "own visits read" on public.visits for select using (client_id = auth.uid());
grant select, insert, update, delete on public.visits to authenticated;
grant all on public.visits to service_role;

create or replace function public.digits10(p text) returns text
language sql immutable as $$ select right(regexp_replace(coalesce(p, ''), '\D', '', 'g'), 10) $$;

create or replace function public.desk_spa(spa_slug text) returns public.spas
language plpgsql stable security definer set search_path = public as $$
declare s public.spas;
begin
  select * into s from public.spas where slug = spa_slug;
  if not found then raise exception 'Unknown spa'; end if;
  if not (public.is_hq() or public.is_my_spa(s.id)) then raise exception 'Not allowed at this spa'; end if;
  return s;
end;
$$;

-- Everything the desk needs for today: booked visits (including repeats) and walk-ins
create or replace function public.desk_today(spa_slug text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  s public.spas := public.desk_spa(spa_slug);
  today date := (now() at time zone s.time_zone)::date;
  out jsonb;
begin
  with b as (
    select bk.*, (bk.starts_at at time zone s.time_zone) as local_start
    from public.bookings bk
    where bk.spa_id = s.id and bk.status in ('booked', 'checked_in', 'completed')
  ), occ as (
    select b.*, ((today + b.local_start::time) at time zone s.time_zone) as occ_start,
           ((today + b.local_start::time) - b.local_start) as shift
    from b
    where b.local_start::date <= today and (b.repeat_until is null or today <= b.repeat_until)
      and ((b.repeat = 'once' and b.local_start::date = today)
        or (b.repeat = 'weekly' and (today - b.local_start::date) % 7 = 0)
        or (b.repeat = 'monthly' and extract(day from b.local_start) = extract(day from today)))
  ), booked as (
    select jsonb_build_object(
      'key', 'b:' || o.id, 'booking_id', o.id, 'visit_id', v.id,
      'starts_at', o.occ_start, 'name', coalesce(p.full_name, p.email, 'Client'),
      'phone', public.digits10(p.phone),
      'pay', case when v.pay is not null then v.pay when m.id is not null or o.pay_method = 'member' then 'member' else 'alacarte' end,
      'status', coalesce(v.status, 'booked'), 'source', v.source,
      'waiver', p.waiver_signed_at is not null,
      'first_visit', not exists (select 1 from public.visits pv where pv.client_id = o.client_id and pv.status = 'done'),
      'paid', v.paid_at is not null, 'note', o.note,
      'items', (select jsonb_agg(jsonb_build_object('service_id', i.service_id, 'name', sv.name, 'category', sv.category,
                  'minutes', i.minutes, 'price_cents', i.price_cents, 'member_included', sv.member_included,
                  'starts_at', ((i.starts_at at time zone s.time_zone) + o.shift) at time zone s.time_zone) order by i.position)
                from public.booking_items i join public.services sv on sv.id = i.service_id where i.booking_id = o.id)
    ) as j, o.occ_start as t
    from occ o
    join public.profiles p on p.id = o.client_id
    left join public.visits v on v.booking_id = o.id and v.day = today
    left join public.memberships m on m.client_id = o.client_id and m.status in ('active', 'past_due')
  ), walk as (
    select jsonb_build_object(
      'key', 'v:' || v.id, 'booking_id', null, 'visit_id', v.id, 'starts_at', v.checked_in_at, 'walk_in', true,
      'name', coalesce(p.full_name, v.guest_name, 'Walk-in'), 'phone', public.digits10(coalesce(p.phone, v.guest_phone)),
      'pay', v.pay, 'status', v.status, 'source', v.source, 'waiver', true, 'first_visit', false,
      'paid', v.paid_at is not null, 'note', v.note,
      'items', (select jsonb_agg(jsonb_build_object('service_id', sv.id, 'name', sv.name, 'category', sv.category,
                  'minutes', sv.minutes, 'price_cents', sv.price_cents, 'member_included', sv.member_included) order by u.ord)
                from unnest(v.service_ids) with ordinality u(sid, ord) join public.services sv on sv.id = u.sid)
    ) as j, v.checked_in_at as t
    from public.visits v left join public.profiles p on p.id = v.client_id
    where v.spa_id = s.id and v.day = today and v.booking_id is null
  )
  select jsonb_build_object('spa', jsonb_build_object('id', s.id, 'slug', s.slug, 'name', s.name, 'time_zone', s.time_zone),
    'day', today, 'visits', coalesce((select jsonb_agg(j order by t) from (select * from booked union all select * from walk) x), '[]'::jsonb))
  into out;
  return out;
end;
$$;

-- Check in a booked visit (from the desk or the client side of the iPad)
create or replace function public.desk_check_in(p_booking uuid, p_source text default 'desk', p_waiver boolean default false)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  bk public.bookings; s public.spas; today date; vid uuid; mem boolean;
begin
  select * into bk from public.bookings where id = p_booking;
  if not found then raise exception 'Booking not found'; end if;
  select * into s from public.spas where id = bk.spa_id;
  perform public.desk_spa(s.slug);
  today := (now() at time zone s.time_zone)::date;
  if p_waiver then update public.profiles set waiver_signed_at = coalesce(waiver_signed_at, now()) where id = bk.client_id; end if;
  select exists (select 1 from public.memberships where client_id = bk.client_id and status in ('active', 'past_due')) into mem;
  insert into public.visits (spa_id, day, booking_id, client_id, pay, amount_cents, source, note)
  values (s.id, today, bk.id, bk.client_id,
          case when mem or bk.pay_method = 'member' then 'member' else 'alacarte' end,
          (select coalesce(sum(i.price_cents) filter (where not ((mem or bk.pay_method = 'member') and sv.member_included)), 0)
             from public.booking_items i join public.services sv on sv.id = i.service_id where i.booking_id = bk.id),
          coalesce(p_source, 'desk'), bk.note)
  on conflict (booking_id, day) do update set status = case when public.visits.status = 'no_show' then 'checked_in' else public.visits.status end
  returning id into vid;
  if bk.repeat = 'once' then update public.bookings set status = 'checked_in' where id = bk.id and status = 'booked'; end if;
  return vid;
end;
$$;

-- Walk-ins. For members, finds them by mobile number.
create or replace function public.desk_walk_in(spa_slug text, p_services uuid[], p_pay text, p_phone text default null,
  p_name text default null, p_source text default 'desk', p_waiver boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s public.spas := public.desk_spa(spa_slug);
  cid uuid; cname text; amt int; vid uuid; ph text := public.digits10(p_phone);
begin
  if coalesce(array_length(p_services, 1), 0) = 0 or array_length(p_services, 1) > 3 then raise exception 'Pick 1 to 3 services'; end if;
  if exists (select 1 from unnest(p_services) x where not exists (select 1 from public.services v where v.id = x and v.spa_id = s.id and v.active)) then
    raise exception 'A service isn’t available here';
  end if;
  if length(ph) = 10 then
    select p.id, p.full_name into cid, cname from public.profiles p where public.digits10(p.phone) = ph
      order by exists (select 1 from public.memberships m where m.client_id = p.id and m.status in ('active', 'past_due')) desc limit 1;
  end if;
  if p_pay = 'member' and (cid is null or not exists (select 1 from public.memberships m where m.client_id = cid and m.status in ('active', 'past_due'))) then
    return jsonb_build_object('error', 'no_member');
  end if;
  select coalesce(sum(price_cents) filter (where not (p_pay in ('member', 'join') and member_included)), 0) into amt
    from public.services where id = any (p_services);
  insert into public.visits (spa_id, day, client_id, guest_name, guest_phone, service_ids, pay, amount_cents, source, waiver_at, note)
  values (s.id, (now() at time zone s.time_zone)::date, cid, case when cid is null then nullif(trim(p_name), '') end,
          case when cid is null then nullif(ph, '') end, p_services, p_pay, amt, coalesce(p_source, 'desk'),
          case when p_waiver then now() end,
          case when p_pay = 'join' then 'Joined today. Set up their membership.' end)
  returning id into vid;
  if p_waiver and cid is not null then update public.profiles set waiver_signed_at = coalesce(waiver_signed_at, now()) where id = cid; end if;
  return jsonb_build_object('visit_id', vid, 'name', coalesce(cname, nullif(trim(p_name), ''), 'Walk-in'), 'amount_cents', amt);
end;
$$;

-- Move a visit along: in_room, done (optionally marking it paid), no_show
create or replace function public.desk_move(p_visit uuid, p_status text, p_paid_how text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v public.visits; s public.spas;
begin
  select * into v from public.visits where id = p_visit;
  if not found then raise exception 'Visit not found'; end if;
  select * into s from public.spas where id = v.spa_id;
  perform public.desk_spa(s.slug);
  update public.visits set
    status = p_status,
    in_room_at = case when p_status = 'in_room' then coalesce(in_room_at, now()) else in_room_at end,
    done_at = case when p_status = 'done' then now() else done_at end,
    paid_at = case when p_paid_how is not null then coalesce(paid_at, now()) else paid_at end,
    paid_how = coalesce(p_paid_how, paid_how)
  where id = p_visit;
  if p_status = 'done' and v.booking_id is not null then
    update public.bookings set status = 'completed' where id = v.booking_id and repeat = 'once';
  end if;
end;
$$;

-- Mark a client's waiver signed (staff confirmed it on paper or on the iPad)
create or replace function public.desk_waiver(p_booking uuid) returns void
language plpgsql security definer set search_path = public as $$
declare bk public.bookings; s public.spas;
begin
  select * into bk from public.bookings where id = p_booking;
  select * into s from public.spas where id = bk.spa_id;
  perform public.desk_spa(s.slug);
  update public.profiles set waiver_signed_at = coalesce(waiver_signed_at, now()) where id = bk.client_id;
end;
$$;

revoke execute on function public.desk_spa(text), public.desk_today(text), public.desk_check_in(uuid, text, boolean),
  public.desk_walk_in(text, uuid[], text, text, text, text, boolean), public.desk_move(uuid, text, text), public.desk_waiver(uuid) from public, anon;
grant execute on function public.desk_spa(text), public.desk_today(text), public.desk_check_in(uuid, text, boolean),
  public.desk_walk_in(text, uuid[], text, text, text, text, boolean), public.desk_move(uuid, text, text), public.desk_waiver(uuid),
  public.digits10(text) to authenticated;

-- RKVR client app: check in from your phone, and see your own visits.

alter table public.visits drop constraint if exists visits_source_check;
alter table public.visits add constraint visits_source_check check (source in ('desk', 'kiosk', 'app'));

-- A client checks themselves in for today's booking. Asks for the waiver first if it isn't signed.
create or replace function public.client_check_in(p_booking uuid, p_waiver boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  bk public.bookings; s public.spas; today date; ls timestamp; vid uuid; mem boolean; signed boolean;
begin
  select * into bk from public.bookings where id = p_booking and client_id = auth.uid();
  if not found then raise exception 'Booking not found'; end if;
  if bk.status not in ('booked', 'checked_in') then return jsonb_build_object('error', 'not_active'); end if;
  select * into s from public.spas where id = bk.spa_id;
  today := (now() at time zone s.time_zone)::date;
  ls := bk.starts_at at time zone s.time_zone;
  if not (ls::date <= today and (bk.repeat_until is null or today <= bk.repeat_until)
          and ((bk.repeat = 'once' and ls::date = today)
            or (bk.repeat = 'weekly' and (today - ls::date) % 7 = 0)
            or (bk.repeat = 'monthly' and extract(day from ls) = extract(day from today)))) then
    return jsonb_build_object('error', 'not_today');
  end if;
  if p_waiver then update public.profiles set waiver_signed_at = coalesce(waiver_signed_at, now()) where id = bk.client_id; end if;
  select waiver_signed_at is not null into signed from public.profiles where id = bk.client_id;
  if not signed then return jsonb_build_object('error', 'needs_waiver'); end if;
  select exists (select 1 from public.memberships where client_id = bk.client_id and status in ('active', 'past_due')) into mem;
  insert into public.visits (spa_id, day, booking_id, client_id, pay, amount_cents, source, note)
  values (s.id, today, bk.id, bk.client_id,
          case when mem or bk.pay_method = 'member' then 'member' else 'alacarte' end,
          (select coalesce(sum(i.price_cents) filter (where not ((mem or bk.pay_method = 'member') and sv.member_included)), 0)
             from public.booking_items i join public.services sv on sv.id = i.service_id where i.booking_id = bk.id),
          'app', bk.note)
  on conflict (booking_id, day) do nothing
  returning id into vid;
  if bk.repeat = 'once' then update public.bookings set status = 'checked_in' where id = bk.id and status = 'booked'; end if;
  return jsonb_build_object('ok', true, 'visit_id', vid);
end;
$$;
revoke execute on function public.client_check_in(uuid, boolean) from public, anon;
grant execute on function public.client_check_in(uuid, boolean) to authenticated;

-- Online payments: à la carte visits paid by card ahead of time (website and app),
-- and at the front-desk iPad. Stripe's webhook sets bookings.paid_at or visits.paid_at.

alter table public.bookings add column if not exists paid_at timestamptz;

-- Only Stripe (through the server) can mark a booking paid
drop policy if exists "client creates own bookings" on public.bookings;
create policy "client creates own bookings" on public.bookings for insert
  with check (client_id = auth.uid() and status in ('pending_payment', 'booked') and paid_at is null and stripe_payment_intent_id is null);

-- A prepaid visit is cancelled (and refunded) by the spa, not from the app
create or replace function public.cancel_booking(booking uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.bookings where id = booking and client_id = auth.uid() and paid_at is not null) then
    raise exception 'This visit is prepaid. Call or message the spa to cancel and get your refund.';
  end if;
  update public.bookings
     set status = 'canceled', canceled_at = now()
   where id = booking
     and client_id = auth.uid()
     and status in ('pending_payment', 'booked');
  if not found then
    raise exception 'Booking not found or can no longer be canceled';
  end if;
end;
$$;

-- Check-ins carry over a prepaid booking's payment to the visit
create or replace function public.desk_check_in(p_booking uuid, p_source text default 'desk', p_waiver boolean default false)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  bk public.bookings; s public.spas; today date; vid uuid; mem boolean;
begin
  select * into bk from public.bookings where id = p_booking;
  if not found then raise exception 'Booking not found'; end if;
  select * into s from public.spas where id = bk.spa_id;
  perform public.desk_spa(s.slug);
  today := (now() at time zone s.time_zone)::date;
  if p_waiver then update public.profiles set waiver_signed_at = coalesce(waiver_signed_at, now()) where id = bk.client_id; end if;
  select exists (select 1 from public.memberships where client_id = bk.client_id and status in ('active', 'past_due')) into mem;
  insert into public.visits (spa_id, day, booking_id, client_id, pay, amount_cents, source, note, paid_at, paid_how)
  values (s.id, today, bk.id, bk.client_id,
          case when mem or bk.pay_method = 'member' then 'member' else 'alacarte' end,
          (select coalesce(sum(i.price_cents) filter (where not ((mem or bk.pay_method = 'member') and sv.member_included)), 0)
             from public.booking_items i join public.services sv on sv.id = i.service_id where i.booking_id = bk.id),
          coalesce(p_source, 'desk'), bk.note,
          case when bk.paid_at is not null and bk.repeat = 'once' then bk.paid_at end,
          case when bk.paid_at is not null and bk.repeat = 'once' then 'online' end)
  on conflict (booking_id, day) do update set status = case when public.visits.status = 'no_show' then 'checked_in' else public.visits.status end
  returning id into vid;
  if bk.repeat = 'once' then update public.bookings set status = 'checked_in' where id = bk.id and status = 'booked'; end if;
  return vid;
end;
$$;

create or replace function public.client_check_in(p_booking uuid, p_waiver boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  bk public.bookings; s public.spas; today date; ls timestamp; vid uuid; mem boolean; signed boolean;
begin
  select * into bk from public.bookings where id = p_booking and client_id = auth.uid();
  if not found then raise exception 'Booking not found'; end if;
  if bk.status not in ('booked', 'checked_in') then return jsonb_build_object('error', 'not_active'); end if;
  select * into s from public.spas where id = bk.spa_id;
  today := (now() at time zone s.time_zone)::date;
  ls := bk.starts_at at time zone s.time_zone;
  if not (ls::date <= today and (bk.repeat_until is null or today <= bk.repeat_until)
          and ((bk.repeat = 'once' and ls::date = today)
            or (bk.repeat = 'weekly' and (today - ls::date) % 7 = 0)
            or (bk.repeat = 'monthly' and extract(day from ls) = extract(day from today)))) then
    return jsonb_build_object('error', 'not_today');
  end if;
  if p_waiver then update public.profiles set waiver_signed_at = coalesce(waiver_signed_at, now()) where id = bk.client_id; end if;
  select waiver_signed_at is not null into signed from public.profiles where id = bk.client_id;
  if not signed then return jsonb_build_object('error', 'needs_waiver'); end if;
  select exists (select 1 from public.memberships where client_id = bk.client_id and status in ('active', 'past_due')) into mem;
  insert into public.visits (spa_id, day, booking_id, client_id, pay, amount_cents, source, note, paid_at, paid_how)
  values (s.id, today, bk.id, bk.client_id,
          case when mem or bk.pay_method = 'member' then 'member' else 'alacarte' end,
          (select coalesce(sum(i.price_cents) filter (where not ((mem or bk.pay_method = 'member') and sv.member_included)), 0)
             from public.booking_items i join public.services sv on sv.id = i.service_id where i.booking_id = bk.id),
          'app', bk.note,
          case when bk.paid_at is not null and bk.repeat = 'once' then bk.paid_at end,
          case when bk.paid_at is not null and bk.repeat = 'once' then 'online' end)
  on conflict (booking_id, day) do nothing
  returning id into vid;
  if bk.repeat = 'once' then update public.bookings set status = 'checked_in' where id = bk.id and status = 'booked'; end if;
  return jsonb_build_object('ok', true, 'visit_id', vid);
end;
$$;

-- The desk shows prepaid bookings as paid
create or replace function public.desk_today(spa_slug text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  s public.spas := public.desk_spa(spa_slug);
  today date := (now() at time zone s.time_zone)::date;
  out jsonb;
begin
  with b as (
    select bk.*, (bk.starts_at at time zone s.time_zone) as local_start
    from public.bookings bk
    where bk.spa_id = s.id and bk.status in ('booked', 'checked_in', 'completed')
  ), occ as (
    select b.*, ((today + b.local_start::time) at time zone s.time_zone) as occ_start,
           ((today + b.local_start::time) - b.local_start) as shift
    from b
    where b.local_start::date <= today and (b.repeat_until is null or today <= b.repeat_until)
      and ((b.repeat = 'once' and b.local_start::date = today)
        or (b.repeat = 'weekly' and (today - b.local_start::date) % 7 = 0)
        or (b.repeat = 'monthly' and extract(day from b.local_start) = extract(day from today)))
  ), booked as (
    select jsonb_build_object(
      'key', 'b:' || o.id, 'booking_id', o.id, 'visit_id', v.id,
      'starts_at', o.occ_start, 'name', coalesce(p.full_name, p.email, 'Client'),
      'phone', public.digits10(p.phone),
      'pay', case when v.pay is not null then v.pay when m.id is not null or o.pay_method = 'member' then 'member' else 'alacarte' end,
      'status', coalesce(v.status, 'booked'), 'source', v.source,
      'waiver', p.waiver_signed_at is not null,
      'first_visit', not exists (select 1 from public.visits pv where pv.client_id = o.client_id and pv.status = 'done'),
      'paid', v.paid_at is not null or (o.paid_at is not null and o.repeat = 'once'), 'note', o.note,
      'items', (select jsonb_agg(jsonb_build_object('service_id', i.service_id, 'name', sv.name, 'category', sv.category,
                  'minutes', i.minutes, 'price_cents', i.price_cents, 'member_included', sv.member_included,
                  'starts_at', ((i.starts_at at time zone s.time_zone) + o.shift) at time zone s.time_zone) order by i.position)
                from public.booking_items i join public.services sv on sv.id = i.service_id where i.booking_id = o.id)
    ) as j, o.occ_start as t
    from occ o
    join public.profiles p on p.id = o.client_id
    left join public.visits v on v.booking_id = o.id and v.day = today
    left join public.memberships m on m.client_id = o.client_id and m.status in ('active', 'past_due')
  ), walk as (
    select jsonb_build_object(
      'key', 'v:' || v.id, 'booking_id', null, 'visit_id', v.id, 'starts_at', v.checked_in_at, 'walk_in', true,
      'name', coalesce(p.full_name, v.guest_name, 'Walk-in'), 'phone', public.digits10(coalesce(p.phone, v.guest_phone)),
      'pay', v.pay, 'status', v.status, 'source', v.source, 'waiver', true, 'first_visit', false,
      'paid', v.paid_at is not null, 'note', v.note,
      'items', (select jsonb_agg(jsonb_build_object('service_id', sv.id, 'name', sv.name, 'category', sv.category,
                  'minutes', sv.minutes, 'price_cents', sv.price_cents, 'member_included', sv.member_included) order by u.ord)
                from unnest(v.service_ids) with ordinality u(sid, ord) join public.services sv on sv.id = u.sid)
    ) as j, v.checked_in_at as t
    from public.visits v left join public.profiles p on p.id = v.client_id
    where v.spa_id = s.id and v.day = today and v.booking_id is null
  )
  select jsonb_build_object('spa', jsonb_build_object('id', s.id, 'slug', s.slug, 'name', s.name, 'time_zone', s.time_zone),
    'day', today, 'visits', coalesce((select jsonb_agg(j order by t) from (select * from booked union all select * from walk) x), '[]'::jsonb))
  into out;
  return out;
end;
$$;

-- "Notify me" for coming-soon spas: saves the email so HQ can tell people when a spa opens.

create table if not exists public.spa_waitlist (
  id         uuid primary key default gen_random_uuid(),
  spa_id     uuid not null references public.spas (id) on delete cascade,
  email      text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  client_id  uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  notified_at timestamptz
);
create unique index if not exists spa_waitlist_once on public.spa_waitlist (spa_id, lower(email));

alter table public.spa_waitlist enable row level security;
drop policy if exists "waitlist staff read" on public.spa_waitlist;
create policy "waitlist staff read" on public.spa_waitlist for select using (public.is_hq() or public.is_my_spa(spa_id));
drop policy if exists "waitlist hq manage" on public.spa_waitlist;
create policy "waitlist hq manage" on public.spa_waitlist for all using (public.is_hq()) with check (public.is_hq());
grant select, insert, update, delete on public.spa_waitlist to authenticated;
grant all on public.spa_waitlist to service_role;

-- Anyone (signed in or not) can add an email; nobody but staff can read the list
create or replace function public.join_waitlist(spa_slug text, email text) returns void
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare sid uuid; e text := lower(trim(join_waitlist.email));
begin
  select id into sid from public.spas where slug = spa_slug and status <> 'closed';
  if sid is null then raise exception 'Unknown spa'; end if;
  if e !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(e) > 254 then raise exception 'Enter a valid email address'; end if;
  insert into public.spa_waitlist (spa_id, email, client_id) values (sid, e, auth.uid())
  on conflict (spa_id, lower(email)) do nothing;
end;
$$;
grant execute on function public.join_waitlist(text, text) to anon, authenticated;

-- Two HQ roles.
--   super_admin: every location, all Controls, Stripe, live data and permissions (was hq_admin).
--   hq_admin   : "HQ Staff", only the locations a Super Admin assigns them (hq_staff_spas).
-- Operators are unchanged. is_hq() now means Super Admin, so every existing HQ-only rule
-- (settings, flags, prices, team, roles) becomes Super Admin only.

alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('client', 'operator', 'hq_admin', 'super_admin'));

create table if not exists public.hq_staff_spas (
  profile_id uuid not null references public.profiles (id) on delete cascade,
  spa_id     uuid not null references public.spas (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (profile_id, spa_id)
);

create or replace function public.is_super() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'super_admin');
$$;
create or replace function public.is_hq() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_super();
$$;
create or replace function public.is_hq_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role in ('super_admin', 'hq_admin'));
$$;

-- "My spas": the ones I operate, plus (for HQ Staff) the ones I'm assigned
create or replace function public.my_spa_ids() returns setof uuid
language sql stable security definer set search_path = public as $$
  select id from public.spas where operator_id = auth.uid()
  union
  select h.spa_id from public.hq_staff_spas h join public.profiles p on p.id = h.profile_id
   where h.profile_id = auth.uid() and p.role = 'hq_admin';
$$;
create or replace function public.is_my_spa(spa uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select spa in (select public.my_spa_ids());
$$;
grant execute on function public.my_spa_ids(), public.is_super(), public.is_hq_staff() to authenticated;

alter table public.hq_staff_spas enable row level security;
drop policy if exists "super manages staff spas" on public.hq_staff_spas;
create policy "super manages staff spas" on public.hq_staff_spas for all using (public.is_super()) with check (public.is_super());
drop policy if exists "staff reads own spas" on public.hq_staff_spas;
create policy "staff reads own spas" on public.hq_staff_spas for select using (profile_id = auth.uid());
grant select, insert, update, delete on public.hq_staff_spas to authenticated;
grant all on public.hq_staff_spas to service_role;

-- HQ Staff can read the dashboard's shared docs; only Super Admins change them
drop policy if exists "hq docs" on public.hq_docs;
drop policy if exists "hq docs read" on public.hq_docs;
drop policy if exists "hq docs write" on public.hq_docs;
create policy "hq docs read" on public.hq_docs for select using (public.is_hq_staff());
create policy "hq docs write" on public.hq_docs for all using (public.is_super()) with check (public.is_super());
drop policy if exists "hq items" on public.hq_items;
drop policy if exists "hq items read" on public.hq_items;
drop policy if exists "hq items write" on public.hq_items;
create policy "hq items read" on public.hq_items for select using (public.is_hq_staff());
create policy "hq items write" on public.hq_items for all using (public.is_super()) with check (public.is_super());

-- HQ Staff answer repair requests for their locations, as RKVR
drop policy if exists "hq staff replies" on public.request_messages;
create policy "hq staff replies" on public.request_messages for insert with check (
  author_id = auth.uid() and from_rkvr and public.is_hq_staff()
  and exists (select 1 from public.service_requests r where r.id = request_id and public.is_my_spa(r.spa_id)));
drop policy if exists "hq staff updates requests" on public.service_requests;
create policy "hq staff updates requests" on public.service_requests for update
  using (public.is_hq_staff() and public.is_my_spa(spa_id)) with check (public.is_hq_staff() and public.is_my_spa(spa_id));

-- Only a Super Admin changes a location's setup. Operators and HQ Staff may pause bookings and set hours.
create or replace function public.guard_spa_update() returns trigger
language plpgsql security definer set search_path = public as $$
declare paused boolean := new.bookings_paused; hrs text := new.hours;
begin
  if auth.uid() is not null and not public.is_super()
     and coalesce(current_setting('request.jwt.claims', true)::json ->> 'role', '') <> 'service_role' then
    new := old;
    new.bookings_paused := paused;
    new.hours := hrs;
  end if;
  return new;
end;
$$;
drop trigger if exists spas_guard on public.spas;
create trigger spas_guard before update on public.spas for each row execute function public.guard_spa_update();

-- Team invites can be for any of the three roles; HQ Staff get a list of locations
alter table public.team_invites drop constraint if exists team_invites_role_check;
alter table public.team_invites add constraint team_invites_role_check check (role in ('super_admin', 'hq_admin', 'operator'));
alter table public.team_invites add column if not exists spa_ids uuid[] not null default '{}';

create or replace function public.apply_team_invite(p_id uuid, p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare
  inv public.team_invites;
begin
  select * into inv from public.team_invites where email = lower(p_email) and accepted_at is null;
  if not found then return; end if;
  update public.profiles set role = inv.role where id = p_id;
  if inv.role = 'operator' and inv.spa_id is not null then
    update public.spas set operator_id = p_id where id = inv.spa_id;
  end if;
  if inv.role = 'hq_admin' then
    insert into public.hq_staff_spas (profile_id, spa_id)
    select p_id, x from unnest(inv.spa_ids || case when inv.spa_id is null then '{}'::uuid[] else array[inv.spa_id] end) x
    on conflict do nothing;
  end if;
  update public.team_invites set accepted_at = now() where email = inv.email;
end;
$$;
drop trigger if exists team_invite_added on public.team_invites;
create trigger team_invite_added after insert or update of role, spa_id, spa_ids on public.team_invites
  for each row when (new.accepted_at is null) execute function public.team_invite_added();

-- Everyone who was HQ until now becomes a Super Admin
-- (only the first time: once a Super Admin exists, HQ Staff stay HQ Staff)
update public.profiles set role = 'super_admin'
 where role = 'hq_admin' and not exists (select 1 from public.profiles where role = 'super_admin');

-- ===== 20261119000011_sms.sql =====
-- Text messages (Twilio): booking confirmations, day-before reminders, membership welcomes and
-- staff alerts. A scheduled Netlify function sends them; these columns mark each one as handled
-- so nobody is texted twice. Texts go only to clients who ticked "Text me reminders" (sms_opt_in).

alter table public.bookings    add column if not exists confirm_sms_at  timestamptz;
alter table public.bookings    add column if not exists staff_sms_at    timestamptz;
alter table public.bookings    add column if not exists reminder_sms_at timestamptz;
alter table public.memberships add column if not exists welcome_sms_at  timestamptz;

-- Everything that already exists counts as handled, so switching texts on doesn't send old news.
-- Upcoming visits keep their reminder.
update public.bookings    set confirm_sms_at = now() where confirm_sms_at is null;
update public.bookings    set staff_sms_at   = now() where staff_sms_at is null;
update public.bookings    set reminder_sms_at = now() where reminder_sms_at is null and starts_at < now();
update public.memberships set welcome_sms_at = now() where welcome_sms_at is null;

-- Clients can't set these markers themselves (keeps the insert policy honest)
create or replace function public.guard_sms_markers() returns trigger
language plpgsql as $$
begin
  if current_user in ('anon', 'authenticated') then
    if tg_op = 'INSERT' then
      new.confirm_sms_at := null; new.staff_sms_at := null; new.reminder_sms_at := null;
    else
      new.confirm_sms_at := old.confirm_sms_at; new.staff_sms_at := old.staff_sms_at; new.reminder_sms_at := old.reminder_sms_at;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists bookings_sms_markers on public.bookings;
create trigger bookings_sms_markers before insert or update on public.bookings
  for each row execute function public.guard_sms_markers();

-- A record of every text, for HQ
create table if not exists public.sms_log (
  id          uuid primary key default gen_random_uuid(),
  kind        text not null check (kind in ('confirm', 'reminder', 'welcome', 'staff', 'test', 'inbound')),
  spa_id      uuid references public.spas (id) on delete set null,
  profile_id  uuid references public.profiles (id) on delete set null,
  booking_id  uuid references public.bookings (id) on delete set null,
  to_phone    text,
  body        text,
  status      text not null,          -- sent, failed, skipped, stop, start
  twilio_sid  text,
  error       text,
  created_at  timestamptz not null default now()
);
create index if not exists sms_log_recent on public.sms_log (created_at desc);

alter table public.sms_log enable row level security;
drop policy if exists "sms log read" on public.sms_log;
create policy "sms log read" on public.sms_log for select
  using (public.is_hq() or (spa_id is not null and public.is_my_spa(spa_id)));
grant select on public.sms_log to authenticated;
grant all on public.sms_log to service_role;

-- STOP / START replies: Twilio tells us, we update the client's opt-in (matched on the phone's last 10 digits)
create or replace function public.sms_set_opt_in(p_phone text, p_on boolean) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if length(public.digits10(p_phone)) <> 10 then return 0; end if;
  update public.profiles set sms_opt_in = p_on where public.digits10(phone) = public.digits10(p_phone);
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.sms_set_opt_in(text, boolean) from public, anon, authenticated;
grant execute on function public.sms_set_opt_in(text, boolean) to service_role;

-- ===== 20261201000012_leads_nurture.sql =====
-- Lead generation and email nurture.
--   leads            prospective members, from the RKVR offer page or a marketing partner's feed
--   lead_partners    the marketing firm(s) allowed to send leads in (each with its own key; only a hash is stored)
--   email_templates  nurture emails HQ can edit (simple fields, or uploaded HTML)
--   drips            nurture campaigns: who gets them, sending hours and days, on/off
--   drip_steps       each email in a drip and how long to wait before it
--   drip_enrollments where each lead is in each drip
--   email_sends      every email sent, for HQ
-- Emails are sent by the email-cron Netlify function through Resend.

-- ---------- leads ----------
create table if not exists public.leads (
  id             uuid primary key default gen_random_uuid(),
  spa_id         uuid references public.spas (id) on delete set null,
  first_name     text,
  last_name      text,
  email          text not null,
  phone          text,
  email_opt_in   boolean not null default true,
  sms_opt_in     boolean not null default false,       -- recorded for later; nurture is email only for now
  source         text not null default 'website',      -- tiktok, facebook, instagram, google, website, partner, referral, other
  partner_id     uuid,
  utm_source     text, utm_medium text, utm_campaign text, utm_content text, utm_term text,
  landing_url    text,
  status         text not null default 'new' check (status in ('new', 'nurturing', 'member', 'unsubscribed', 'bounced', 'closed')),
  profile_id     uuid references public.profiles (id) on delete set null,
  member_at      timestamptz,
  unsubscribed_at timestamptz,
  unsub_token    uuid not null default gen_random_uuid(),
  touches        int not null default 1,
  last_seen_at   timestamptz not null default now(),
  notes          text,
  created_at     timestamptz not null default now()
);
create unique index if not exists leads_email on public.leads (lower(email));
create unique index if not exists leads_unsub on public.leads (unsub_token);
create index if not exists leads_recent on public.leads (created_at desc);

create table if not exists public.lead_partners (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  key_prefix   text not null,            -- first characters, so HQ can tell keys apart
  key_hash     text not null unique,     -- sha256 of the key, hex
  created_by   uuid references public.profiles (id) on delete set null,
  created_at   timestamptz not null default now(),
  last_used_at timestamptz,
  lead_count   int not null default 0,
  revoked_at   timestamptz
);
alter table public.leads drop constraint if exists leads_partner_fk;
alter table public.leads add constraint leads_partner_fk foreign key (partner_id) references public.lead_partners (id) on delete set null;

-- ---------- templates and drips ----------
create table if not exists public.email_templates (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  subject      text not null,
  preheader    text,
  mode         text not null default 'simple' check (mode in ('simple', 'html')),
  headline     text,
  body         text,                     -- simple mode: paragraphs, "- " bullets, **bold**, [link](url)
  button_label text,
  button_url   text,
  html         text,                     -- html mode: the uploaded email
  updated_by   uuid references public.profiles (id) on delete set null,
  updated_at   timestamptz not null default now(),
  created_at   timestamptz not null default now()
);

create table if not exists public.drips (
  id              uuid primary key default gen_random_uuid(),
  name            text not null,
  spa_id          uuid references public.spas (id) on delete cascade,   -- null = leads for any location
  sources         text[] not null default '{}',                         -- empty = every source
  status          text not null default 'draft' check (status in ('draft', 'active', 'paused')),
  send_start_hour int not null default 9  check (send_start_hour between 0 and 23),
  send_end_hour   int not null default 19 check (send_end_hour between 1 and 24),
  send_days       int[] not null default '{1,2,3,4,5,6}',              -- 0 = Sunday … 6 = Saturday
  enroll_since    timestamptz,                                          -- leads that arrived after this get the drip
  updated_by      uuid references public.profiles (id) on delete set null,
  updated_at      timestamptz not null default now(),
  created_at      timestamptz not null default now()
);

create table if not exists public.drip_steps (
  id          uuid primary key default gen_random_uuid(),
  drip_id     uuid not null references public.drips (id) on delete cascade,
  position    int not null,
  wait_days   int not null default 0 check (wait_days between 0 and 365),
  template_id uuid not null references public.email_templates (id) on delete restrict,
  unique (drip_id, position)
);

create table if not exists public.drip_enrollments (
  id          uuid primary key default gen_random_uuid(),
  drip_id     uuid not null references public.drips (id) on delete cascade,
  lead_id     uuid not null references public.leads (id) on delete cascade,
  step        int not null default 1,          -- the next step to send
  next_at     timestamptz not null default now(),
  status      text not null default 'active' check (status in ('active', 'done', 'exited')),
  exit_reason text,
  created_at  timestamptz not null default now(),
  unique (drip_id, lead_id)
);
create index if not exists drip_enrollments_due on public.drip_enrollments (next_at) where status = 'active';

create table if not exists public.email_sends (
  id          uuid primary key default gen_random_uuid(),
  kind        text not null default 'drip' check (kind in ('drip', 'test')),
  lead_id     uuid references public.leads (id) on delete set null,
  drip_id     uuid references public.drips (id) on delete set null,
  template_id uuid references public.email_templates (id) on delete set null,
  step        int,
  to_email    text not null,
  subject     text,
  status      text not null,                  -- sent, failed, skipped
  provider_id text,
  error       text,
  created_at  timestamptz not null default now()
);
create index if not exists email_sends_recent on public.email_sends (created_at desc);

-- ---------- access ----------
alter table public.leads enable row level security;
alter table public.lead_partners enable row level security;
alter table public.email_templates enable row level security;
alter table public.drips enable row level security;
alter table public.drip_steps enable row level security;
alter table public.drip_enrollments enable row level security;
alter table public.email_sends enable row level security;

drop policy if exists "leads read" on public.leads;
create policy "leads read" on public.leads for select using (public.is_hq() or (spa_id is not null and public.is_my_spa(spa_id)));
drop policy if exists "leads super" on public.leads;
create policy "leads super" on public.leads for update using (public.is_super()) with check (public.is_super());
drop policy if exists "leads super delete" on public.leads;
create policy "leads super delete" on public.leads for delete using (public.is_super());

drop policy if exists "partners super" on public.lead_partners;
create policy "partners super" on public.lead_partners for all using (public.is_super()) with check (public.is_super());

drop policy if exists "templates read" on public.email_templates;
create policy "templates read" on public.email_templates for select using (public.is_hq_staff());
drop policy if exists "templates write" on public.email_templates;
create policy "templates write" on public.email_templates for all using (public.is_super()) with check (public.is_super());
drop policy if exists "drips read" on public.drips;
create policy "drips read" on public.drips for select using (public.is_hq_staff());
drop policy if exists "drips write" on public.drips;
create policy "drips write" on public.drips for all using (public.is_super()) with check (public.is_super());
drop policy if exists "steps read" on public.drip_steps;
create policy "steps read" on public.drip_steps for select using (public.is_hq_staff());
drop policy if exists "steps write" on public.drip_steps;
create policy "steps write" on public.drip_steps for all using (public.is_super()) with check (public.is_super());
drop policy if exists "enrollments read" on public.drip_enrollments;
create policy "enrollments read" on public.drip_enrollments for select using (public.is_hq_staff());
drop policy if exists "enrollments super" on public.drip_enrollments;
create policy "enrollments super" on public.drip_enrollments for update using (public.is_super()) with check (public.is_super());
drop policy if exists "sends read" on public.email_sends;
create policy "sends read" on public.email_sends for select using (public.is_hq_staff());

grant select, update, delete on public.leads to authenticated;
grant select, insert, update, delete on public.lead_partners, public.email_templates, public.drips, public.drip_steps to authenticated;
grant select, update on public.drip_enrollments to authenticated;
grant select on public.email_sends to authenticated;
grant all on public.leads, public.lead_partners, public.email_templates, public.drips, public.drip_steps, public.drip_enrollments, public.email_sends to service_role;

-- ---------- server functions (called by Netlify functions with the service key) ----------

-- Add or refresh a lead. A repeat sign-up keeps the original source and fills in anything missing.
create or replace function public.capture_lead(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  em text := lower(trim(p ->> 'email'));
  spa uuid;
  rec public.leads;
  is_new boolean := false;
  prof uuid;
  member boolean := false;
begin
  if em is null or em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid_email'; end if;
  select id into spa from public.spas where slug = coalesce(nullif(p ->> 'spa', ''), 'mission-valley');
  select id into prof from public.profiles where lower(email) = em limit 1;
  if prof is not null then
    select exists (select 1 from public.memberships m where m.client_id = prof and m.status = 'active') into member;
  end if;

  insert into public.leads as l (spa_id, first_name, last_name, email, phone, email_opt_in, sms_opt_in, source, partner_id,
                                 utm_source, utm_medium, utm_campaign, utm_content, utm_term, landing_url, profile_id, status, member_at)
  values (spa, nullif(left(trim(p ->> 'first_name'), 80), ''), nullif(left(trim(p ->> 'last_name'), 80), ''), em,
          nullif(left(trim(p ->> 'phone'), 40), ''), coalesce((p ->> 'email_opt_in')::boolean, true), coalesce((p ->> 'sms_opt_in')::boolean, false),
          coalesce(nullif(p ->> 'source', ''), 'website'), nullif(p ->> 'partner_id', '')::uuid,
          left(p ->> 'utm_source', 120), left(p ->> 'utm_medium', 120), left(p ->> 'utm_campaign', 200), left(p ->> 'utm_content', 200), left(p ->> 'utm_term', 200),
          left(p ->> 'landing_url', 500), prof, case when member then 'member' else 'new' end, case when member then now() end)
  on conflict (lower(email)) do update set
    first_name  = coalesce(l.first_name, excluded.first_name),
    last_name   = coalesce(l.last_name, excluded.last_name),
    phone       = coalesce(l.phone, excluded.phone),
    spa_id      = coalesce(l.spa_id, excluded.spa_id),
    sms_opt_in  = l.sms_opt_in or excluded.sms_opt_in,
    -- signing up again after unsubscribing is a fresh opt-in
    status      = case when l.status in ('unsubscribed', 'closed') and excluded.email_opt_in then 'new' else l.status end,
    email_opt_in = case when l.status in ('unsubscribed', 'closed') and excluded.email_opt_in then true else l.email_opt_in end,
    profile_id  = coalesce(l.profile_id, excluded.profile_id),
    touches     = l.touches + 1,
    last_seen_at = now()
  returning * into rec;
  is_new := rec.touches = 1;
  return jsonb_build_object('id', rec.id, 'new', is_new, 'status', rec.status);
end $$;

-- Leads who joined become "member" and leave their drips; client accounts that opted out of marketing unsubscribe.
create or replace function public.sync_leads() returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0; k int;
begin
  update public.leads l set profile_id = p.id
    from public.profiles p where l.profile_id is null and lower(p.email) = lower(l.email);
  update public.leads l set status = 'member', member_at = coalesce(l.member_at, now())
   where l.status in ('new', 'nurturing') and l.profile_id is not null
     and exists (select 1 from public.memberships m where m.client_id = l.profile_id and m.status = 'active');
  get diagnostics k = row_count; n := n + k;
  update public.leads l set status = 'unsubscribed', unsubscribed_at = coalesce(l.unsubscribed_at, now())
   where l.status in ('new', 'nurturing') and l.profile_id is not null
     and exists (select 1 from public.profiles p where p.id = l.profile_id and (p.marketing_opt_out or not p.email_opt_in));
  get diagnostics k = row_count; n := n + k;
  update public.drip_enrollments e set status = 'exited', exit_reason = l.status
    from public.leads l where e.lead_id = l.id and e.status = 'active' and l.status not in ('new', 'nurturing');
  return n;
end $$;

-- Put new leads into the active drips they match. Returns how many were enrolled.
create or replace function public.enroll_leads() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with ins as (
    insert into public.drip_enrollments (drip_id, lead_id, step, next_at)
    select d.id, l.id, 1, now() + make_interval(days => coalesce(s.wait_days, 0))
      from public.drips d
      join public.drip_steps s on s.drip_id = d.id and s.position = 1
      join public.leads l on l.status in ('new', 'nurturing') and l.email_opt_in
                         and (d.spa_id is null or l.spa_id = d.spa_id)
                         and (cardinality(d.sources) = 0 or l.source = any (d.sources))
                         and l.created_at >= coalesce(d.enroll_since, d.created_at)
     where d.status = 'active'
    on conflict (drip_id, lead_id) do nothing
    returning lead_id)
  update public.leads set status = 'nurturing' where id in (select lead_id from ins) and status = 'new';
  get diagnostics n = row_count;
  return n;
end $$;

-- One-click unsubscribe from an email link
create or replace function public.unsubscribe_lead(p_token uuid) returns text
language plpgsql security definer set search_path = public as $$
declare em text;
begin
  update public.leads set status = case when status = 'member' then status else 'unsubscribed' end,
         email_opt_in = false, unsubscribed_at = coalesce(unsubscribed_at, now())
   where unsub_token = p_token returning email into em;
  if em is null then return null; end if;
  update public.drip_enrollments e set status = 'exited', exit_reason = 'unsubscribed'
    from public.leads l where e.lead_id = l.id and l.unsub_token = p_token and e.status = 'active';
  update public.profiles set marketing_opt_out = true where lower(email) = em;
  return em;
end $$;

revoke all on function public.capture_lead(jsonb), public.sync_leads(), public.enroll_leads(), public.unsubscribe_lead(uuid) from public, anon, authenticated;
grant execute on function public.capture_lead(jsonb), public.sync_leads(), public.enroll_leads(), public.unsubscribe_lead(uuid) to service_role;

-- ---------- starter templates and the Mission Valley drip (off until HQ switches it on) ----------
do $seed$
declare
  t1 uuid; t2 uuid; t3 uuid; t4 uuid; t5 uuid; d uuid; mv uuid;
begin
  if exists (select 1 from public.email_templates) then return; end if;
  select id into mv from public.spas where slug = 'mission-valley';

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ($q$1 · Free session saved$q$, $q$Your free RKVR session is saved$q$, $q$Booking opens February 1. Here’s what to expect.$q$,
   $q$Your first session is on us.$q$,
   $q$Hi {{first_name}},

Thanks for claiming your free session at RKVR {{location}}. It’s saved under this email address.

Here’s how it works:
- **Booking opens February 1, 2027.** We’ll email you that morning.
- **Pick any room:** cryotherapy, red light, compression or the massage chairs.
- **No card needed.** New guests 18+, one per person. You’ll sign a waiver and complete a quick health screening first.

Want unlimited? Founding members get every room, as often as they like, for **$99 a month**, and pay nothing until we open.$q$,
   $q$See the four rooms$q$, $q${{services_link}}$q$) returning id into t1;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ($q$2 · Inside the four rooms$q$, $q$Inside RKVR: four rooms, one membership$q$, $q$Cold, light, pressure and massage.$q$,
   $q$Four rooms. One membership.$q$,
   $q$Hi {{first_name}},

Here’s what’s waiting for you at RKVR {{location}}:

- **Whole-body cryotherapy (2–3 minutes).** Dry, sub-zero air, down to −115°F. No ice bath, no water. Gloves, socks and slippers provided.
- **Red light (10–20 minutes).** A private booth between two full-height panels of warm red and near-infrared light. Goggles provided.
- **Compression (20–30 minutes).** Recline in a zero-gravity chair while air boots fill and release in waves. Fully clothed.
- **Massage chairs (15–20 minutes).** Full-body programs for your back, neck, shoulders and legs.

Your free session works in any of them.$q$,
   $q$Take the tour$q$, $q${{tour_link}}$q$) returning id into t2;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ($q$3 · How founding membership works$q$, $q$$99 now, $149 later: how founding membership works$q$, $q$Lock in the founding rate. Pay nothing until we open.$q$,
   $q$$99 now. $149 later.$q$,
   $q$Hi {{first_name}},

Founding membership is the best price RKVR will offer:

- **$99 a month, unlimited.** Every room, as often as you like.
- **Pay nothing until we open.** Your first $99 is charged on opening day, then monthly.
- **Your rate stays $99** for as long as your membership stays continuously active.
- **After February 2027,** new members pay $149 a month.
- **Cancel any time** with 30 days’ notice. Cancel within 5 business days of joining, or before your first charge, and you pay nothing.

Come 3 times a week and it works out to about $7.62 a visit.$q$,
   $q$Lock in $99 a month$q$, $q${{join_link}}$q$) returning id into t3;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ($q$4 · Not sure about unlimited?$q$, $q$Not sure about unlimited? Start free.$q$, $q$A free first session, $39 drop-ins and a $69 day pass.$q$,
   $q$Try it your way.$q$,
   $q$Hi {{first_name}},

Unlimited isn’t for everyone on day one. Here are the other ways in:

- **First session: free.** Any room, one per person. Yours is already saved.
- **Single session: $39.** One session in the room of your choice.
- **Day pass: $69.** Unlimited sessions in every room for 24 hours. Do all four.

And if you love it, the founding rate of $99 a month is there until February 2027.$q$,
   $q$See prices and passes$q$, $q${{join_link}}$q$) returning id into t4;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ($q$5 · Lock in $99$q$, $q$Lock in $99 before it’s $149$q$, $q$The founding rate is offered until February 2027.$q$,
   $q$The founding rate won’t last.$q$,
   $q$Hi {{first_name}},

A quick reminder: RKVR’s founding rate is **$99 a month** for unlimited recovery, and it’s offered until February 2027. After that, new members pay $149 a month.

Join now and pay nothing until we open. Your rate stays $99 for as long as your membership stays continuously active.$q$,
   $q$Lock in $99 a month$q$, $q${{join_link}}$q$) returning id into t5;

  insert into public.drips (name, spa_id, status) values ('Mission Valley founding members', mv, 'draft') returning id into d;
  insert into public.drip_steps (drip_id, position, wait_days, template_id) values
    (d, 1, 0, t1), (d, 2, 2, t2), (d, 3, 3, t3), (d, 4, 4, t4), (d, 5, 5, t5);
end $seed$;


-- ===== 20261202000013_nurture_new_offer.sql =====
-- Nurture emails rewritten for the new RKVR offer (first session free, $99 founding until Feb 2027 then $149,
-- nothing charged until opening, booking opens Feb 1 2027). Updates the five starter templates by name.

update public.email_templates set name = $q$1 · Free session saved$q$, subject = $q$Your free RKVR session is saved$q$, preheader = $q$Booking opens February 1. Here’s what to expect.$q$, mode = 'simple',
  headline = $q$Your first session is on us.$q$, body = $q$Hi {{first_name}},

Thanks for claiming your free session at RKVR {{location}}. It’s saved under this email address.

Here’s how it works:
- **Booking opens February 1, 2027.** We’ll email you that morning.
- **Pick any room:** cryotherapy, red light, compression or the massage chairs.
- **No card needed.** New guests 18+, one per person. You’ll sign a waiver and complete a quick health screening first.

Want unlimited? Founding members get every room, as often as they like, for **$99 a month**, and pay nothing until we open.$q$,
  button_label = $q$See the four rooms$q$, button_url = $q${{services_link}}$q$, updated_at = now()
 where name in ($q$1 · Founding offer$q$, $q$1 · Free session saved$q$);

update public.email_templates set name = $q$2 · Inside the four rooms$q$, subject = $q$Inside RKVR: four rooms, one membership$q$, preheader = $q$Cold, light, pressure and massage.$q$, mode = 'simple',
  headline = $q$Four rooms. One membership.$q$, body = $q$Hi {{first_name}},

Here’s what’s waiting for you at RKVR {{location}}:

- **Whole-body cryotherapy (2–3 minutes).** Dry, sub-zero air, down to −115°F. No ice bath, no water. Gloves, socks and slippers provided.
- **Red light (10–20 minutes).** A private booth between two full-height panels of warm red and near-infrared light. Goggles provided.
- **Compression (20–30 minutes).** Recline in a zero-gravity chair while air boots fill and release in waves. Fully clothed.
- **Massage chairs (15–20 minutes).** Full-body programs for your back, neck, shoulders and legs.

Your free session works in any of them.$q$,
  button_label = $q$Take the tour$q$, button_url = $q${{tour_link}}$q$, updated_at = now()
 where name in ($q$2 · Your first visit$q$, $q$2 · Inside the four rooms$q$);

update public.email_templates set name = $q$3 · How founding membership works$q$, subject = $q$$99 now, $149 later: how founding membership works$q$, preheader = $q$Lock in the founding rate. Pay nothing until we open.$q$, mode = 'simple',
  headline = $q$$99 now. $149 later.$q$, body = $q$Hi {{first_name}},

Founding membership is the best price RKVR will offer:

- **$99 a month, unlimited.** Every room, as often as you like.
- **Pay nothing until we open.** Your first $99 is charged on opening day, then monthly.
- **Your rate stays $99** for as long as your membership stays continuously active.
- **After February 2027,** new members pay $149 a month.
- **Cancel any time** with 30 days’ notice. Cancel within 5 business days of joining, or before your first charge, and you pay nothing.

Come 3 times a week and it works out to about $7.62 a visit.$q$,
  button_label = $q$Lock in $99 a month$q$, button_url = $q${{join_link}}$q$, updated_at = now()
 where name in ($q$3 · How Unlimited works$q$, $q$3 · How founding membership works$q$);

update public.email_templates set name = $q$4 · Not sure about unlimited?$q$, subject = $q$Not sure about unlimited? Start free.$q$, preheader = $q$A free first session, $39 drop-ins and a $69 day pass.$q$, mode = 'simple',
  headline = $q$Try it your way.$q$, body = $q$Hi {{first_name}},

Unlimited isn’t for everyone on day one. Here are the other ways in:

- **First session: free.** Any room, one per person. Yours is already saved.
- **Single session: $39.** One session in the room of your choice.
- **Day pass: $69.** Unlimited sessions in every room for 24 hours. Do all four.

And if you love it, the founding rate of $99 a month is there until February 2027.$q$,
  button_label = $q$See prices and passes$q$, button_url = $q${{join_link}}$q$, updated_at = now()
 where name in ($q$4 · Try one session$q$, $q$4 · Not sure about unlimited?$q$);

update public.email_templates set name = $q$5 · Lock in $99$q$, subject = $q$Lock in $99 before it’s $149$q$, preheader = $q$The founding rate is offered until February 2027.$q$, mode = 'simple',
  headline = $q$The founding rate won’t last.$q$, body = $q$Hi {{first_name}},

A quick reminder: RKVR’s founding rate is **$99 a month** for unlimited recovery, and it’s offered until February 2027. After that, new members pay $149 a month.

Join now and pay nothing until we open. Your rate stays $99 for as long as your membership stays continuously active.$q$,
  button_label = $q$Lock in $99 a month$q$, button_url = $q${{join_link}}$q$, updated_at = now()
 where name in ($q$5 · Last call$q$, $q$5 · Lock in $99$q$);

-- ===== 20261202000014_new_offer.sql =====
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

-- ===== 20261202000015_gifts.sql =====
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

-- ===== 20261202000016_campaigns_pages.sql =====
-- Landing pages HQ can edit, and the ad campaigns that point at them.
--   landing_pages  content of each page at rkvr.netlify.app/offer/<slug> (the first one is the Mission Valley page)
--   ad_campaigns   a marketing campaign (e.g. the firm's TikTok holiday ads): platform, partner, page, nurture drip,
--                  dates and budget. Its slug is the utm_campaign in the ad link, which is how results are counted.
--   page_views     one row per visit to a landing page (for conversion rates)
-- Leads, gifts and memberships remember the page and campaign they came from.

create table if not exists public.landing_pages (
  id           uuid primary key default gen_random_uuid(),
  slug         text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{0,40}$'),
  name         text not null,
  spa_id       uuid references public.spas (id) on delete set null,
  status       text not null default 'draft' check (status in ('draft', 'live')),
  eyebrow      text,
  headline     text,
  headline_accent text,                 -- the part of the headline shown in ice blue
  intro        text,
  chips        text[] not null default '{}',
  hero         text not null default 'cryo' check (hero in ('cryo', 'red', 'comp', 'chair')),
  tabs         text[] not null default '{join,month,session,keep}',   -- which choices show, in order
  default_tab  text not null default 'join' check (default_tab in ('join', 'month', 'session', 'keep')),
  seo_title    text,
  updated_by   uuid references public.profiles (id) on delete set null,
  updated_at   timestamptz not null default now(),
  created_at   timestamptz not null default now()
);

create table if not exists public.ad_campaigns (
  id              uuid primary key default gen_random_uuid(),
  name            text not null,
  slug            text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{0,60}$'),
  platform        text not null default 'tiktok' check (platform in ('tiktok', 'facebook', 'instagram', 'google', 'youtube', 'email', 'other')),
  partner_id      uuid references public.lead_partners (id) on delete set null,
  landing_page_id uuid references public.landing_pages (id) on delete set null,
  drip_id         uuid references public.drips (id) on delete set null,     -- nurture for this campaign's leads (else the usual drips)
  status          text not null default 'active' check (status in ('active', 'paused', 'ended')),
  starts_on       date,
  ends_on         date,
  budget_cents    int,
  notes           text,
  updated_by      uuid references public.profiles (id) on delete set null,
  updated_at      timestamptz not null default now(),
  created_at      timestamptz not null default now()
);

create table if not exists public.page_views (
  id              bigint generated always as identity primary key,
  landing_page_id uuid references public.landing_pages (id) on delete cascade,
  campaign_id     uuid references public.ad_campaigns (id) on delete set null,
  source          text,
  visitor         text,              -- random id kept in the visitor's browser for the session (no personal data)
  created_at      timestamptz not null default now()
);
create index if not exists page_views_page on public.page_views (landing_page_id, created_at);
create index if not exists page_views_campaign on public.page_views (campaign_id, created_at);

alter table public.leads       add column if not exists landing_page_id uuid references public.landing_pages (id) on delete set null;
alter table public.leads       add column if not exists campaign_id uuid references public.ad_campaigns (id) on delete set null;
alter table public.gifts       add column if not exists landing_page_id uuid references public.landing_pages (id) on delete set null;
alter table public.gifts       add column if not exists campaign_id uuid references public.ad_campaigns (id) on delete set null;
alter table public.memberships add column if not exists landing_page_id uuid references public.landing_pages (id) on delete set null;
alter table public.memberships add column if not exists campaign_id uuid references public.ad_campaigns (id) on delete set null;

-- Access: page content is public (it's on the web anyway); campaigns and visits are HQ's
alter table public.landing_pages enable row level security;
alter table public.ad_campaigns enable row level security;
alter table public.page_views enable row level security;
drop policy if exists "pages public read" on public.landing_pages;
create policy "pages public read" on public.landing_pages for select using (true);
drop policy if exists "pages super write" on public.landing_pages;
create policy "pages super write" on public.landing_pages for all using (public.is_super()) with check (public.is_super());
drop policy if exists "campaigns hq read" on public.ad_campaigns;
create policy "campaigns hq read" on public.ad_campaigns for select using (public.is_hq_staff());
drop policy if exists "campaigns super write" on public.ad_campaigns;
create policy "campaigns super write" on public.ad_campaigns for all using (public.is_super()) with check (public.is_super());
drop policy if exists "views hq read" on public.page_views;
create policy "views hq read" on public.page_views for select using (public.is_hq_staff());
grant select on public.landing_pages to anon, authenticated;
grant insert, update, delete on public.landing_pages to authenticated;
grant select, insert, update, delete on public.ad_campaigns to authenticated;
grant select on public.page_views to authenticated;
grant all on public.landing_pages, public.ad_campaigns, public.page_views to service_role;

-- Results per campaign and per page, counted in the database
create or replace function public.campaign_stats() returns table (campaign_id uuid, visits bigint, leads bigint, members bigint, joins bigint, gifts bigint, gift_cents bigint)
language sql stable security definer set search_path = public as $$
  select c.id,
    (select count(*) from public.page_views v where v.campaign_id = c.id),
    (select count(*) from public.leads l where l.campaign_id = c.id),
    (select count(*) from public.leads l where l.campaign_id = c.id and l.status = 'member'),
    (select count(*) from public.memberships m where m.campaign_id = c.id and m.status in ('active', 'past_due', 'paused')),
    (select count(*) from public.gifts g where g.campaign_id = c.id and g.status in ('paid', 'sent', 'redeemed')),
    (select coalesce(sum(g.amount_cents), 0) from public.gifts g where g.campaign_id = c.id and g.status in ('paid', 'sent', 'redeemed'))
  from public.ad_campaigns c where public.is_hq_staff();
$$;
create or replace function public.page_stats() returns table (landing_page_id uuid, visits bigint, leads bigint, joins bigint, gifts bigint, gift_cents bigint)
language sql stable security definer set search_path = public as $$
  select p.id,
    (select count(*) from public.page_views v where v.landing_page_id = p.id),
    (select count(*) from public.leads l where l.landing_page_id = p.id),
    (select count(*) from public.memberships m where m.landing_page_id = p.id and m.status in ('active', 'past_due', 'paused')),
    (select count(*) from public.gifts g where g.landing_page_id = p.id and g.status in ('paid', 'sent', 'redeemed')),
    (select coalesce(sum(g.amount_cents), 0) from public.gifts g where g.landing_page_id = p.id and g.status in ('paid', 'sent', 'redeemed'))
  from public.landing_pages p where public.is_hq_staff();
$$;
grant execute on function public.campaign_stats(), public.page_stats() to authenticated;

-- Leads remember their page and campaign (from the form, or the utm_campaign in the ad link)
create or replace function public.lead_attribution() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.campaign_id is null and new.utm_campaign is not null then
    select id into new.campaign_id from public.ad_campaigns where slug = lower(new.utm_campaign);
  end if;
  if new.landing_page_id is null and new.campaign_id is not null then
    select landing_page_id into new.landing_page_id from public.ad_campaigns where id = new.campaign_id;
  end if;
  return new;
end $$;
drop trigger if exists leads_attribution on public.leads;
create trigger leads_attribution before insert on public.leads for each row execute function public.lead_attribution();

-- capture_lead: also takes the landing page slug
create or replace function public.capture_lead(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  em text := lower(trim(p ->> 'email'));
  spa uuid;
  page uuid;
  rec public.leads;
  is_new boolean := false;
  prof uuid;
  member boolean := false;
begin
  if em is null or em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid_email'; end if;
  select id, spa_id into page, spa from public.landing_pages where slug = nullif(p ->> 'page', '');
  if spa is null then select id into spa from public.spas where slug = coalesce(nullif(p ->> 'spa', ''), 'mission-valley'); end if;
  select id into prof from public.profiles where lower(email) = em limit 1;
  if prof is not null then
    select exists (select 1 from public.memberships m where m.client_id = prof and m.status = 'active') into member;
  end if;

  insert into public.leads as l (spa_id, first_name, last_name, email, phone, email_opt_in, sms_opt_in, source, partner_id,
                                 utm_source, utm_medium, utm_campaign, utm_content, utm_term, landing_url, profile_id, status, member_at, landing_page_id)
  values (spa, nullif(left(trim(p ->> 'first_name'), 80), ''), nullif(left(trim(p ->> 'last_name'), 80), ''), em,
          nullif(left(trim(p ->> 'phone'), 40), ''), coalesce((p ->> 'email_opt_in')::boolean, true), coalesce((p ->> 'sms_opt_in')::boolean, false),
          coalesce(nullif(p ->> 'source', ''), 'website'), nullif(p ->> 'partner_id', '')::uuid,
          left(p ->> 'utm_source', 120), left(p ->> 'utm_medium', 120), left(p ->> 'utm_campaign', 200), left(p ->> 'utm_content', 200), left(p ->> 'utm_term', 200),
          left(p ->> 'landing_url', 500), prof, case when member then 'member' else 'new' end, case when member then now() end, page)
  on conflict (lower(email)) do update set
    first_name  = coalesce(l.first_name, excluded.first_name),
    last_name   = coalesce(l.last_name, excluded.last_name),
    phone       = coalesce(l.phone, excluded.phone),
    spa_id      = coalesce(l.spa_id, excluded.spa_id),
    sms_opt_in  = l.sms_opt_in or excluded.sms_opt_in,
    status      = case when l.status in ('unsubscribed', 'closed') and excluded.email_opt_in then 'new' else l.status end,
    email_opt_in = case when l.status in ('unsubscribed', 'closed') and excluded.email_opt_in then true else l.email_opt_in end,
    profile_id  = coalesce(l.profile_id, excluded.profile_id),
    touches     = l.touches + 1,
    last_seen_at = now()
  returning * into rec;
  is_new := rec.touches = 1;
  return jsonb_build_object('id', rec.id, 'new', is_new, 'status', rec.status);
end $$;

-- Nurture: a lead from a campaign with its own drip gets that drip (and not the general ones)
create or replace function public.enroll_leads() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with ins as (
    insert into public.drip_enrollments (drip_id, lead_id, step, next_at)
    select d.id, l.id, 1, now() + make_interval(days => coalesce(s.wait_days, 0))
      from public.leads l
      left join public.ad_campaigns c on c.id = l.campaign_id
      join public.drips d on d.status = 'active'
                         and ((c.drip_id is not null and d.id = c.drip_id)
                           or (c.drip_id is null and (d.spa_id is null or l.spa_id = d.spa_id)
                               and (cardinality(d.sources) = 0 or l.source = any (d.sources))
                               and not exists (select 1 from public.ad_campaigns c2 where c2.drip_id = d.id)))   -- a campaign's own drip is only for its leads
      join public.drip_steps s on s.drip_id = d.id and s.position = 1
     where l.status in ('new', 'nurturing') and l.email_opt_in
       and l.created_at >= coalesce(d.enroll_since, d.created_at)
    on conflict (drip_id, lead_id) do nothing
    returning lead_id)
  update public.leads set status = 'nurturing' where id in (select lead_id from ins) and status = 'new';
  get diagnostics n = row_count;
  return n;
end $$;

-- The current page becomes the first landing page, live at /offer/ (and /offer/mission-valley)
insert into public.landing_pages (slug, name, spa_id, status, eyebrow, headline, headline_accent, intro, chips, hero, tabs, default_tab, seo_title)
select 'mission-valley', 'Mission Valley · Founding', s.id, 'live',
  'Opening soon · Mission Valley, San Diego', 'Unlimited', 'recovery.',
  'Cryotherapy, red light, compression and massage chairs under one roof. **Your first session is free.** Then $99 a month for unlimited founding membership.',
  '{"$99/mo founding rate","Nothing charged until Feb 1","First session free","Gift it for the holidays"}', 'cryo', '{join,month,session,keep}', 'join',
  'RKVR Mission Valley · Unlimited recovery for $99 a month'
  from public.spas s where s.slug = 'mission-valley'
on conflict (slug) do nothing;

-- ===== 20261202000017_invite_names.sql =====
-- Team invites carry the person's first and last name.
-- When the invite is used, the name goes on their profile (unless they already have one).
alter table public.team_invites add column if not exists first_name text;
alter table public.team_invites add column if not exists last_name text;

create or replace function public.apply_team_invite(p_id uuid, p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare
  inv public.team_invites;
  nm text;
begin
  select * into inv from public.team_invites where email = lower(p_email) and accepted_at is null;
  if not found then return; end if;
  nm := nullif(trim(concat_ws(' ', nullif(trim(inv.first_name), ''), nullif(trim(inv.last_name), ''))), '');
  update public.profiles
     set role = inv.role,
         full_name = coalesce(nullif(trim(full_name), ''), nm)
   where id = p_id;
  if inv.role = 'operator' and inv.spa_id is not null then
    update public.spas set operator_id = p_id where id = inv.spa_id;
  end if;
  if inv.role = 'hq_admin' then
    insert into public.hq_staff_spas (profile_id, spa_id)
    select p_id, x from unnest(inv.spa_ids || case when inv.spa_id is null then '{}'::uuid[] else array[inv.spa_id] end) x
    on conflict do nothing;
  end if;
  update public.team_invites set accepted_at = now() where email = inv.email;
end;
$$;
