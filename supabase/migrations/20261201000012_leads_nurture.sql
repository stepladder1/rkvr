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
