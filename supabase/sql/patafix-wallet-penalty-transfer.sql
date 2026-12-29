-- Install before publishing the matching PataFix UI. No existing balances are changed.
begin;

create or replace function public.patafix_wallet_penalty_options(p_client_id uuid)
returns table(loan_id uuid, loan_no text, unpaid numeric)
language sql stable security invoker set search_path = ''
as $$
  select l.id, l.loan_no, least(l.outstanding_balance, s.available, p.charged - r.paid)
  from public.loans l
  join public.loan_staff staff on staff.auth_user_id = auth.uid()
    and staff.is_active and staff.business_id = l.business_id
  cross join lateral (
    select sum(s.penalty_charged) as charged,
           sum(least(s.penalty_charged, greatest(0, s.total_due - s.total_paid))) as available
    from public.loan_schedules s
    where s.loan_id = l.id and s.business_id = l.business_id
      and s.status in ('paid','pending','partial','overdue')
  ) s
  cross join lateral (
    select sum(p.penalty_amount) as charged
    from public.loan_penalties p
    where p.loan_id = l.id and p.business_id = l.business_id and not p.is_waived
  ) p
  cross join lateral (
    select coalesce(sum(r.penalty_portion),0) as paid
    from public.loan_repayments r
    where r.loan_id = l.id and r.business_id = l.business_id
  ) r
  where l.business_id = public.current_patafix_business_id()
    and public.patafix_has_permission('manage_charge_adjustments',array['admin']::text[])
    and ('admin' = any(regexp_split_to_array(lower(staff.role),'\s*,\s*'))
      or staff.branch_name = l.branch_name)
    and l.client_id = p_client_id and l.status = 'active' and l.outstanding_balance > 0
    and p.charged = s.charged and p.charged > r.paid and s.available > 0
  order by l.loan_no;
$$;

