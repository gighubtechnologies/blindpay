-- Restore the existing BlindPay payment-attempt and escrow journal schema.
-- Designed to run before 20261228110500_secure_escrow_journal_posting.sql.

begin;

-- Keep the existing local orders.total_amount column intact.
-- Add the production-compatible amount column where it is missing.
alter table public.orders
  add column if not exists amount numeric(20,2);

alter table public.orders
  add column if not exists user_id uuid references auth.users(id) on delete restrict;

-- Copy existing local amounts when both columns are present.
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name = 'orders'
      and column_name = 'total_amount'
  ) then
    update public.orders
    set amount = total_amount
    where amount is null;
  end if;
end;
$$;

-- Payment attempts.
create table if not exists public.payment_attempts (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete restrict,
  customer_id uuid not null references auth.users(id) on delete restrict,
  provider text not null check (provider = 'eversend'),
  rail text not null check (rail in ('mtn_momo', 'airtel_money', 'bank', 'unknown')),
  amount numeric(20,2) not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  customer_phone text,
  status text not null default 'created'
    check (status in (
      'created', 'submitted', 'pending', 'succeeded', 'failed',
      'cancelled', 'expired', 'review_required', 'refund_required', 'refunded'
    )),
  idempotency_key text not null unique,
  provider_reference text,
  provider_status text,
  failure_code text,
  failure_message text,
  request_fingerprint text,
  initiated_at timestamptz not null default now(),
  submitted_at timestamptz,
  completed_at timestamptz,
  updated_at timestamptz not null default now()
);

create unique index if not exists payment_attempts_provider_reference_unique
  on public.payment_attempts(provider, provider_reference)
  where provider_reference is not null;

create index if not exists payment_attempts_customer_created_idx
  on public.payment_attempts(customer_id, initiated_at desc);

create index if not exists payment_attempts_order_created_idx
  on public.payment_attempts(order_id, initiated_at desc);

create index if not exists payment_attempts_status_idx
  on public.payment_attempts(status, updated_at);

alter table public.payment_attempts enable row level security;

grant select on public.payment_attempts to authenticated;
grant all on public.payment_attempts to service_role;

create policy "Customers can read their own payment attempts"
  on public.payment_attempts
  for select
  to authenticated
  using (
    customer_id = (select auth.uid())
    or exists (
      select 1
      from public.orders o
      where o.id = payment_attempts.order_id
        and o.user_id = (select auth.uid())
    )
  );

-- Escrow journal headers.
create table if not exists public.escrow_journals (
  id uuid primary key default gen_random_uuid(),
  order_id uuid references public.orders(id) on delete restrict,
  payment_attempt_id uuid references public.payment_attempts(id) on delete restrict,
  journal_type text not null
    check (journal_type in ('collection', 'release', 'refund', 'reversal', 'adjustment')),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  description text,
  source_reference text,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  posted_at timestamptz,
  status text not null default 'draft'
    check (status in ('draft', 'posted', 'void'))
);

create unique index if not exists escrow_journals_source_reference_unique
  on public.escrow_journals(source_reference)
  where source_reference is not null;

create index if not exists escrow_journals_order_created_idx
  on public.escrow_journals(order_id, created_at desc);

-- Escrow ledger lines.
create table if not exists public.escrow_ledger_entries (
  id uuid primary key default gen_random_uuid(),
  journal_id uuid not null references public.escrow_journals(id) on delete restrict,
  account_code text not null
    check (account_code in (
      'provider_clearing',
      'customer_funds_held',
      'provider_payable',
      'platform_fee_revenue',
      'refund_payable',
      'loss_or_adjustment'
    )),
  direction text not null check (direction in ('debit', 'credit')),
  amount numeric(20,2) not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  order_id uuid references public.orders(id) on delete restrict,
  payment_attempt_id uuid references public.payment_attempts(id) on delete restrict,
  created_at timestamptz not null default now()
);

create index if not exists escrow_ledger_entries_journal_idx
  on public.escrow_ledger_entries(journal_id);

create index if not exists escrow_ledger_entries_order_idx
  on public.escrow_ledger_entries(order_id, created_at desc);

-- These tables are server-controlled. RLS is enabled with no client policies.
alter table public.escrow_journals enable row level security;
alter table public.escrow_ledger_entries enable row level security;

grant all on public.escrow_journals to service_role;
grant all on public.escrow_ledger_entries to service_role;

-- Verify a journal's entries balance when it is posted.
create or replace function public.blindpay_assert_posted_journal()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_bad_count integer;
begin
  if new.status = 'posted' then
    select count(*) into v_bad_count
    from (
      select currency
      from public.escrow_ledger_entries
      where journal_id = new.id
      group by currency
      having sum(case when direction = 'debit' then amount else 0 end)
          <> sum(case when direction = 'credit' then amount else 0 end)
    ) unbalanced;

    if v_bad_count > 0 or not exists (
      select 1
      from public.escrow_ledger_entries
      where journal_id = new.id
    ) then
      raise exception 'Escrow journal % is not balanced', new.id;
    end if;

    if exists (
      select 1
      from public.escrow_ledger_entries
      where journal_id = new.id
        and currency <> new.currency
    ) then
      raise exception 'Escrow journal % contains an entry in a different currency', new.id;
    end if;
  end if;

  return null;
end;
$function$;

-- Recheck a journal whenever its ledger lines change.
create or replace function public.blindpay_assert_journal_balanced()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_journal_id uuid;
  v_bad_count integer;
begin
  if tg_op = 'DELETE' then
    v_journal_id := old.journal_id;
  else
    v_journal_id := new.journal_id;
  end if;

  select count(*) into v_bad_count
  from (
    select currency
    from public.escrow_ledger_entries
    where journal_id = v_journal_id
    group by currency
    having sum(case when direction = 'debit' then amount else 0 end)
        <> sum(case when direction = 'credit' then amount else 0 end)
  ) unbalanced;

  if exists (
    select 1
    from public.escrow_journals
    where id = v_journal_id
      and status = 'posted'
  ) and (
    v_bad_count > 0
    or not exists (
      select 1
      from public.escrow_ledger_entries
      where journal_id = v_journal_id
    )
  ) then
    raise exception 'Escrow journal % is not balanced', v_journal_id;
  end if;

  return null;
end;
$function$;

revoke all on function public.blindpay_assert_posted_journal()
  from public, anon, authenticated;

revoke all on function public.blindpay_assert_journal_balanced()
  from public, anon, authenticated;

grant execute on function public.blindpay_assert_posted_journal()
  to service_role;

grant execute on function public.blindpay_assert_journal_balanced()
  to service_role;

drop trigger if exists escrow_journal_post_balance_check
  on public.escrow_journals;

create constraint trigger escrow_journal_post_balance_check
after insert or update on public.escrow_journals
deferrable initially deferred
for each row
execute function public.blindpay_assert_posted_journal();

drop trigger if exists escrow_journal_balance_check
  on public.escrow_ledger_entries;

create constraint trigger escrow_journal_balance_check
after insert or update or delete on public.escrow_ledger_entries
deferrable initially deferred
for each row
execute function public.blindpay_assert_journal_balanced();

commit;
