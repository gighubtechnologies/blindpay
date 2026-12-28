-- Secure provider account linking and wallet administration.
-- Provider roles and wallet records can only be provisioned by admins.

alter table public.profiles
  drop constraint if exists profiles_role_check;

alter table public.profiles
  add constraint profiles_role_check
  check (role in ('customer', 'admin', 'provider'));


-- Admin-only: link an existing auth account to a provider wallet.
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
    user_id,
    provider_name,
    provider_email,
    provider_type,
    currency,
    payout_method,
    payout_details,
    balance,
    locked_balance,
    total_received,
    total_sent,
    status
  )
  values (
    v_provider_id,
    trim(p_provider_name),
    v_provider_email,
    'provider',
    p_currency,
    p_payout_method,
    nullif(trim(coalesce(p_payout_details, '')), ''),
    0,
    0,
    0,
    0,
    'active'
  )
  on conflict (user_id, currency) where user_id is not null
  do update set
    provider_name = excluded.provider_name,
    provider_email = excluded.provider_email,
    provider_type = 'provider',
    payout_method = excluded.payout_method,
    payout_details = excluded.payout_details,
    updated_date = now()
  returning id into v_wallet_id;

  insert into public.audit_logs (
    action,
    entity_type,
    entity_id,
    actor_email,
    actor_role,
    details,
    new_state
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


-- Admin-only: freeze or unfreeze a wallet.
create or replace function public.admin_set_wallet_status(
  p_wallet_id uuid,
  p_new_status text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid;
  v_actor_email text;
  v_previous_status text;
begin
  v_actor_id := auth.uid();

  if v_actor_id is null or not private.is_admin() then
    raise exception 'Administrator access required';
  end if;

  if p_new_status is null or p_new_status not in ('active', 'frozen') then
    raise exception 'Status must be active or frozen';
  end if;

  select w.status
    into v_previous_status
  from public.wallets w
  where w.id = p_wallet_id
  for update;

  if not found then
    raise exception 'Wallet not found';
  end if;

  select u.email
    into v_actor_email
  from auth.users u
  where u.id = v_actor_id;

  update public.wallets
  set status = p_new_status,
      frozen_reason = case
        when p_new_status = 'frozen' then 'Admin freeze'
        else null
      end,
      updated_date = now()
  where id = p_wallet_id;

  insert into public.audit_logs (
    action,
    entity_type,
    entity_id,
    actor_email,
    actor_role,
    details,
    previous_state,
    new_state
  )
  values (
    case when p_new_status = 'frozen'
      then 'wallet_frozen'
      else 'wallet_unfrozen'
    end,
    'wallet',
    p_wallet_id,
    coalesce(v_actor_email, 'unknown'),
    'admin',
    jsonb_build_object('admin_user_id', v_actor_id),
    v_previous_status,
    p_new_status
  );
end;
$$;


revoke all on function public.admin_link_provider_wallet(
  text, text, text, text, text
) from public, anon;

revoke all on function public.admin_set_wallet_status(
  uuid, text
) from public, anon;

grant execute on function public.admin_link_provider_wallet(
  text, text, text, text, text
) to authenticated;

grant execute on function public.admin_set_wallet_status(
  uuid, text
) to authenticated;
