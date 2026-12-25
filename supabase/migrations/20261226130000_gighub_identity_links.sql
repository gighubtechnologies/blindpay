-- Secure, server-managed association between a verified Gighub provider and a BlindPay account.
-- This migration creates no client-facing access and does not move or reserve funds.

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;

create table if not exists public.gighub_identity_links (
  id uuid primary key default gen_random_uuid(),
  blindpay_user_id uuid not null references auth.users(id) on delete restrict,
  gighub_auth_user_id uuid not null,
  gighub_profile_id uuid not null,
  status text not null default 'active'
    check (status in ('active', 'revoked')),
  linked_at timestamptz not null default now(),
  revoked_at timestamptz,
  updated_at timestamptz not null default now(),
  constraint gighub_identity_links_status_timestamp_check
    check (
      (status = 'active' and revoked_at is null)
      or (status = 'revoked' and revoked_at is not null)
    )
);

-- A BlindPay account can represent only one Gighub provider identity, and a
-- Gighub provider identity can be linked to only one active BlindPay account.
create unique index if not exists gighub_identity_links_active_blindpay_uidx
  on public.gighub_identity_links (blindpay_user_id)
  where status = 'active';

create unique index if not exists gighub_identity_links_active_gighub_profile_uidx
  on public.gighub_identity_links (gighub_profile_id)
  where status = 'active';

create index if not exists gighub_identity_links_gighub_auth_idx
  on public.gighub_identity_links (gighub_auth_user_id);

alter table public.gighub_identity_links enable row level security;
revoke all on table public.gighub_identity_links from public, anon, authenticated;
grant all on table public.gighub_identity_links to service_role;

comment on table public.gighub_identity_links is
  'Server-only cross-project identity links. gighub_profile_id is the Gighub profiles.id referenced by jobs.provider_id; gighub_auth_user_id is the separate Gighub auth.users.id. Both are verified server-side from the Gighub access token before insertion.';

create or replace function private.guard_gighub_identity_link()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if new.blindpay_user_id is distinct from old.blindpay_user_id
      or new.gighub_auth_user_id is distinct from old.gighub_auth_user_id
      or new.gighub_profile_id is distinct from old.gighub_profile_id
      or new.linked_at is distinct from old.linked_at then
      raise exception 'Linked account identities are immutable';
    end if;

    if new.status is distinct from old.status
      and not (old.status = 'active' and new.status = 'revoked') then
      raise exception 'Invalid identity link transition: % -> %', old.status, new.status;
    end if;

    new.updated_at := now();
  end if;

  if tg_op = 'INSERT' and (new.status <> 'active' or new.revoked_at is not null) then
    raise exception 'New identity links must start active';
  end if;

  if new.status = 'revoked' and new.revoked_at is null then
    new.revoked_at := now();
  end if;

  return new;
end;
$$;

revoke all on function private.guard_gighub_identity_link() from public, anon, authenticated;

drop trigger if exists gighub_identity_links_guard on public.gighub_identity_links;
create trigger gighub_identity_links_guard
before insert or update on public.gighub_identity_links
for each row execute function private.guard_gighub_identity_link();
