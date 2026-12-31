-- Separate customer and provider wallets for the same user/currency.
-- This migration changes database definitions only; it does not move funds.

do $$
begin
  if exists (
    select 1
    from public.wallets
    where user_id is not null
    group by user_id, currency, provider_type
    having count(*) > 1
  ) then
    raise exception 'Duplicate wallets exist for the same user, currency and provider type. Resolve them before applying this migration.';
  end if;
end;
$$;

drop index if exists public.wallets_user_currency_unique;

create unique index wallets_user_currency_type_unique
  on public.wallets(user_id, currency, provider_type)
  where user_id is not null;


-- Keep automatic signup wallet creation scoped to customer/user wallets.
create or replace function private.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, email, full_name, role)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name'),
    'customer'
  )
  on conflict (id) do update
    set email = excluded.email,
        full_name = coalesce(public.profiles.full_name, excluded.full_name);

  insert into public.wallets (user_id, balance, currency, provider_type)
  values (new.id, 0, 'USD', 'user')
  on conflict (user_id, currency, provider_type)
    where user_id is not null
    do nothing;

  return new;
end;
$$;

-- Keep one signup trigger; the wallet trigger calls the shared helper.
drop trigger if exists on_auth_user_created_profile on auth.users;


-- Backfill only missing customer/user wallets.
insert into public.wallets (user_id, balance, currency, provider_type)
select u.id, 0, 'USD', 'user'
from auth.users u
where not exists (
  select 1
  from public.wallets w
  where w.user_id = u.id
    and w.currency = 'USD'
    and w.provider_type = 'user'
)
on conflict (user_id, currency, provider_type)
  where user_id is not null
  do nothing;


