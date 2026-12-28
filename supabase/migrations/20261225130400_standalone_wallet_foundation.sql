-- BlindPay standalone wallet foundation.
-- Additive only: preserves all existing wallets and transactions.

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

alter table public.wallets
  add column if not exists locked_balance numeric not null default 0,
  add column if not exists total_received numeric not null default 0,
  add column if not exists total_sent numeric not null default 0,
  add column if not exists status text not null default 'active',
  add column if not exists frozen_reason text,
  add column if not exists updated_at timestamptz not null default now();

create unique index if not exists wallets_user_currency_unique
  on public.wallets(user_id, currency)
  where user_id is not null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.wallets'::regclass
      and conname = 'wallets_status_check'
  ) then
    alter table public.wallets
      add constraint wallets_status_check
      check (status in ('active','frozen','suspended'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.wallets'::regclass
      and conname = 'wallets_locked_balance_nonnegative'
  ) then
    alter table public.wallets
      add constraint wallets_locked_balance_nonnegative
      check (locked_balance >= 0);
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.wallets'::regclass
      and conname = 'wallets_totals_nonnegative'
  ) then
    alter table public.wallets
      add constraint wallets_totals_nonnegative
      check (total_received >= 0 and total_sent >= 0);
  end if;
end $$;

create table if not exists public.wallet_transfers (
  id uuid primary key default gen_random_uuid(),
  sender_user_id uuid not null references auth.users(id) on delete restrict,
  recipient_user_id uuid not null references auth.users(id) on delete restrict,
  sender_wallet_id uuid not null references public.wallets(id) on delete restrict,
  recipient_wallet_id uuid not null references public.wallets(id) on delete restrict,
  amount numeric not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  status text not null default 'completed' check (status in ('completed','reversed')),
  idempotency_key text not null,
  description text,
  created_at timestamptz not null default now(),
  constraint wallet_transfers_not_self check (sender_user_id <> recipient_user_id),
  constraint wallet_transfers_idempotency_unique unique(sender_user_id, idempotency_key)
);

create index if not exists wallet_transfers_sender_created_idx
  on public.wallet_transfers(sender_user_id, created_at desc);
create index if not exists wallet_transfers_recipient_created_idx
  on public.wallet_transfers(recipient_user_id, created_at desc);

create table if not exists public.wallet_ledger_entries (
  id uuid primary key default gen_random_uuid(),
  transfer_id uuid not null references public.wallet_transfers(id) on delete restrict,
  wallet_id uuid not null references public.wallets(id) on delete restrict,
  user_id uuid not null references auth.users(id) on delete restrict,
  direction text not null check (direction in ('debit','credit')),
  amount numeric not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  idempotency_key text not null,
  description text,
  created_at timestamptz not null default now(),
  constraint wallet_ledger_one_side_per_transfer unique(transfer_id, direction),
  constraint wallet_ledger_idempotency_unique unique(idempotency_key, direction)
);

create index if not exists wallet_ledger_user_created_idx
  on public.wallet_ledger_entries(user_id, created_at desc);
create index if not exists wallet_ledger_wallet_created_idx
  on public.wallet_ledger_entries(wallet_id, created_at desc);

alter table public.wallet_transfers enable row level security;
alter table public.wallet_ledger_entries enable row level security;

drop policy if exists "Users can view their wallets" on public.wallets;
create policy "Wallet owners and admins can view wallets"
  on public.wallets for select to authenticated
  using (user_id = (select auth.uid()) or public.is_admin());

drop policy if exists "Users can insert wallets" on public.wallets;
drop policy if exists "Users can insert transactions" on public.transactions;
drop policy if exists "Users can view their transactions" on public.transactions;
create policy "Users and admins can view transactions"
  on public.transactions for select to authenticated
  using (user_id = (select auth.uid()) or public.is_admin());

create policy "Transfer participants and admins can view transfers"
  on public.wallet_transfers for select to authenticated
  using (
    sender_user_id = (select auth.uid())
    or recipient_user_id = (select auth.uid())
    or public.is_admin()
  );

