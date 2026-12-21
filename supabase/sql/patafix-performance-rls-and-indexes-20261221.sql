-- PataFix performance: faster tenant checks and supporting indexes (21 Dec 2026)
--
-- What this does
--   1. Adds patafix_accessible_business_ids(), which returns the businesses the
--      signed-in user may access using exactly the same rule as
--      patafix_can_access_business(): an active loan_staff row linked to the
--      user's auth id or email.
--   2. Rewrites row-level security policies so that rule is worked out once per
--      query instead of once per row. Only the expression text changes:
--        patafix_can_access_business(business_id)
--          -> business_id IN (SELECT patafix_accessible_business_ids())
--        current_patafix_business_id()
--          -> (SELECT current_patafix_business_id())
--      Policy names, commands, roles and every other condition stay the same,
--      so each business still sees only its own rows.
--   3. Adds indexes for the business-wide lists the app pages through
--      (business, then date created, then id: the order the app now reads in).
--
-- What this does not do
--   It changes no rows in any table: no loans, schedules, repayments, M-Pesa
--   records, charges or subscriptions are touched.
--
-- How to run (Supabase SQL editor)
--   Step 1 (optional): run the PREVIEW query at the bottom first to see the
--           policies that will change.
--   Step 2: run PART A (one transaction; it rolls back completely on any error).
--   Step 3: run PART B one statement at a time (highlight one CREATE INDEX
--           and run it, then the next). CREATE INDEX CONCURRENTLY cannot share
--           a run with other statements, and it does not block payments or
--           other writes while it builds. Re-running is safe.
--
-- Rollback for PART A is at the very bottom of this file.

-- ════════════════════════════ PART A ════════════════════════════
begin;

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

-- Rewrite every public-schema policy that uses the per-row helpers.
do $$
declare
  p record;
  v_qual text;
  v_check text;
  v_sql text;
  v_changed integer := 0;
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
    -- Guard so already-rewritten policies are not wrapped twice.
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
      v_changed := v_changed + 1;
    end if;
  end loop;
  raise notice 'PataFix: % policies rewritten', v_changed;
end $$;

commit;

-- ════════════════════════════ PART B ════════════════════════════
-- Run separately from PART A. Each statement is independent.
create index concurrently if not exists loan_staff_email_lookup_idx
  on public.loan_staff (lower(trim(email)));
create index concurrently if not exists loan_clients_business_created_idx
  on public.loan_clients (business_id, created_at, id);
create index concurrently if not exists loans_business_created_idx
  on public.loans (business_id, created_at, id);
create index concurrently if not exists loan_applications_business_created_idx
  on public.loan_applications (business_id, created_at, id);
create index concurrently if not exists loan_schedules_business_created_idx
  on public.loan_schedules (business_id, created_at, id);
create index concurrently if not exists loan_repayments_business_created_idx
  on public.loan_repayments (business_id, created_at, id);
create index concurrently if not exists client_charge_transactions_business_created_idx
  on public.client_charge_transactions (business_id, created_at, id);
create index concurrently if not exists loan_audit_log_business_created_idx
  on public.loan_audit_log (business_id, created_at desc);

-- ════════════════════════════ PREVIEW ════════════════════════════
-- select tablename, policyname, cmd, qual, with_check
-- from pg_policies
-- where schemaname = 'public'
--   and (coalesce(qual,'') ~ 'patafix_can_access_business\(business_id\)|current_patafix_business_id\(\)'
--     or coalesce(with_check,'') ~ 'patafix_can_access_business\(business_id\)|current_patafix_business_id\(\)')
-- order by tablename, policyname;

-- ════════════════════════════ ROLLBACK (PART A) ════════════════════════════
-- Restores the original per-row expressions. The helper function can stay.
-- do $$
-- declare p record; v_qual text; v_check text; v_sql text;
-- begin
--   for p in select schemaname, tablename, policyname, qual, with_check from pg_policies
--            where schemaname='public'
--              and (coalesce(qual,'')||coalesce(with_check,'')) ~ 'patafix_accessible_business_ids|SELECT current_patafix_business_id'
--   loop
--     v_qual := regexp_replace(regexp_replace(p.qual,
--       '\(business_id IN \( SELECT patafix_accessible_business_ids\(\) AS patafix_accessible_business_ids\)\)',
--       'patafix_can_access_business(business_id)','g'),
--       '\( SELECT current_patafix_business_id\(\) AS current_patafix_business_id\)',
--       'current_patafix_business_id()','g');
--     v_check := regexp_replace(regexp_replace(p.with_check,
--       '\(business_id IN \( SELECT patafix_accessible_business_ids\(\) AS patafix_accessible_business_ids\)\)',
--       'patafix_can_access_business(business_id)','g'),
--       '\( SELECT current_patafix_business_id\(\) AS current_patafix_business_id\)',
--       'current_patafix_business_id()','g');
--     v_sql := format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
--     if v_qual is not null then v_sql := v_sql || ' using (' || v_qual || ')'; end if;
--     if v_check is not null then v_sql := v_sql || ' with check (' || v_check || ')'; end if;
--     execute v_sql;
--   end loop;
-- end $$;