-- Admin-only provider linking. Never convert a customer wallet.
create or replace function public.admin_link_provider_wallet(
  p_provider_email text,
  p_provider_name text,
  p_currency text default 'UGX',
  p_payout_method text default 'mtn_momo',
  p_payout_details text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid;
  v_actor_email text;
  v_provider_id uuid;
  v_provider_email text;
  v_existing_role text;
  v_wallet_id uuid;
begin
  v_actor_id := auth.uid();

  if v_actor_id is null or not private.is_admin() then
    raise exception 'Administrator access required';
  end if;

  v_provider_email := lower(trim(coalesce(p_provider_email, '')));

  if v_provider_email = '' then
    raise exception 'Provider email is required';
  end if;

  if trim(coalesce(p_provider_name, '')) = '' then
    raise exception 'Provider name is required';
  end if;

  if p_currency is null or p_currency not in ('UGX', 'KES', 'TZS', 'RWF', 'USD') then
    raise exception 'Unsupported wallet currency';
  end if;

  if p_payout_method is null or p_payout_method not in ('mtn_momo', 'airtel_money', 'bank_transfer') then
    raise exception 'Unsupported payout method';
  end if;

  select u.id, lower(u.email)
    into v_provider_id, v_provider_email
  from auth.users u
  where lower(u.email) = v_provider_email;

  if v_provider_id is null then
    raise exception 'No registered BlindPay account exists for this email';
  end if;

  select p.role
    into v_existing_role
  from public.profiles p
  where p.id = v_provider_id;

  if v_existing_role = 'admin' then
    raise exception 'An administrator account cannot be assigned as a provider';
  end if;

  select u.email
    into v_actor_email
  from auth.users u
  where u.id = v_actor_id;

  insert into public.profiles (id, email, full_name, role)
  values (
    v_provider_id,
    v_provider_email,
    trim(p_provider_name),
    'provider'
  )
  on conflict (id) do update
    set email = excluded.email,
        full_name = excluded.full_name,
        role = 'provider',
        updated_at = now();

  insert into public.wallets (
    user_id, provider_name, provider_email, provider_type,
    currency, payout_method, payout_details, balance,
    locked_balance, total_received, total_sent, status
  )
  values (
    v_provider_id,
    trim(p_provider_name),
    v_provider_email,
    'provider',
    p_currency,
    p_payout_method,
    nullif(trim(coalesce(p_payout_details, '')), ''),
    0, 0, 0, 0, 'active'
  )
  on conflict (user_id, currency, provider_type)
    where user_id is not null
  do update set
    provider_name = excluded.provider_name,
    provider_email = excluded.provider_email,
    payout_method = excluded.payout_method,
    payout_details = excluded.payout_details,
    updated_date = now()
  returning id into v_wallet_id;

  insert into public.audit_logs (
    action, entity_type, entity_id, actor_email,
    actor_role, details, new_state
  )
  values (
    'provider_wallet_linked',
    'wallet',
    v_wallet_id,
    coalesce(v_actor_email, 'unknown'),
    'admin',
    jsonb_build_object(
      'provider_user_id', v_provider_id,
      'provider_email', v_provider_email,
      'currency', p_currency
    ),
    'provider'
  );

  return v_wallet_id;
end;
$$;

revoke all on function public.admin_link_provider_wallet(
  text, text, text, text, text
) from public, anon;

grant execute on function public.admin_link_provider_wallet(
  text, text, text, text, text
) to authenticated;


-- Customer-to-customer transfers only. Locked funds are unavailable.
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
  where user_id = v_sender
    and currency = v_currency
    and provider_type = 'user'
  limit 1;

  if not found then
    raise exception 'Your customer wallet for this currency was not found' using errcode = 'P0002';
  end if;

  select * into v_recipient_wallet
  from public.wallets
  where user_id = v_recipient
    and currency = v_currency
    and provider_type = 'user'
  limit 1;

  if not found then
    raise exception 'Recipient customer wallet for this currency was not found' using errcode = 'P0002';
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

  select * into v_sender_wallet
  from public.wallets where id = v_sender_wallet.id;

  select * into v_recipient_wallet
  from public.wallets where id = v_recipient_wallet.id;

  if v_sender_wallet.status <> 'active' or v_recipient_wallet.status <> 'active' then
    raise exception 'Both wallets must be active' using errcode = '55000';
  end if;

  if coalesce(v_sender_wallet.balance, 0) - coalesce(v_sender_wallet.locked_balance, 0) < p_amount then
    raise exception 'Insufficient available balance' using errcode = '22003';
  end if;

  update public.wallets
  set balance = coalesce(balance, 0) - p_amount,
      total_sent = total_sent + p_amount,
      updated_date = now()
  where id = v_sender_wallet.id;

  update public.wallets
  set balance = coalesce(balance, 0) + p_amount,
      total_received = total_received + p_amount,
      updated_date = now()
  where id = v_recipient_wallet.id;

  insert into public.wallet_transfers (
    sender_user_id, recipient_user_id, sender_wallet_id,
    recipient_wallet_id, amount, currency, idempotency_key, description
  )
  values (
    v_sender, v_recipient, v_sender_wallet.id,
    v_recipient_wallet.id, p_amount, v_currency,
    trim(p_idempotency_key), nullif(trim(p_description), '')
  )
  returning * into v_transfer;

  insert into public.wallet_ledger_entries (
    transfer_id, wallet_id, user_id, direction, amount,
    currency, idempotency_key, description
  )
  values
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


-- Explicit wallet type prevents customer/provider funding requests mixing.
drop function if exists public.create_wallet_funding_request(text, text, numeric, text, text);
drop function if exists public.create_wallet_funding_request(text, text, numeric, text, text, text);

create or replace function public.create_wallet_funding_request(
  p_request_type text,
  p_rail text,
  p_amount numeric,
  p_destination_details text,
  p_idempotency_key text,
  p_wallet_type text,
  p_currency text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_wallet public.wallets%rowtype;
  v_existing public.wallet_funding_requests%rowtype;
  v_request_id uuid;
  v_fingerprint text;
  v_pending_withdrawals numeric(20,2);
  v_available_balance numeric(20,2);
begin
  if v_user_id is null then
    raise exception 'Authentication required';
  end if;

  if p_wallet_type is null or p_wallet_type not in ('user', 'provider') then
    raise exception 'Unsupported wallet type';
  end if;

  if p_currency is null or upper(trim(p_currency)) !~ '^[A-Z]{3}$' then
    raise exception 'Invalid wallet currency';
  end if;

  if p_request_type is null or p_request_type not in ('top_up', 'withdrawal') then
    raise exception 'Unsupported wallet request type';
  end if;

  if p_rail is null or p_rail not in ('mtn_momo', 'airtel_money', 'bank') then
    raise exception 'Unsupported payment rail';
  end if;

  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
    raise exception 'Enter a valid amount';
  end if;

  if p_destination_details is null
     or length(trim(p_destination_details)) < 3
     or length(trim(p_destination_details)) > 200 then
    raise exception 'Enter valid destination or payer details';
  end if;

  if p_idempotency_key is null or length(trim(p_idempotency_key)) < 16
     or length(trim(p_idempotency_key)) > 128 then
    raise exception 'A valid idempotency key is required';
  end if;

  select * into v_wallet
  from public.wallets
  where user_id = v_user_id
    and provider_type = p_wallet_type
    and currency = upper(trim(p_currency))
  for update;

  if not found then
    raise exception 'Wallet not found';
  end if;

  if v_wallet.status <> 'active' then
    raise exception 'Wallet is not active';
  end if;

  v_fingerprint := encode(extensions.digest(
    concat_ws('|', v_wallet.id::text, p_request_type, p_rail,
      to_char(p_amount, 'FM999999999999990.00'), v_wallet.currency,
      trim(p_destination_details)),
    'sha256'
  ), 'hex');

  select * into v_existing
  from public.wallet_funding_requests
  where idempotency_key = trim(p_idempotency_key)
  for update;

  if found then
    if v_existing.user_id <> v_user_id
       or v_existing.request_fingerprint <> v_fingerprint then
      raise exception 'Idempotency key was already used for a different request';
    end if;

    return v_existing.id;
  end if;

  if p_request_type = 'withdrawal' then
    select coalesce(sum(amount), 0)
      into v_pending_withdrawals
    from public.wallet_funding_requests
    where wallet_id = v_wallet.id
      and request_type = 'withdrawal'
      and status in ('pending', 'under_review', 'approved', 'processing');

    v_available_balance :=
      greatest(
        0,
        coalesce(v_wallet.balance, 0)
        - coalesce(v_wallet.locked_balance, 0)
        - coalesce(v_pending_withdrawals, 0)
      );

    if p_amount > v_available_balance then
      raise exception 'Requested withdrawals exceed your available wallet balance';
    end if;
  end if;

  insert into public.wallet_funding_requests (
    wallet_id, user_id, request_type, rail, amount, currency,
    destination_details, idempotency_key, request_fingerprint
  )
  values (
    v_wallet.id, v_user_id, p_request_type, p_rail, p_amount,
    v_wallet.currency, trim(p_destination_details),
    trim(p_idempotency_key), v_fingerprint
  )
  returning id into v_request_id;

  return v_request_id;
end;
$$;

revoke all on function public.create_wallet_funding_request(text,text,numeric,text,text,text,text) from public, anon;
grant execute on function public.create_wallet_funding_request(text,text,numeric,text,text,text,text) to authenticated;