create policy "Ledger owners and admins can view entries"
  on public.wallet_ledger_entries for select to authenticated
  using (user_id = (select auth.uid()) or public.is_admin());

revoke insert, update, delete, truncate, references, trigger
  on public.wallets from anon, authenticated;
revoke insert, update, delete, truncate, references, trigger
  on public.transactions from anon, authenticated;
revoke insert, update, delete, truncate, references, trigger
  on public.wallet_transfers from anon, authenticated;
revoke insert, update, delete, truncate, references, trigger
  on public.wallet_ledger_entries from anon, authenticated;

grant select on public.wallets, public.transactions,
  public.wallet_transfers, public.wallet_ledger_entries to authenticated;

create or replace function private.prevent_wallet_ledger_mutation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  raise exception 'Wallet ledger entries are immutable';
end;
$$;

drop trigger if exists wallet_ledger_entries_immutable on public.wallet_ledger_entries;
create trigger wallet_ledger_entries_immutable
before update or delete on public.wallet_ledger_entries
for each row execute function private.prevent_wallet_ledger_mutation();

create or replace function private.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, email, full_name)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name')
  )
  on conflict (id) do update
    set email = excluded.email,
        full_name = coalesce(public.profiles.full_name, excluded.full_name);

  insert into public.wallets (user_id, balance, currency, provider_type)
  values (new.id, 0, 'USD', 'user')
  on conflict (user_id, currency) where user_id is not null do nothing;

  return new;
end;
$$;

drop trigger if exists on_auth_user_created_blindpay_wallet on auth.users;
create trigger on_auth_user_created_blindpay_wallet
after insert on auth.users
for each row execute function private.handle_new_auth_user();

insert into public.profiles (id, email, full_name)
select u.id, u.email,
       coalesce(u.raw_user_meta_data ->> 'full_name', u.raw_user_meta_data ->> 'name')
from auth.users u
on conflict (id) do update
  set email = excluded.email,
      full_name = coalesce(public.profiles.full_name, excluded.full_name);

insert into public.wallets (user_id, balance, currency, provider_type)
select u.id, 0, 'USD', 'user'
from auth.users u
where not exists (
  select 1 from public.wallets w
  where w.user_id = u.id and w.currency = 'USD'
)
on conflict (user_id, currency) where user_id is not null do nothing;

