-- Admin-only, audited review transitions for wallet funding requests.
-- Status changes are administrative records only; this function never moves money.

create or replace function public.review_wallet_funding_request(
  p_request_id uuid,
  p_next_status text,
  p_review_note text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
  v_request public.wallet_funding_requests%rowtype;
  v_allowed boolean := false;
begin
  if v_actor is null or not private.is_admin() then
    raise exception 'Administrator access required' using errcode = '42501';
  end if;

  if p_next_status not in ('under_review', 'approved', 'rejected') then
    raise exception 'Unsupported review status';
  end if;

  if p_review_note is not null and length(trim(p_review_note)) > 500 then
    raise exception 'Review note must be 500 characters or fewer';
  end if;

  select * into v_request
  from public.wallet_funding_requests
  where id = p_request_id
  for update;

  if not found then
    raise exception 'Wallet funding request not found';
  end if;

  v_allowed :=
    (v_request.status = 'pending' and p_next_status in ('under_review', 'rejected'))
    or (v_request.status = 'under_review' and p_next_status in ('approved', 'rejected'));

  if not v_allowed then
    raise exception 'Invalid wallet request status transition: % to %',
      v_request.status, p_next_status;
  end if;

  update public.wallet_funding_requests
  set status = p_next_status,
      reviewer_user_id = v_actor,
      review_note = nullif(trim(coalesce(p_review_note, '')), ''),
      updated_at = now()
  where id = p_request_id;

  insert into public.audit_logs (
    action, entity_type, entity_id, actor_email, actor_role, details, created_date
  )
  values (
    'wallet_funding_request_' || p_next_status,
    'wallet_funding_request',
    v_request.id,
    coalesce(auth.jwt() ->> 'email', ''),
    'admin',
    jsonb_build_object(
      'request_id', v_request.id,
      'request_type', v_request.request_type,
      'rail', v_request.rail,
      'amount', v_request.amount,
      'currency', v_request.currency,
      'previous_status', v_request.status,
      'new_status', p_next_status,
      'review_note', nullif(trim(coalesce(p_review_note, '')), '')
    ),
    now()
  );
end;
$$;

revoke all on function public.review_wallet_funding_request(uuid, text, text) from public, anon;
grant execute on function public.review_wallet_funding_request(uuid, text, text) to authenticated;