create or replace function public.patafix_transfer_charge_to_penalty(
  p_from_client_id uuid, p_to_client_id uuid, p_loan_id uuid, p_amount numeric,
  p_transaction_date date, p_reference text, p_reason text, p_request_id uuid
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_biz text := public.current_patafix_business_id();
  v_staff public.loan_staff%rowtype;
  v_loan public.loans%rowtype;
  v_sender public.loan_clients%rowtype;
  v_target public.loan_clients%rowtype;
  v_today date := (now() at time zone 'Africa/Nairobi')::date;
  v_time timestamptz;
  v_ref text;
  v_unpaid numeric;
  v_balance numeric;
  v_remaining numeric;
  v_apply numeric;
  v_sched record;
  v_arrears numeric;
  v_oldest date;
  v_receipt text := 'WTP-' || replace(p_request_id::text,'-','');
  v_payment_id uuid;
  v_result jsonb;
begin
  select * into v_staff from public.loan_staff
  where auth_user_id = auth.uid() and business_id = v_biz and is_active;
  if v_staff.id is null or not coalesce(public.patafix_has_permission(
    'manage_charge_adjustments',array['admin']::text[]),false) then
    raise exception 'Charge transfer access is restricted.';
  end if;
  if p_request_id is null or p_from_client_id is null or p_to_client_id is null
     or p_loan_id is null or p_from_client_id = p_to_client_id then
    raise exception 'Select a different receiving client and their loan.';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount >= 1e12 or p_amount <> round(p_amount,2) then
    raise exception 'Enter a valid amount to two decimal places.';
  end if;
  if nullif(trim(p_reason),'') is null then raise exception 'Enter a transfer reason.'; end if;
  if p_transaction_date is null or p_transaction_date > v_today then
    raise exception 'Choose today or an earlier transfer date.';
  end if;
  select * into v_sender from public.loan_clients where business_id = v_biz and id = p_from_client_id;
  select * into v_target from public.loan_clients where business_id = v_biz and id = p_to_client_id;
  select * into v_loan from public.loans
    where business_id = v_biz and id = p_loan_id and client_id = p_to_client_id for update;
  if v_sender.id is null or v_target.id is null or v_loan.id is null then
    raise exception 'Both clients and the receiving loan must belong to this business.';
  end if;
  if not ('admin' = any(regexp_split_to_array(lower(v_staff.role),'\s*,\s*')))
      and (v_staff.branch_name is distinct from v_sender.branch_name
        or v_staff.branch_name is distinct from v_target.branch_name
        or v_staff.branch_name is distinct from v_loan.branch_name) then
    raise exception 'Transfer is outside your branch.';
  end if;
  -- Use the same wallet lock as refunds and ordinary transfers.
  perform pg_advisory_xact_lock(hashtext(v_biz||':'||p_from_client_id::text));
  if exists(select 1 from public.loan_repayments where business_id = v_biz and receipt_no = v_receipt) then
    raise exception 'This transfer was already recorded. Refresh the statement before retrying.';
  end if;
  if p_transaction_date < v_loan.disbursement_date then
    raise exception 'Transfer date cannot precede disbursement.';
  end if;
  perform 1 from public.loan_penalties where business_id = v_biz and loan_id = p_loan_id for update;
  perform 1 from public.loan_schedules where business_id = v_biz and loan_id = p_loan_id for update;
  select o.unpaid into v_unpaid from public.patafix_wallet_penalty_options(p_to_client_id) o
    where o.loan_id = p_loan_id;
  if v_unpaid is null or p_amount > v_unpaid then
    raise exception 'Available unpaid penalty is KES %. Check the receiving loan.',coalesce(v_unpaid,0);
  end if;
  v_balance := public.patafix_client_charge_balance(p_from_client_id);
  if p_amount > v_balance then raise exception 'Available Charges & Excess balance is KES %.',v_balance; end if;
  v_ref := coalesce(nullif(trim(p_reference),''),v_receipt);
  v_time := case when p_transaction_date = v_today then now()
    else (p_transaction_date + time '12:00') at time zone 'Africa/Nairobi' end;

  -- Do not reallocate principal, interest or deferred processing fees.
  insert into public.loan_repayments (business_id,loan_id,receipt_no,amount,payment_method,
    payment_reference,payment_date,principal_portion,interest_portion,penalty_portion,
    mpesa_confirmed,collected_by,notes,branch_name)
  values (v_biz,p_loan_id,v_receipt,p_amount,'charges_transfer',v_ref,v_time,0,0,p_amount,
    false,v_staff.id,'Penalty paid from Charges & Excess of '||v_sender.full_name||' | '||trim(p_reason),v_loan.branch_name)
  returning id into v_payment_id;
  insert into public.client_charge_transactions (business_id,client_id,loan_id,transaction_type,
    charge_type,amount,transaction_date,reference,payment_method,description,source_key,created_by)
  values (v_biz,p_from_client_id,p_loan_id,'loan_transfer_debit','other',p_amount,p_transaction_date,
    v_ref,'charges_transfer','Penalty for '||v_target.full_name||' | Loan '||v_loan.loan_no||' | '||trim(p_reason),
    'penalty-transfer:'||p_request_id::text,v_staff.id);

  v_remaining := p_amount;
  for v_sched in
    select * from public.loan_schedules where business_id = v_biz and loan_id = p_loan_id
      and status in ('pending','partial','overdue') and penalty_charged > 0 and total_paid < total_due
    order by due_date,installment_no
  loop
    exit when v_remaining = 0;
    v_apply := least(v_remaining,v_sched.penalty_charged,v_sched.total_due-v_sched.total_paid);
    update public.loan_schedules set total_paid = total_paid + v_apply,
      status = case when total_paid + v_apply = total_due then 'paid'
        when due_date < v_today then 'overdue' else 'partial' end,
      paid_at = case when total_paid + v_apply = total_due then v_time else null end
    where id = v_sched.id and business_id = v_biz;
    v_remaining := v_remaining - v_apply;
  end loop;
  if v_remaining <> 0 then raise exception 'The penalty schedule changed. Refresh and try again.'; end if;
  select coalesce(sum(total_due-total_paid),0),min(due_date) into v_arrears,v_oldest
    from public.loan_schedules where business_id = v_biz and loan_id = p_loan_id
      and status in ('pending','partial','overdue') and due_date < v_today and total_due > total_paid;
  update public.loans set total_paid = total_paid + p_amount,
    outstanding_balance = outstanding_balance - p_amount,
    status = case when outstanding_balance = p_amount then 'completed' else status end,
    arrears_amount = least(v_arrears,outstanding_balance - p_amount),
    overdue_days = case when outstanding_balance = p_amount then 0 else coalesce(v_today-v_oldest,0) end
  where id = p_loan_id and business_id = v_biz;
  insert into public.journal_entries (business_id,branch_name,date,ref,description,debit,credit,amount,synced)
  values (v_biz,v_loan.branch_name,p_transaction_date,v_ref,'Penalty transfer | '||v_sender.full_name
    ||' to '||v_target.full_name||' | Loan '||v_loan.loan_no||' | '||trim(p_reason),
    'Charges & Excess Account','Penalty Income',p_amount,false);
  v_result := jsonb_build_object('ok',true,'from_client_id',p_from_client_id,'to_client_id',p_to_client_id,
    'from_client',v_sender.full_name,'to_client',v_target.full_name,'loan_id',p_loan_id,'loan_no',v_loan.loan_no,
    'amount',p_amount,'reference',v_ref,'receipt_no',v_receipt,'reason',trim(p_reason),
    'wallet_balance',v_balance-p_amount,'loan_balance',v_loan.outstanding_balance-p_amount,
    'repayment_id',v_payment_id,'penalty_portion',p_amount);
  insert into public.loan_audit_log (business_id,user_id,action,table_name,record_id,new_value)
  values (v_biz,v_staff.id,'client_charge_transferred_to_penalty','loan_repayments',v_payment_id::text,v_result);
  return v_result;
end;
$$;

revoke all on function public.patafix_wallet_penalty_options(uuid) from public, anon;
revoke all on function public.patafix_transfer_charge_to_penalty(uuid,uuid,uuid,numeric,date,text,text,uuid) from public, anon;
grant execute on function public.patafix_wallet_penalty_options(uuid) to authenticated;
grant execute on function public.patafix_transfer_charge_to_penalty(uuid,uuid,uuid,numeric,date,text,text,uuid) to authenticated;
notify pgrst, 'reload schema';
commit;
select 'PataFix penalty transfers ready' as status;
