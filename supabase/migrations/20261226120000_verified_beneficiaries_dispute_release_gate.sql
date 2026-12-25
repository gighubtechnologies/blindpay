-- Verified payout beneficiaries and fail-closed dispute gating.
-- Destination details are stored only as application-encrypted ciphertext.
-- This migration does not call a payment provider or move funds.

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;

create table if not exists public.payout_beneficiaries (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete restrict,
  provider_user_ref text not null
    check (length(trim(provider_user_ref)) between 3 and 200),
  rail text not null
    check (rail in ('mtn_momo', 'airtel_money', 'bank')),
  currency text not null default 'UGX'
    check (currency = 'UGX'),
  beneficiary_name text not null
    check (length(trim(beneficiary_name)) between 2 and 200),
  destination_ciphertext text not null
    check (length(trim(destination_ciphertext)) >= 32),
  destination_fingerprint text not null
    check (destination_fingerprint ~ '^[0-9a-f]{64}$'),
  verification_status text not null default 'pending'
    check (verification_status in ('pending', 'verified', 'rejected', 'disabled')),
  verified_by uuid references auth.users(id) on delete set null,
  verified_at timestamptz,
  verification_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint payout_beneficiaries_verified_fields_check
    check (
      (verification_status <> 'verified')
      or (verified_by is not null and verified_at is not null)
    ),
  constraint payout_beneficiaries_destination_unique
    unique (provider_user_ref, rail, destination_fingerprint)
);

create index if not exists payout_beneficiaries_user_status_idx
  on public.payout_beneficiaries(user_id, verification_status, created_at desc);
create index if not exists payout_beneficiaries_provider_ref_idx
  on public.payout_beneficiaries(provider_user_ref);

alter table public.payout_beneficiaries enable row level security;
revoke all on table public.payout_beneficiaries from public, anon, authenticated;
grant all on table public.payout_beneficiaries to service_role;

comment on table public.payout_beneficiaries is
  'Server-only payout recipients. destination_ciphertext must be encrypted by a trusted application service; destination_fingerprint must be a keyed HMAC, never a plain hash of a phone or bank account.';

create or replace function private.guard_payout_beneficiary()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if new.user_id is distinct from old.user_id
      or new.provider_user_ref is distinct from old.provider_user_ref
      or new.rail is distinct from old.rail
      or new.currency is distinct from old.currency
      or new.destination_ciphertext is distinct from old.destination_ciphertext
      or new.destination_fingerprint is distinct from old.destination_fingerprint then
      raise exception 'Beneficiary identity and destination are immutable; create a new beneficiary instead';
    end if;

    if new.verification_status is distinct from old.verification_status
      and not (
        (old.verification_status = 'pending' and new.verification_status in ('verified','rejected','disabled'))
        or (old.verification_status = 'rejected' and new.verification_status = 'disabled')
        or (old.verification_status = 'verified' and new.verification_status = 'disabled')
      ) then
      raise exception 'Invalid beneficiary verification transition: % -> %',
        old.verification_status, new.verification_status;
    end if;

    new.updated_at := now();
  end if;

  if new.verification_status = 'verified'
    and (new.verified_by is null or new.verified_at is null) then
    raise exception 'Verified beneficiaries require reviewer and timestamp';
  end if;

  return new;
end;
$$;

drop trigger if exists payout_beneficiaries_guard on public.payout_beneficiaries;
create trigger payout_beneficiaries_guard
before insert or update on public.payout_beneficiaries
for each row execute function private.guard_payout_beneficiary();

create or replace function private.guard_escrow_release_intent_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_beneficiary public.payout_beneficiaries%rowtype;
begin
  select * into v_beneficiary
  from public.payout_beneficiaries b
  where b.id::text = new.beneficiary_profile_ref
    and b.provider_user_ref = new.provider_user_ref
    and b.rail = new.rail
    and b.currency = new.currency
    and b.verification_status = 'verified';

  if not found then
    raise exception 'A verified beneficiary matching the provider, payout rail, and currency is required'
      using errcode = '42501';
  end if;

  if exists (
    select 1
    from public.disputes d
    where d.order_id = new.order_id
      and lower(coalesce(d.status, '')) not in
        ('resolved', 'closed', 'rejected', 'cancelled', 'withdrawn')
  ) then
    raise exception 'An unresolved dispute blocks escrow release'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

drop trigger if exists escrow_release_intents_insert_gate on public.escrow_release_intents;
create trigger escrow_release_intents_insert_gate
before insert on public.escrow_release_intents
for each row execute function private.guard_escrow_release_intent_insert();

create or replace function private.guard_escrow_release_intent()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_beneficiary public.payout_beneficiaries%rowtype;
begin
  if tg_op = 'UPDATE' then
    if new.order_id <> old.order_id
      or new.gighub_job_id <> old.gighub_job_id
      or new.provider_user_ref <> old.provider_user_ref
      or new.beneficiary_profile_ref <> old.beneficiary_profile_ref
      or new.rail <> old.rail
      or new.amount <> old.amount
      or new.currency <> old.currency
      or new.idempotency_key <> old.idempotency_key then
      raise exception 'Escrow release identity and amount fields are immutable';
    end if;

    if new.status <> old.status and not (
      (old.status = 'pending_approval' and new.status in ('approved','cancelled'))
      or (old.status = 'approved' and new.status in ('submitted','cancelled'))
      or (old.status = 'submitted' and new.status in ('processing','paid','failed'))
      or (old.status = 'processing' and new.status in ('paid','failed'))
      or (old.status = 'paid' and new.status = 'reversed')
    ) then
      raise exception 'Invalid escrow release transition: % -> %', old.status, new.status;
    end if;

    if new.status in ('approved', 'submitted') and new.status is distinct from old.status then
      select * into v_beneficiary
      from public.payout_beneficiaries b
      where b.id::text = new.beneficiary_profile_ref
        and b.provider_user_ref = new.provider_user_ref
        and b.rail = new.rail
        and b.currency = new.currency
        and b.verification_status = 'verified';

      if not found then
        raise exception 'A currently verified matching beneficiary is required before approval or submission'
          using errcode = '42501';
      end if;

      if exists (
        select 1
        from public.disputes d
        where d.order_id = new.order_id
          and lower(coalesce(d.status, '')) not in
            ('resolved', 'closed', 'rejected', 'cancelled', 'withdrawn')
      ) then
        raise exception 'An unresolved dispute blocks escrow approval or submission'
          using errcode = '42501';
      end if;
    end if;

    new.updated_at := now();
  end if;

  return new;
end;
$$;

comment on function private.guard_escrow_release_intent_insert() is
  'Blocks release intent creation unless its recipient is verified and no unresolved order dispute exists.';
comment on function private.guard_escrow_release_intent() is
  'Enforces immutable release details, valid state transitions, and rechecks verified beneficiary and dispute status before approval or submission.';
