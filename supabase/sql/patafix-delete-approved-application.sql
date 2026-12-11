-- PataFix: remove an approved application only before a loan record exists.
begin;

create or replace function public.patafix_guard_approved_application_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_staff_id uuid;
  v_role text;
  v_email text := nullif(lower(trim(auth.jwt()->>'email')), '');
begin
  if auth.uid() is not null then
    if public.current_patafix_business_id() is distinct from old.business_id then
      raise exception 'Application not found for this business.';
    end if;

    select s.id, s.role into v_staff_id, v_role
    from public.loan_staff s
    where s.business_id = old.business_id and s.is_active
      and (s.auth_user_id = auth.uid()
        or (s.auth_user_id is null and lower(trim(s.email)) = v_email))
    order by (s.auth_user_id = auth.uid()) desc nulls last,
             s.last_login desc nulls last, s.id
    limit 1;

    if v_staff_id is null or not (
      'admin' = any(regexp_split_to_array(lower(trim(coalesce(v_role, ''))), '\s*,\s*'))
    ) then
      raise exception 'Only an administrator can delete an approved application.';
    end if;
  end if;

  if exists (select 1 from public.loans l where l.application_id = old.id) then
    raise exception 'A loan is already linked to this application. It cannot be deleted.';
  end if;

  insert into public.loan_audit_log
    (business_id, user_id, action, table_name, record_id, old_value)
  values
    (old.business_id, v_staff_id, 'application_deleted', 'loan_applications',
     old.id::text, jsonb_build_object('application_no', old.application_no,
       'status', old.status, 'client_id', old.client_id, 'loan_officer_id', old.loan_officer_id,
       'product_id', old.product_id, 'applied_amount', old.applied_amount));
  return old;
end;
$$;

revoke all on function public.patafix_guard_approved_application_delete() from public, anon;
drop trigger if exists patafix_guard_approved_application_delete on public.loan_applications;
create trigger patafix_guard_approved_application_delete
before delete on public.loan_applications
for each row when (old.status = 'approved')
execute function public.patafix_guard_approved_application_delete();

create or replace function public.patafix_delete_approved_application(p_application_id uuid)
returns uuid
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_business_id text := public.current_patafix_business_id();
  v_deleted uuid;
begin
  if auth.uid() is null or v_business_id is null then
    raise exception 'Sign in to your PataFix business to delete this application.';
  end if;

  -- The application lock conflicts with the foreign-key lock for a new loan.
  perform 1 from public.loan_applications a
  where a.id = p_application_id and a.business_id = v_business_id and a.status = 'approved'
  for update;

  if not found then
    raise exception 'This application is no longer approved or could not be found. Refresh and check its status.';
  end if;

  delete from public.loan_applications a
  where a.id = p_application_id and a.business_id = v_business_id and a.status = 'approved'
  returning a.id into v_deleted;

  if v_deleted is null then
    raise exception 'Application was not deleted. Check your permissions and refresh.';
  end if;
  return v_deleted;
end;
$$;

revoke all on function public.patafix_delete_approved_application(uuid) from public, anon;
grant execute on function public.patafix_delete_approved_application(uuid) to authenticated;

commit;
