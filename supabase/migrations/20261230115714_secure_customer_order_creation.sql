-- Bind customer-created orders to the authenticated account.
alter table public.orders
  add column if not exists customer_user_id uuid
  references auth.users(id) on delete set null;

-- Backfill ownership where the existing customer email matches an auth account.
update public.orders o
set customer_user_id = u.id
from auth.users u
where o.customer_user_id is null
  and lower(trim(o.customer_email)) = lower(trim(u.email));

create index if not exists orders_customer_user_id_idx
  on public.orders(customer_user_id);


-- Validate provider chains without exposing private wallet records.
create or replace function private.valid_customer_provider_chain(
  p_provider_chain uuid[],
  p_currency text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select
    auth.uid() is not null
    and p_provider_chain is not null
    and cardinality(p_provider_chain) > 0
    and cardinality(p_provider_chain) = (
      select count(distinct provider_id)
      from unnest(p_provider_chain) as provider_id
    )
    and not exists (
      select 1
      from unnest(p_provider_chain) as selected(provider_id)
      where not exists (
        select 1
        from public.wallets w
        where w.id = selected.provider_id
          and w.provider_type = 'provider'
          and w.status = 'active'
          and w.currency = p_currency
      )
    );
$$;

revoke all on function private.valid_customer_provider_chain(uuid[], text)
  from public, anon;
grant usage on schema private to authenticated;
grant execute on function private.valid_customer_provider_chain(uuid[], text)
  to authenticated;


-- Expose only the provider fields needed by the order form.
create or replace function private.list_active_providers(
  p_currency text
)
returns table (
  id uuid,
  provider_name text,
  currency text
)
language sql
stable
security definer
set search_path = ''
as $$
  select w.id, w.provider_name, w.currency
  from public.wallets w
  where auth.uid() is not null
    and w.provider_type = 'provider'
    and w.status = 'active'
    and (p_currency is null or w.currency = p_currency)
  order by w.provider_name, w.currency;
$$;

revoke all on function private.list_active_providers(text)
  from public, anon;
grant execute on function private.list_active_providers(text)
  to authenticated;

-- Public API wrapper runs as invoker; privileged lookup stays private.
create or replace function public.list_active_providers(
  p_currency text default null
)
returns table (
  id uuid,
  provider_name text,
  currency text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select * from private.list_active_providers(p_currency);
$$;

revoke all on function public.list_active_providers(text)
  from public, anon;
grant execute on function public.list_active_providers(text)
  to authenticated;


-- Replace the email-only customer insert policy.
drop policy if exists orders_customer_create on public.orders;

create policy orders_customer_create
on public.orders
for insert
to authenticated
with check (
  customer_user_id = (select auth.uid())
  and lower(customer_email) = lower((select auth.jwt() ->> 'email'))
  and status = 'pending_deposit'
  and current_stage = 0
  and risk_score = 0
  and cardinality(risk_flags) = 0
  and frozen = false
  and deposit_reference is null
  and payout_method is null
  and payout_reference is null
  and notes is null
  and deposit_method in (
    'mtn_momo',
    'airtel_money',
    'bank_transfer',
    'manual'
  )
  and private.valid_customer_provider_chain(provider_chain, currency)
);


-- Keep existing admin, email, and provider-chain visibility.
-- Also allow customers to read orders linked to their authenticated user ID.
drop policy if exists orders_read_access on public.orders;

create policy orders_read_access
on public.orders
for select
to authenticated
using (
  private.is_admin()
  or customer_user_id = (select auth.uid())
  or lower(customer_email) = lower((select auth.jwt() ->> 'email'))
  or exists (
    select 1
    from public.wallets w
    where w.user_id = (select auth.uid())
      and w.id = any (orders.provider_chain)
  )
);
