-- PataFix performance fix: run this whole script once in the Supabase SQL editor.
-- Changes no business records. If any part fails, everything is undone.
-- Best run at a quiet time: while each index builds (usually seconds), saves
-- to that table wait briefly; nothing is lost.

begin;

set local lock_timeout = '15s';
set local statement_timeout = '10min';

-- 1. Keep a copy of the current rules (private schema, not visible to the app).
create schema if not exists patafix_backup;
revoke all on schema patafix_backup from public, anon, authenticated;
create table if not exists patafix_backup.policies_20261221 as
  select now() as saved_at, schemaname, tablename, policyname, cmd, roles, qual, with_check
  from pg_policies where schemaname = 'public';

-- 2. Check each business once per query instead of once per row.
create or replace function public.patafix_accessible_business_ids()
returns setof text
language sql
stable
security definer
set search_path = public
as $$
  select distinct s.business_id
  from public.loan_staff s
  where (
      s.auth_user_id = auth.uid()
      or lower(trim(s.email)) = lower(trim(coalesce(auth.jwt() ->> 'email', '')))
    )
    and s.is_active = true
    and s.business_id is not null;
$$;

revoke all on function public.patafix_accessible_business_ids() from public;
grant execute on function public.patafix_accessible_business_ids() to anon, authenticated, service_role;

do $$
declare
  p record;
  v_qual text;
  v_check text;
  v_sql text;
begin
  for p in
    select schemaname, tablename, policyname, qual, with_check
    from pg_policies
    where schemaname = 'public'
      and (
        coalesce(qual,'') ~ 'patafix_can_access_business\(business_id\)|current_patafix_business_id\(\)'
        or coalesce(with_check,'') ~ 'patafix_can_access_business\(business_id\)|current_patafix_business_id\(\)'
      )
  loop
    v_qual := p.qual;
    v_check := p.with_check;
    if v_qual is not null then
      v_qual := regexp_replace(v_qual, '(public\.)?patafix_can_access_business\(business_id\)',
        '(business_id IN (SELECT public.patafix_accessible_business_ids()))', 'g');
      v_qual := regexp_replace(v_qual, '(?<!SELECT )(public\.)?current_patafix_business_id\(\)',
        '(SELECT public.current_patafix_business_id())', 'g');
    end if;
    if v_check is not null then
      v_check := regexp_replace(v_check, '(public\.)?patafix_can_access_business\(business_id\)',
        '(business_id IN (SELECT public.patafix_accessible_business_ids()))', 'g');
      v_check := regexp_replace(v_check, '(?<!SELECT )(public\.)?current_patafix_business_id\(\)',
        '(SELECT public.current_patafix_business_id())', 'g');
    end if;
    if v_qual is distinct from p.qual or v_check is distinct from p.with_check then
      v_sql := format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
      if v_qual is not null then v_sql := v_sql || ' using (' || v_qual || ')'; end if;
      if v_check is not null then v_sql := v_sql || ' with check (' || v_check || ')'; end if;
      execute v_sql;
    end if;
  end loop;
end $$;

-- 3. Indexes for the lists the app reads.
create index if not exists loan_staff_email_lookup_idx on public.loan_staff (lower(trim(email)));
create index if not exists loan_clients_business_created_idx on public.loan_clients (business_id, created_at, id);
create index if not exists loans_business_created_idx on public.loans (business_id, created_at, id);
create index if not exists loan_applications_business_created_idx on public.loan_applications (business_id, created_at, id);
create index if not exists loan_schedules_business_created_idx on public.loan_schedules (business_id, created_at, id);
create index if not exists loan_repayments_business_created_idx on public.loan_repayments (business_id, created_at, id);
create index if not exists client_charge_transactions_business_created_idx on public.client_charge_transactions (business_id, created_at, id);
create index if not exists loan_audit_log_business_created_idx on public.loan_audit_log (business_id, created_at desc);

commit;

-- 4. Result check (this is what the editor shows when it finishes).
select
  'PataFix performance fix applied' as status,
  (select count(*) from pg_policies where schemaname = 'public'
     and (coalesce(qual,'')||coalesce(with_check,'')) ~ 'patafix_accessible_business_ids|SELECT current_patafix_business_id') as rules_updated,
  (select count(*) from pg_policies where schemaname = 'public'
     and (coalesce(qual,'')||coalesce(with_check,'')) ~ 'patafix_can_access_business\(business_id\)') as old_rules_left_should_be_0,
  (select count(*) from pg_indexes where schemaname = 'public' and indexname in (
     'loan_staff_email_lookup_idx','loan_clients_business_created_idx','loans_business_created_idx',
     'loan_applications_business_created_idx','loan_schedules_business_created_idx','loan_repayments_business_created_idx',
     'client_charge_transactions_business_created_idx','loan_audit_log_business_created_idx')) as indexes_ready_should_be_8;
