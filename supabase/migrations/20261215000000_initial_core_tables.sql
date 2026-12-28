-- Core BlindPay tables.
-- Profiles and KYC are created by their dedicated secure migrations.
-- No simulated payment or balance-moving functions are restored.

create extension if not exists pgcrypto;

create table if not exists public.wallets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete restrict,
  provider_name text,
  provider_email text,
  provider_type text not null default 'provider'
    check (provider_type in ('escrow_master','provider','customer_refund','user')),
  balance numeric(20,2) not null default 0 check (balance >= 0),
  locked_balance numeric(20,2) not null default 0 check (locked_balance >= 0),
  total_received numeric(20,2) not null default 0,
  total_sent numeric(20,2) not null default 0,
  currency text not null default 'UGX'
    check (currency in ('UGX','KES','TZS','RWF','USD')),
  status text not null default 'active'
    check (status in ('active','frozen','suspended')),
  frozen_reason text,
  payout_method text,
  payout_details text,
  created_date timestamptz not null default now(),
  updated_date timestamptz not null default now()
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  order_ref text unique not null,
  customer_name text not null,
  customer_email text,
  customer_phone text,
  total_amount numeric(20,2) not null check (total_amount > 0),
  currency text not null default 'UGX'
    check (currency in ('UGX','KES','TZS','RWF','USD')),
  status text not null default 'pending_deposit'
    check (status in ('pending_deposit','deposit_received','in_escrow',
      'in_transit','pending_final_approval','completed','cancelled',
      'disputed','refunded')),
  provider_chain uuid[] not null default '{}',
  current_stage integer not null default 0 check (current_stage >= 0),
  deposit_method text not null default 'mtn_momo',
  deposit_reference text,
  payout_method text,
  payout_reference text,
  risk_score numeric(5,2) not null default 0,
  risk_flags text[] not null default '{}',
  notes text,
  frozen boolean not null default false,
  created_date timestamptz not null default now(),
  updated_date timestamptz not null default now()
);

create table if not exists public.transactions (
  id uuid primary key default gen_random_uuid(),
  tx_ref text unique not null,
  order_id uuid not null references public.orders(id) on delete restrict,
  user_id uuid references auth.users(id) on delete set null,
  type text not null
    check (type in ('deposit','internal_transfer','payout','refund','reversal')),
  from_wallet_id uuid references public.wallets(id),
  to_wallet_id uuid references public.wallets(id),
  from_provider text,
  to_provider text,
  amount numeric(20,2) not null check (amount > 0),
  gross_amount numeric(20,2),
  fee_amount numeric(20,2) not null default 0 check (fee_amount >= 0),
  currency text not null default 'UGX'
    check (currency in ('UGX','KES','TZS','RWF','USD')),
  status text not null default 'pending_approval'
    check (status in ('pending_approval','approved','executing','completed',
      'rejected','failed','reversed','cancelled')),
  stage_index integer,
  approval_required_from text,
  approved_by text,
  approved_at timestamptz,
  rejected_by text,
  rejection_reason text,
  external_reference text,
  risk_flags text[] not null default '{}',
  notes text,
  created_date timestamptz not null default now(),
  updated_date timestamptz not null default now()
);

create table if not exists public.audit_logs (
  id uuid primary key default gen_random_uuid(),
  action text not null,
  entity_type text not null,
  entity_id uuid not null,
  actor_email text not null,
  actor_role text not null,
  details jsonb,
  previous_state text,
  new_state text,
  ip_address text,
  created_date timestamptz not null default now()
);

create table if not exists public.disputes (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete restrict,
  transaction_id uuid references public.transactions(id),
  raised_by text not null,
  raised_by_role text not null,
  reason text not null,
  category text not null,
  status text not null default 'open',
  resolution_notes text,
  resolved_by text,
  resolved_at timestamptz,
  evidence_urls text[] not null default '{}',
  created_date timestamptz not null default now(),
  updated_date timestamptz not null default now()
);

create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  message text not null,
  type text not null default 'system',
  severity text not null default 'info',
  entity_type text,
  entity_id uuid,
  target_email text,
  read boolean not null default false,
  read_at timestamptz,
  created_date timestamptz not null default now()
);

create index if not exists orders_status_created_idx
  on public.orders(status, created_date desc);
create index if not exists transactions_order_idx
  on public.transactions(order_id);
create index if not exists transactions_status_idx
  on public.transactions(status);
create index if not exists audit_logs_entity_idx
  on public.audit_logs(entity_type, entity_id);
create index if not exists notifications_target_read_idx
  on public.notifications(target_email, read);
create index if not exists wallets_user_id_idx
  on public.wallets(user_id);
