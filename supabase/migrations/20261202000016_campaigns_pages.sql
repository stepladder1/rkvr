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
