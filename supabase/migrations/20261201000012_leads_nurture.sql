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
do $$
declare
  t1 uuid; t2 uuid; t3 uuid; t4 uuid; t5 uuid; d uuid; mv uuid;
begin
  if exists (select 1 from public.email_templates) then return; end if;
  select id into mv from public.spas where slug = 'mission-valley';

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ('1 · Founding offer', 'Your RKVR founding rate: $99 a month', 'Unlimited recovery at RKVR {{location}}.',
   'Recovery, unlimited.',
   E'Hi {{first_name}},\n\nThanks for your interest in RKVR {{location}}. We''re a recovery and wellness spa, and our founding members get unlimited recovery services for **$99 a month**.\n\nUnlimited covers:\n- Whole-body and localized cryotherapy\n- Full-body red light and infrared sauna\n- Compression therapy\n- Massage chair\n\nJoin by December 31 and keep $99 for as long as you stay. After that, RKVR Unlimited is $129 a month.',
   'Claim the founding rate', '{{join_link}}') returning id into t1;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ('2 · Your first visit', 'What a visit to RKVR looks like', 'Book, check in, recover. Here''s how it works.',
   'Your first visit, step by step',
   E'Hi {{first_name}},\n\nNew to recovery? Here''s how a visit to RKVR {{location}} works:\n\n- **Book in the app or online.** Pick up to 3 services and a time that suits you.\n- **Check in** on the iPad when you arrive, or from your phone.\n- **Recover.** Our team walks you through each service.\n- **Come back whenever you like.** Members book again without paying per visit.\n\nYou''ll find us at {{address}}.',
   'See the services', '{{services_link}}') returning id into t2;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ('3 · How Unlimited works', 'How RKVR Unlimited works', 'One price, unlimited recovery services.',
   'One price. Unlimited recovery.',
   E'Hi {{first_name}},\n\nRKVR Unlimited is simple:\n\n- **$99 a month** at the founding rate ($129 after December 31)\n- **Unlimited recovery services:** cryotherapy, red light, infrared sauna, compression and massage chair\n- **Up to 3 services per visit**\n- **IV drips and wellness visits** à la carte, only when you want them\n- **Billed monthly, cancel any time** from your account',
   'Join RKVR Unlimited', '{{join_link}}') returning id into t3;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ('4 · Try one session', 'Not ready to join? Try one session', 'Book a single service and see how you feel.',
   'Start with one session',
   E'Hi {{first_name}},\n\nIf you''d like to try RKVR before you join, book a single service à la carte. Pay when you book or at your visit.\n\nWhen you''re ready, the founding rate is waiting: **$99 a month** for unlimited recovery.',
   'Book a session', '{{book_link}}') returning id into t4;

  insert into public.email_templates (name, subject, preheader, headline, body, button_label, button_url) values
  ('5 · Last call', 'The $99 founding rate ends December 31', 'Lock in $99 a month for as long as you stay.',
   'Last call for the founding rate',
   E'Hi {{first_name}},\n\nA quick reminder: RKVR''s founding rate of **$99 a month** for unlimited recovery is available until December 31.\n\nJoin before then and you keep that price for as long as you stay. After that, RKVR Unlimited is $129 a month.',
   'Lock in $99 a month', '{{join_link}}') returning id into t5;

  insert into public.drips (name, spa_id, status) values ('Mission Valley founding members', mv, 'draft') returning id into d;
  insert into public.drip_steps (drip_id, position, wait_days, template_id) values
    (d, 1, 0, t1), (d, 2, 2, t2), (d, 3, 3, t3), (d, 4, 4, t4), (d, 5, 5, t5);
end $$;