create or replace function public.transfer_wallet(
  p_recipient_email text,
  p_amount numeric,
  p_currency text,
  p_idempotency_key text,
  p_description text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sender uuid := auth.uid();
  v_recipient uuid;
  v_currency text := upper(trim(p_currency));
  v_sender_wallet public.wallets%rowtype;
  v_recipient_wallet public.wallets%rowtype;
  v_transfer public.wallet_transfers%rowtype;
begin
  if v_sender is null then
    raise exception 'Authentication required' using errcode = '28000';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
    raise exception 'Amount must be positive and have no more than two decimal places' using errcode = '22023';
  end if;
  if v_currency !~ '^[A-Z]{3}$' then
    raise exception 'Invalid currency' using errcode = '22023';
  end if;
  if p_idempotency_key is null or length(trim(p_idempotency_key)) < 8
     or length(trim(p_idempotency_key)) > 128 then
    raise exception 'A valid idempotency key is required (8-128 characters)' using errcode = '22023';
  end if;
  if p_recipient_email is null or length(trim(p_recipient_email)) = 0 then
    raise exception 'Recipient email is required' using errcode = '22023';
  end if;

  select id into v_recipient
  from public.profiles
  where lower(email) = lower(trim(p_recipient_email))
  limit 1;

  if v_recipient is null then
    raise exception 'Recipient account not found' using errcode = 'P0002';
  end if;
  if v_recipient = v_sender then
    raise exception 'You cannot transfer to your own account' using errcode = '22023';
  end if;

  select * into v_transfer
  from public.wallet_transfers
  where sender_user_id = v_sender
    and idempotency_key = trim(p_idempotency_key);

  if found then
    if v_transfer.recipient_user_id <> v_recipient
       or v_transfer.amount <> p_amount
       or v_transfer.currency <> v_currency then
      raise exception 'Idempotency key was already used for a different transfer' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'transfer_id', v_transfer.id,
      'status', v_transfer.status,
      'amount', v_transfer.amount,
      'currency', v_transfer.currency,
      'idempotent_replay', true
    );
  end if;

  select * into v_sender_wallet
  from public.wallets
  where user_id = v_sender and currency = v_currency
  limit 1;
  if not found then
    raise exception 'Your wallet for this currency was not found' using errcode = 'P0002';
  end if;

  select * into v_recipient_wallet
  from public.wallets
  where user_id = v_recipient and currency = v_currency
  limit 1;
  if not found then
    raise exception 'Recipient wallet for this currency was not found' using errcode = 'P0002';
  end if;

  perform w.id
  from public.wallets w
  where w.id in (v_sender_wallet.id, v_recipient_wallet.id)
  order by w.id
  for update;

  select * into v_transfer
  from public.wallet_transfers
  where sender_user_id = v_sender
    and idempotency_key = trim(p_idempotency_key);

  if found then
    if v_transfer.recipient_user_id <> v_recipient
       or v_transfer.amount <> p_amount
       or v_transfer.currency <> v_currency then
      raise exception 'Idempotency key was already used for a different transfer' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'transfer_id', v_transfer.id,
      'status', v_transfer.status,
      'amount', v_transfer.amount,
      'currency', v_transfer.currency,
      'idempotent_replay', true
    );
  end if;

  select * into v_sender_wallet from public.wallets where id = v_sender_wallet.id;
  select * into v_recipient_wallet from public.wallets where id = v_recipient_wallet.id;

  if v_sender_wallet.status <> 'active' or v_recipient_wallet.status <> 'active' then
    raise exception 'Both wallets must be active' using errcode = '55000';
  end if;
  if coalesce(v_sender_wallet.balance, 0) < p_amount then
    raise exception 'Insufficient available balance' using errcode = '22003';
  end if;

  update public.wallets
  set balance = coalesce(balance, 0) - p_amount,
      total_sent = total_sent + p_amount,
      updated_at = now()
  where id = v_sender_wallet.id;

  update public.wallets
  set balance = coalesce(balance, 0) + p_amount,
      total_received = total_received + p_amount,
      updated_at = now()
  where id = v_recipient_wallet.id;

  insert into public.wallet_transfers (
    sender_user_id, recipient_user_id, sender_wallet_id,
    recipient_wallet_id, amount, currency, idempotency_key, description
  ) values (
    v_sender, v_recipient, v_sender_wallet.id,
    v_recipient_wallet.id, p_amount, v_currency,
    trim(p_idempotency_key), nullif(trim(p_description), '')
  )
  returning * into v_transfer;

  insert into public.wallet_ledger_entries (
    transfer_id, wallet_id, user_id, direction, amount,
    currency, idempotency_key, description
  ) values
    (v_transfer.id, v_sender_wallet.id, v_sender, 'debit', p_amount,
     v_currency, trim(p_idempotency_key), nullif(trim(p_description), '')),
    (v_transfer.id, v_recipient_wallet.id, v_recipient, 'credit', p_amount,
     v_currency, trim(p_idempotency_key), nullif(trim(p_description), ''));

  return jsonb_build_object(
    'transfer_id', v_transfer.id,
    'status', v_transfer.status,
    'amount', v_transfer.amount,
    'currency', v_transfer.currency,
    'idempotent_replay', false
  );
end;
$$;

revoke all on function public.transfer_wallet(text,numeric,text,text,text) from public, anon;
grant execute on function public.transfer_wallet(text,numeric,text,text,text) to authenticated;

-- Enforce RLS on wallet and transaction tables.
-- Their owner/admin read policies are defined above.
alter table public.wallets enable row level security;
alter table public.transactions enable row level security;
