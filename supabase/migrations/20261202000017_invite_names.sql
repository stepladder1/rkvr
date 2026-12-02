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
