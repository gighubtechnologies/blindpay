-- BlindPay escrow release intent foundation.
-- This records a proposed release only. It never calls a payment provider,
-- changes wallet balances, or posts a ledger journal.

create table if not exists public.escrow_release_intents (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete restrict,
  gighub_job_id uuid not null,
  provider_user_ref text not null check (length(trim(provider_user_ref)) between 3 and 200),
  beneficiary_profile_ref text not null check (length(trim(beneficiary_profile_ref)) between 3 and 200),
  rail text not null check (rail in ('mtn_momo', 'airtel_money', 'bank')),
  amount numeric(20,2) not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  status text not null default 'pending_approval'
    check (status in ('pending_approval', 'approved', 'submitted', 'processing', 'paid', 'failed', 'cancelled', 'reversed')),
  idempotency_key text not null unique check (length(trim(idempotency_key)) between 16 and 128),
  provider_reference text unique,
  provider_transaction_id text,
  approved_by uuid references auth.users(id) on delete set null,
  approved_at timestamptz,
  submitted_at timestamptz,
  settled_at timestamptz,
  failed_at timestamptz,
  reversed_at timestamptz,
  failure_code text,
  failure_message text,
  provider_metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint escrow_release_intents_one_per_order unique(order_id),
  constraint escrow_release_intents_one_per_gighub_job unique(gighub_job_id),
  constraint escrow_release_intents_approval_fields_check
    check ((status not in ('approved','submitted','processing','paid','failed','reversed')
      or (approved_by is not null and approved_at is not null))),
  constraint escrow_release_intents_submission_fields_check
    check (status not in ('submitted','processing','paid','failed','reversed')
      or (provider_reference is not null and submitted_at is not null)),
  constraint escrow_release_intents_settlement_fields_check
    check (status not in ('paid','reversed') or settled_at is not null),
  constraint escrow_release_intents_reversal_fields_check
    check (status <> 'reversed' or reversed_at is not null)
);

create index if not exists escrow_release_intents_status_created_idx
  on public.escrow_release_intents(status, created_at desc);
create index if not exists escrow_release_intents_provider_transaction_idx
  on public.escrow_release_intents(provider_transaction_id)
  where provider_transaction_id is not null;

alter table public.escrow_release_intents enable row level security;
revoke all on table public.escrow_release_intents from public, anon, authenticated;
grant all on table public.escrow_release_intents to service_role;

create or replace function private.guard_escrow_release_intent()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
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

    new.updated_at := now();
  end if;

  return new;
end;
$$;

drop trigger if exists escrow_release_intents_guard on public.escrow_release_intents;
create trigger escrow_release_intents_guard
before update on public.escrow_release_intents
for each row execute function private.guard_escrow_release_intent();

create or replace function public.create_escrow_release_intent(
  p_order_id uuid,
  p_gighub_job_id uuid,
  p_provider_user_ref text,
  p_beneficiary_profile_ref text,
  p_rail text,
  p_amount numeric,
  p_currency text,
  p_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
  v_existing public.escrow_release_intents%rowtype;
  v_held numeric(20,2);
  v_created public.escrow_release_intents%rowtype;
  v_currency text := upper(trim(p_currency));
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Service role required' using errcode = '42501';
  end if;

  if p_order_id is null or p_gighub_job_id is null then
    raise exception 'Order and Gighub job references are required' using errcode = '22023';
  end if;
  if p_provider_user_ref is null or length(trim(p_provider_user_ref)) not between 3 and 200 then
    raise exception 'A valid provider reference is required' using errcode = '22023';
  end if;
  if p_beneficiary_profile_ref is null or length(trim(p_beneficiary_profile_ref)) not between 3 and 200 then
    raise exception 'A verified beneficiary profile reference is required' using errcode = '22023';
  end if;
  if p_rail not in ('mtn_momo','airtel_money','bank') then
    raise exception 'Unsupported payout rail' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
    raise exception 'A positive amount with at most two decimal places is required' using errcode = '22023';
  end if;
  if v_currency !~ '^[A-Z]{3}$' then
    raise exception 'Invalid currency' using errcode = '22023';
  end if;
  if p_idempotency_key is null or length(trim(p_idempotency_key)) not between 16 and 128 then
    raise exception 'A valid idempotency key is required' using errcode = '22023';
  end if;

  select * into v_existing
  from public.escrow_release_intents
  where idempotency_key = trim(p_idempotency_key)
  for update;

  if found then
    if v_existing.order_id <> p_order_id
      or v_existing.gighub_job_id <> p_gighub_job_id
      or v_existing.provider_user_ref <> trim(p_provider_user_ref)
      or v_existing.beneficiary_profile_ref <> trim(p_beneficiary_profile_ref)
      or v_existing.rail <> p_rail
      or v_existing.amount <> p_amount
      or v_existing.currency <> v_currency then
      raise exception 'Idempotency key was reused with different release details' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'release_intent_id', v_existing.id,
      'status', v_existing.status,
      'amount', v_existing.amount,
      'currency', v_existing.currency,
      'idempotent_replay', true
    );
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'BlindPay order not found' using errcode = 'P0002';
  end if;
  if v_order.amount is null or v_order.amount <> p_amount then
    raise exception 'Release amount does not match the BlindPay order amount' using errcode = '22023';
  end if;

  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_held
  from public.escrow_ledger_entries
  where order_id = p_order_id
    and account_code = 'customer_funds_held'
    and currency = v_currency;

  if v_held < p_amount then
    raise exception 'Insufficient posted escrow funds for this release' using errcode = '22003';
  end if;

  insert into public.escrow_release_intents (
    order_id, gighub_job_id, provider_user_ref, beneficiary_profile_ref,
    rail, amount, currency, idempotency_key
  ) values (
    p_order_id, p_gighub_job_id, trim(p_provider_user_ref),
    trim(p_beneficiary_profile_ref), p_rail, p_amount, v_currency,
    trim(p_idempotency_key)
  )
  returning * into v_created;

  return jsonb_build_object(
    'release_intent_id', v_created.id,
    'status', v_created.status,
    'amount', v_created.amount,
    'currency', v_created.currency,
    'idempotent_replay', false
  );
end;
$$;

revoke all on function public.create_escrow_release_intent(uuid,uuid,text,text,text,numeric,text,text)
  from public, anon, authenticated;
grant execute on function public.create_escrow_release_intent(uuid,uuid,text,text,text,numeric,text,text)
  to service_role;

comment on table public.escrow_release_intents is
  'Server-only payout release intents linked to Gighub jobs. Creation requires matching BlindPay order amount and posted customer_funds_held ledger balance. No provider payment is initiated by this table or RPC.';
