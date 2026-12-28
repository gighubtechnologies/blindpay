-- Temporary public helper required by the secure KYC and wallet migrations.
-- The wallet hardening migration later moves authorization to private.is_admin().

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.profiles
    where id = (select auth.uid())
      and role = 'admin'
  );
$$;

revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- Core application table access.
alter table public.orders enable row level security;
alter table public.audit_logs enable row level security;
alter table public.disputes enable row level security;
alter table public.notifications enable row level security;

create policy orders_read_access
on public.orders for select to authenticated
using (
  public.is_admin()
  or customer_email = (select auth.jwt() ->> 'email')
  or exists (
    select 1 from public.wallets w
    where w.user_id = (select auth.uid())
      and w.id = any(provider_chain)
  )
);

create policy orders_admin_write
on public.orders for all to authenticated
using (public.is_admin())
with check (public.is_admin());

create policy orders_customer_create
on public.orders for insert to authenticated
with check (
  customer_email = (select auth.jwt() ->> 'email')
);

create policy audit_logs_admin_access
on public.audit_logs for all to authenticated
using (public.is_admin())
with check (public.is_admin());

create policy disputes_read_access
on public.disputes for select to authenticated
using (
  public.is_admin()
  or raised_by = (select auth.jwt() ->> 'email')
  or exists (
    select 1 from public.orders o
    where o.id = order_id
      and o.customer_email = (select auth.jwt() ->> 'email')
  )
);

create policy disputes_admin_write
on public.disputes for all to authenticated
using (public.is_admin())
with check (public.is_admin());

create policy notifications_read_access
on public.notifications for select to authenticated
using (
  public.is_admin()
  or target_email is null
  or target_email = (select auth.jwt() ->> 'email')
);

create policy notifications_update_access
on public.notifications for update to authenticated
using (
  public.is_admin()
  or target_email = (select auth.jwt() ->> 'email')
)
with check (
  public.is_admin()
  or target_email = (select auth.jwt() ->> 'email')
);

grant select, insert on public.orders to authenticated;
grant update, delete on public.orders to authenticated;
grant select, insert on public.audit_logs to authenticated;
grant select, insert, update on public.disputes to authenticated;
grant select, update on public.notifications to authenticated;

-- Allow assigned providers to view disputes on their orders.
create policy disputes_provider_read
on public.disputes for select to authenticated
using (
  exists (
    select 1
    from public.orders o
    join public.wallets w on w.id = any(o.provider_chain)
    where o.id = disputes.order_id
      and w.user_id = (select auth.uid())
  )
);

-- Allow customers and assigned providers to raise disputes.
create policy disputes_participant_create
on public.disputes for insert to authenticated
with check (
  raised_by = (select auth.jwt() ->> 'email')
  and raised_by_role in ('customer', 'provider')
  and exists (
    select 1
    from public.orders o
    where o.id = disputes.order_id
      and (
        o.customer_email = (select auth.jwt() ->> 'email')
        or exists (
          select 1
          from public.wallets w
          where w.user_id = (select auth.uid())
            and w.id = any(o.provider_chain)
        )
      )
  )
);

grant insert on public.disputes to authenticated;

-- Restrict notification updates to read status only.
revoke update on public.notifications from authenticated;
grant update (read, read_at) on public.notifications to authenticated;
