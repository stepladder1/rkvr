-- Referral codes for Phenix salon tenants.
-- A tenant gets a code at the spa: self-serve on the Check-in iPad, or from the spa manager in RKVR Pro.
-- One active code per mobile number: asking again returns the code they already have.
-- The code is texted to the tenant by the sms-cron function (code_sms_at marks it as handled).

create table if not exists public.referral_codes (
  id           uuid primary key default gen_random_uuid(),
  code         text not null unique,
  tenant_name  text not null,
  business     text,                     -- what they do: hair, lashes, nails…
  suite        text,                     -- their Phenix suite number
  phone        text not null,            -- 10 digits
  email        text,
  spa_id       uuid references public.spas (id) on delete set null,   -- the RKVR spa in their Phenix building
  source       text not null check (source in ('kiosk', 'pro', 'hq')),
  status       text not null default 'active' check (status in ('active', 'disabled')),
  created_by   uuid references public.profiles (id) on delete set null,
  created_at   timestamptz not null default now(),
  code_sms_at  timestamptz
);
create unique index if not exists referral_codes_one_per_phone on public.referral_codes (phone) where status = 'active';
create index if not exists referral_codes_spa on public.referral_codes (spa_id, created_at desc);

alter table public.referral_codes enable row level security;
drop policy if exists "referral codes read" on public.referral_codes;
create policy "referral codes read" on public.referral_codes for select
  using (public.is_hq() or (spa_id is not null and public.is_my_spa(spa_id)));
drop policy if exists "hq referral codes" on public.referral_codes;
create policy "hq referral codes" on public.referral_codes for update
  using (public.is_hq()) with check (public.is_hq());
grant select, update on public.referral_codes to authenticated;
grant all on public.referral_codes to service_role;

-- Get a tenant's code, creating it if they don't have one yet. Staff of that spa (or HQ) only.
-- Codes are easy to say out loud: first 3 letters of the first name + first 3 of the last name + 2 digits (JORALV21).
create or replace function public.referral_code_get(spa_slug text, p_name text, p_phone text,
  p_suite text default null, p_business text default null, p_email text default null, p_source text default 'pro')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s public.spas := public.desk_spa(spa_slug);
  ph text := public.digits10(p_phone);
  nm text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
  r public.referral_codes;
  parts text[]; a text; b text; c text; tries int := 0;
begin
  if length(ph) <> 10 then raise exception 'Enter a 10-digit mobile number'; end if;
  if p_source not in ('kiosk', 'pro', 'hq') then raise exception 'Unknown source'; end if;

  select * into r from public.referral_codes where phone = ph and status = 'active';
  if found then
    return jsonb_build_object('code', r.code, 'name', r.tenant_name, 'existing', true);
  end if;

  if position(' ' in nm) = 0 then raise exception 'Enter a first and last name'; end if;
  parts := string_to_array(upper(regexp_replace(nm, '[^A-Za-z ]', '', 'g')), ' ');
  a := rpad(coalesce(parts[1], ''), 3, 'X');
  b := rpad(coalesce(parts[array_length(parts, 1)], ''), 3, 'X');
  loop
    c := left(a, 3) || left(b, 3) || (10 + floor(random() * 90))::int;
    exit when not exists (select 1 from public.referral_codes where code = c);
    tries := tries + 1;
    if tries > 50 then raise exception 'Couldn’t make a code. Try again.'; end if;
  end loop;

  insert into public.referral_codes (code, tenant_name, business, suite, phone, email, spa_id, source, created_by)
  values (c, nm, nullif(trim(p_business), ''), nullif(trim(p_suite), ''), ph, nullif(lower(trim(p_email)), ''), s.id, p_source, auth.uid())
  returning * into r;
  return jsonb_build_object('code', r.code, 'name', r.tenant_name, 'existing', false);
end $$;
revoke all on function public.referral_code_get(text, text, text, text, text, text, text) from public, anon;
grant execute on function public.referral_code_get(text, text, text, text, text, text, text) to authenticated;

-- Texts about referral codes are logged like the others
alter table public.sms_log drop constraint if exists sms_log_kind_check;
alter table public.sms_log add constraint sms_log_kind_check
  check (kind in ('confirm', 'reminder', 'welcome', 'staff', 'test', 'inbound', 'referral'));
