-- Harden admin checks and keep the SECURITY DEFINER helper outside the exposed API schema.

create or replace function private.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role = 'admin'
  );
$$;

grant usage on schema private to authenticated;
grant execute on function private.is_admin() to authenticated;

drop policy if exists "Wallet owners and admins can view wallets" on public.wallets;
create policy "Wallet owners and admins can view wallets"
  on public.wallets for select to authenticated
  using (user_id = (select auth.uid()) or private.is_admin());

drop policy if exists "Users and admins can view transactions" on public.transactions;
create policy "Users and admins can view transactions"
  on public.transactions for select to authenticated
  using (user_id = (select auth.uid()) or private.is_admin());

drop policy if exists "Transfer participants and admins can view transfers" on public.wallet_transfers;
create policy "Transfer participants and admins can view transfers"
  on public.wallet_transfers for select to authenticated
  using (
    sender_user_id = (select auth.uid())
    or recipient_user_id = (select auth.uid())
    or private.is_admin()
  );

drop policy if exists "Ledger owners and admins can view entries" on public.wallet_ledger_entries;
create policy "Ledger owners and admins can view entries"
  on public.wallet_ledger_entries for select to authenticated
  using (user_id = (select auth.uid()) or private.is_admin());

drop policy if exists kyc_admin_read_all on public.kyc_submissions;
create policy kyc_admin_read_all
  on public.kyc_submissions for select to authenticated
  using (private.is_admin());

drop policy if exists kyc_admin_update on public.kyc_submissions;
create policy kyc_admin_update
  on public.kyc_submissions for update to authenticated
  using (private.is_admin())
  with check (private.is_admin());

revoke all on function public.is_admin() from public, anon, authenticated;
revoke all on public.wallets, public.transactions,
  public.wallet_transfers, public.wallet_ledger_entries from anon;
grant select on public.wallets, public.transactions,
  public.wallet_transfers, public.wallet_ledger_entries to authenticated;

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
  if v_currency is null or v_currency !~ '^[A-Z]{3}$' then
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

-- Move core application policies to the private admin helper.
-- This avoids depending on public.is_admin() after it is revoked.

drop policy if exists orders_read_access on public.orders;
create policy orders_read_access
on public.orders for select to authenticated
using (
  private.is_admin()
  or customer_email = (select auth.jwt() ->> 'email')
  or exists (
    select 1
    from public.wallets w
    where w.user_id = (select auth.uid())
      and w.id = any(provider_chain)
  )
);

drop policy if exists orders_admin_write on public.orders;
create policy orders_admin_write
on public.orders for all to authenticated
using (private.is_admin())
with check (private.is_admin());

drop policy if exists audit_logs_admin_access on public.audit_logs;
create policy audit_logs_admin_access
on public.audit_logs for all to authenticated
using (private.is_admin())
with check (private.is_admin());

drop policy if exists disputes_read_access on public.disputes;
create policy disputes_read_access
on public.disputes for select to authenticated
using (
  private.is_admin()
  or raised_by = (select auth.jwt() ->> 'email')
  or exists (
    select 1
    from public.orders o
    where o.id = disputes.order_id
      and o.customer_email = (select auth.jwt() ->> 'email')
  )
);

drop policy if exists disputes_admin_write on public.disputes;
create policy disputes_admin_write
on public.disputes for all to authenticated
using (private.is_admin())
with check (private.is_admin());

drop policy if exists notifications_read_access on public.notifications;
create policy notifications_read_access
on public.notifications for select to authenticated
using (
  private.is_admin()
  or target_email is null
  or target_email = (select auth.jwt() ->> 'email')
);

drop policy if exists notifications_update_access on public.notifications;
create policy notifications_update_access
on public.notifications for update to authenticated
using (
  private.is_admin()
  or target_email = (select auth.jwt() ->> 'email')
)
with check (
  private.is_admin()
  or target_email = (select auth.jwt() ->> 'email')
);
