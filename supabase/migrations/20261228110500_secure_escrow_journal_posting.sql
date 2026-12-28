-- BlindPay: secure, idempotent escrow journal posting.
-- Target: the live BlindPay schema inspected on 2026-12-28.
-- IMPORTANT: review and test locally before applying to any hosted database.
--
-- The live public.orders table uses `amount` (nullable), not `total_amount`.
-- This migration intentionally refuses to post a collection for an order
-- whose amount is NULL or does not match the successful payment attempt.

begin;

alter table public.escrow_journals
  add column if not exists request_fingerprint text;

comment on column public.escrow_journals.request_fingerprint is
  'Stable request fingerprint used to reject idempotency-key reuse with changed journal contents.';

-- Only the server-side posting RPC may mutate escrow journals and entries.
-- Release journals are intentionally not enabled in this phase: they must be
-- tied to an approved release intent and a confirmed payout outcome first.
-- Service role retains read access for reconciliation; clients receive none.
revoke all on table public.escrow_journals from public, anon, authenticated;
revoke insert, update, delete, truncate on table public.escrow_journals from service_role;
grant select on table public.escrow_journals to service_role;

revoke all on table public.escrow_ledger_entries from public, anon, authenticated;
revoke insert, update, delete, truncate on table public.escrow_ledger_entries from service_role;
grant select on table public.escrow_ledger_entries to service_role;

-- Posted ledger rows are append-only.
create or replace function private.blindpay_guard_posted_escrow_entry()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_status text;
  v_journal_id uuid;
begin
  if tg_op = 'UPDATE' then
    if new.journal_id is distinct from old.journal_id then
      raise exception 'An escrow ledger entry cannot be moved between journals';
    end if;
    v_journal_id := old.journal_id;
  elsif tg_op = 'DELETE' then
    v_journal_id := old.journal_id;
  else
    v_journal_id := new.journal_id;
  end if;

  select j.status
    into v_status
  from public.escrow_journals as j
  where j.id = v_journal_id
  for update;

  if v_status = 'posted' then
    raise exception 'Posted escrow ledger entries are immutable';
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;

  return new;
end;
$function$;

drop trigger if exists blindpay_escrow_entry_immutable
  on public.escrow_ledger_entries;

create trigger blindpay_escrow_entry_immutable
before insert or update or delete on public.escrow_ledger_entries
for each row execute function private.blindpay_guard_posted_escrow_entry();

-- A posted journal may not be edited or deleted. Draft -> posted is the
-- only permitted status transition; the existing deferred balance trigger
-- validates the journal at transaction commit.
create or replace function private.blindpay_guard_posted_escrow_journal()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
begin
  if tg_op = 'DELETE' then
    if old.status = 'posted' then
      raise exception 'Posted escrow journals are immutable';
    end if;
    return old;
  end if;

  if old.status = 'posted' then
    raise exception 'Posted escrow journals are immutable';
  end if;

  if old.status is distinct from 'draft'
     or new.status is null
     or new.status not in ('draft', 'posted', 'void') then
    raise exception 'Invalid escrow journal status transition';
  end if;

  if new.id is distinct from old.id
     or new.order_id is distinct from old.order_id
     or new.payment_attempt_id is distinct from old.payment_attempt_id
     or new.journal_type is distinct from old.journal_type
     or new.currency is distinct from old.currency
     or new.source_reference is distinct from old.source_reference
     or new.request_fingerprint is distinct from old.request_fingerprint then
    raise exception 'Escrow journal identity fields are immutable';
  end if;

  return new;
end;
$function$;

drop trigger if exists blindpay_escrow_journal_immutable
  on public.escrow_journals;

create trigger blindpay_escrow_journal_immutable
before update or delete on public.escrow_journals
for each row execute function private.blindpay_guard_posted_escrow_journal();

revoke all on function private.blindpay_guard_posted_escrow_entry()
  from public, anon, authenticated;

grant execute on function private.blindpay_guard_posted_escrow_entry()
  to service_role;

revoke all on function private.blindpay_guard_posted_escrow_journal()
  from public, anon, authenticated;

