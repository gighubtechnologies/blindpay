-- Fix withdrawal idempotency retries.
-- An identical retry must return the existing request before counting that
-- request against the available balance a second time. No wallet balance changes.

create or replace function public.create_wallet_funding_request(
  p_request_type text,
  p_rail text,
  p_amount numeric,
  p_destination_details text,
  p_idempotency_key text
)
returns uuid
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_wallet public.wallets%rowtype;
  v_existing public.wallet_funding_requests%rowtype;
  v_request_id uuid;
  v_fingerprint text;
  v_pending_withdrawals numeric(20,2);
begin
  if v_user_id is null then
    raise exception 'Authentication required';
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

  -- Serialize requests for this wallet, then check for an exact retry first.
  select * into v_wallet
  from public.wallets
  where user_id = v_user_id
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

  -- Only a genuinely new withdrawal is checked against outstanding requests.
  if p_request_type = 'withdrawal' then
    select coalesce(sum(amount), 0) into v_pending_withdrawals
    from public.wallet_funding_requests
    where wallet_id = v_wallet.id
      and request_type = 'withdrawal'
      and status in ('pending', 'under_review', 'approved', 'processing');

    if p_amount + v_pending_withdrawals > coalesce(v_wallet.balance, 0) then
      raise exception 'Requested withdrawals exceed your available wallet balance';
    end if;
  end if;

  insert into public.wallet_funding_requests (
    wallet_id, user_id, request_type, rail, amount, currency,
    destination_details, idempotency_key, request_fingerprint
  ) values (
    v_wallet.id, v_user_id, p_request_type, p_rail, p_amount,
    v_wallet.currency, trim(p_destination_details),
    trim(p_idempotency_key), v_fingerprint
  )
  returning id into v_request_id;

  return v_request_id;
end;
$$;

revoke all on function public.create_wallet_funding_request(text, text, numeric, text, text) from public, anon;
grant execute on function public.create_wallet_funding_request(text, text, numeric, text, text) to authenticated;