grant execute on function private.blindpay_guard_posted_escrow_journal()
  to service_role;

create or replace function public.blindpay_post_escrow_journal(
  p_order_id uuid,
  p_journal_type text,
  p_currency text,
  p_source_reference text,
  p_entries jsonb,
  p_payment_attempt_id uuid default null,
  p_description text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order_status text;
  v_order_amount numeric(20,2);
  v_attempt_order_id uuid;
  v_attempt_status text;
  v_attempt_amount numeric(20,2);
  v_attempt_currency text;
  v_debits numeric(20,2);
  v_credits numeric(20,2);
  v_journal_id uuid;
  v_existing_fingerprint text;
  v_fingerprint text;
  v_entry_count integer;
begin
  if p_order_id is null then
    raise exception 'order_id is required';
  end if;

  if p_journal_type is distinct from 'collection' then
    raise exception 'Only collection journals are enabled in this phase';
  end if;

  if p_currency is null or p_currency !~ '^[A-Z]{3}$' then
    raise exception 'Currency must be a three-letter uppercase code';
  end if;

  if p_source_reference is null
     or length(pg_catalog.btrim(p_source_reference)) < 8
     or length(p_source_reference) > 200 then
    raise exception 'A source reference between 8 and 200 characters is required';
  end if;

  if p_entries is null
     or pg_catalog.jsonb_typeof(p_entries) <> 'array'
     or pg_catalog.jsonb_array_length(p_entries) < 2
     or pg_catalog.jsonb_array_length(p_entries) > 10 then
    raise exception 'entries must be a JSON array containing 2 to 10 entries';
  end if;

  if p_description is not null and length(p_description) > 500 then
    raise exception 'description cannot exceed 500 characters';
  end if;

  v_fingerprint := pg_catalog.md5(
    p_order_id::text || '|' ||
    p_journal_type || '|' ||
    p_currency || '|' ||
    coalesce(p_payment_attempt_id::text, '') || '|' ||
    p_entries::text || '|' || coalesce(p_description, '')
  );

  -- Serialize requests that use the same idempotency/source reference.
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_source_reference, 0)
  );

  select j.id, j.request_fingerprint
    into v_journal_id, v_existing_fingerprint
  from public.escrow_journals as j
  where j.source_reference = p_source_reference;

  if found then
    if v_existing_fingerprint is distinct from v_fingerprint then
      raise exception 'source_reference was already used with different journal data';
    end if;

    if not exists (
      select 1
      from public.escrow_journals as j
      where j.id = v_journal_id and j.status = 'posted'
    ) then
      raise exception 'An earlier journal with this source_reference is not posted';
    end if;

    return v_journal_id;
  end if;

  -- Lock the order to serialize collection/release/refund decisions.
  select o.status, o.amount
    into v_order_status, v_order_amount
  from public.orders as o
  where o.id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found';
  end if;

  if v_order_status is null then
    raise exception 'Order status must be set before escrow posting';
  end if;

  -- Validate every submitted ledger line before inserting anything.
  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(p_entries)
      as e(account_code text, direction text, amount numeric)
    where e.account_code is null
       or e.account_code not in (
         'provider_clearing',
         'customer_funds_held',
         'provider_payable',
         'platform_fee_revenue',
         'refund_payable',
         'loss_or_adjustment'
       )
       or e.direction is null
        or e.direction not in ('debit', 'credit')
       or e.amount is null
       or e.amount <= 0
       or e.amount <> pg_catalog.round(e.amount, 2)
  ) then
    raise exception 'One or more escrow ledger entries are invalid';
  end if;

  select
    count(*)::integer,
    coalesce(sum(e.amount) filter (where e.direction = 'debit'), 0),
    coalesce(sum(e.amount) filter (where e.direction = 'credit'), 0)
  into v_entry_count, v_debits, v_credits
  from pg_catalog.jsonb_to_recordset(p_entries)
    as e(account_code text, direction text, amount numeric);

  if v_entry_count < 2 or v_debits <= 0 or v_debits <> v_credits then
    raise exception 'Escrow journal must contain equal, positive debit and credit totals';
  end if;

  if p_journal_type = 'collection' then
    if p_payment_attempt_id is null then
      raise exception 'A successful payment_attempt_id is required for a collection';
    end if;

    if v_entry_count <> 2 then
      raise exception 'A collection must contain exactly two ledger entries';
    end if;

    if v_order_status not in ('pending_deposit', 'pending', 'awaiting_payment') then
      raise exception 'Order is not in a collectible state';
    end if;

    if v_order_amount is null or v_order_amount <= 0 then
      raise exception 'Order amount must be set before collecting payment';
    end if;

    select pa.order_id, pa.status, pa.amount, pa.currency
      into v_attempt_order_id, v_attempt_status, v_attempt_amount, v_attempt_currency
    from public.payment_attempts as pa
    where pa.id = p_payment_attempt_id
    for update;

    if not found
       or v_attempt_order_id is distinct from p_order_id
       or v_attempt_status is distinct from 'succeeded'
       or v_attempt_currency is distinct from p_currency
       or v_attempt_amount is distinct from v_order_amount
       or v_debits is distinct from v_attempt_amount then
      raise exception 'Payment attempt is not a successful exact match for this order';
    end if;

    if exists (
      select 1
      from public.escrow_journals as j
      where j.order_id = p_order_id
        and j.journal_type = 'collection'
        and j.status = 'posted'
    ) then
      raise exception 'This order already has a posted collection';
    end if;

    if exists (
      select 1
      from pg_catalog.jsonb_to_recordset(p_entries)
        as e(account_code text, direction text, amount numeric)
      where not (
        (e.account_code = 'provider_clearing' and e.direction = 'debit')
        or
        (e.account_code = 'customer_funds_held' and e.direction = 'credit')
      )
    ) then
      raise exception 'Collection entries must debit provider_clearing and credit customer_funds_held only';
    end if;

    if (
      select coalesce(sum(e.amount), 0)
      from pg_catalog.jsonb_to_recordset(p_entries)
        as e(account_code text, direction text, amount numeric)
      where e.account_code = 'customer_funds_held' and e.direction = 'credit'
    ) <> v_attempt_amount then
      raise exception 'Collection must credit customer_funds_held for the full payment amount';
    end if;

  end if;

  insert into public.escrow_journals (
    order_id,
    payment_attempt_id,
    journal_type,
    currency,
    description,
    source_reference,
    request_fingerprint,
    status
  )
  values (
    p_order_id,
    p_payment_attempt_id,
    p_journal_type,
    p_currency,
    p_description,
    p_source_reference,
    v_fingerprint,
    'draft'
  )
  returning id into v_journal_id;

  insert into public.escrow_ledger_entries (
    journal_id,
    account_code,
    direction,
    amount,
    currency,
    order_id,
    payment_attempt_id
  )
  select
    v_journal_id,
    e.account_code,
    e.direction,
    e.amount,
    p_currency,
    p_order_id,
    p_payment_attempt_id
  from pg_catalog.jsonb_to_recordset(p_entries)
    as e(account_code text, direction text, amount numeric);

  update public.escrow_journals
  set status = 'posted',
      posted_at = pg_catalog.clock_timestamp()
  where id = v_journal_id;

  if p_journal_type = 'collection' then
    update public.orders
    set status = 'in_escrow'
    where id = p_order_id;
  end if;

  return v_journal_id;
end;
$function$;

revoke all on function public.blindpay_post_escrow_journal(
  uuid, text, text, text, jsonb, uuid, text
) from public, anon, authenticated;

grant execute on function public.blindpay_post_escrow_journal(
  uuid, text, text, text, jsonb, uuid, text
) to service_role;

comment on function public.blindpay_post_escrow_journal(
  uuid, text, text, text, jsonb, uuid, text
) is
  'Server-only idempotent collection journal posting. Requires a successful payment attempt matching the order. Refund, release, reversal and adjustment posting are disabled pending their respective authorization workflows.';

commit;
