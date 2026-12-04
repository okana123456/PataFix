-- Deploy the matching PataFix frontend before running this migration.
begin;

alter table public.loan_products
  add column if not exists processing_fee_timing text not null default 'upfront'
    check (processing_fee_timing in ('upfront', 'first_installment'));
alter table public.loans
  add column if not exists processing_fee_deferred boolean not null default false;
alter table public.loan_repayments
  add column if not exists processing_fee_portion numeric(14,2) not null default 0;

-- Allocate the deferred fee for every repayment entry point, including Daraja.
-- Existing loans keep their current allocation logic.
create or replace function public.patafix_allocate_deferred_processing_fee()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_loan public.loans%rowtype;
  v_fee_paid numeric;
  v_principal_paid numeric;
  v_interest_paid numeric;
  v_fee_left numeric;
  v_principal_left numeric;
  v_interest_left numeric;
  v_core numeric;
begin
  select * into v_loan
  from public.loans
  where id = new.loan_id and business_id = new.business_id and processing_fee_deferred
  for update;
  if not found then
    new.processing_fee_portion := 0;
    return new;
  end if;

  select coalesce(sum(processing_fee_portion), 0),
         coalesce(sum(principal_portion), 0),
         coalesce(sum(interest_portion), 0)
    into v_fee_paid, v_principal_paid, v_interest_paid
  from public.loan_repayments
  where loan_id = v_loan.id and business_id = v_loan.business_id;

  v_fee_left := greatest(0, v_loan.processing_fee - v_fee_paid);
  v_principal_left := greatest(0, v_loan.principal_amount - v_principal_paid);
  v_interest_left := greatest(0, v_loan.total_interest - v_interest_paid);
  v_core := greatest(0, new.amount - coalesce(new.penalty_portion, 0));
  new.processing_fee_portion := least(v_fee_left, v_core);
  v_core := v_core - new.processing_fee_portion;
  new.interest_portion := case when v_principal_left + v_interest_left > 0
    then least(v_interest_left, round(v_core * v_interest_left / (v_principal_left + v_interest_left), 2))
    else 0 end;
  new.principal_portion := v_core - new.interest_portion;
  return new;
end;
$$;

revoke execute on function public.patafix_allocate_deferred_processing_fee() from public;
drop trigger if exists patafix_allocate_deferred_processing_fee on public.loan_repayments;
create trigger patafix_allocate_deferred_processing_fee
before insert on public.loan_repayments
for each row execute function public.patafix_allocate_deferred_processing_fee();

-- Reject disbursement from an older cached app that still charges fees upfront.
create or replace function public.patafix_check_deferred_fee_disbursement()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not new.processing_fee_deferred and new.business_id = 'BIZ-58D22296' and exists (
    select 1
    from public.loan_applications a
    join public.loan_products p on p.id = a.product_id and p.business_id = a.business_id
    where a.id = new.application_id and a.business_id = new.business_id
      and p.processing_fee_timing = 'first_installment'
  ) then
    raise exception 'Refresh PataFix before disbursing this loan so the fee is included in the first installment.';
  end if;
  return new;
end;
$$;

revoke execute on function public.patafix_check_deferred_fee_disbursement() from public;
drop trigger if exists patafix_check_deferred_fee_disbursement on public.loans;
create trigger patafix_check_deferred_fee_disbursement
before insert on public.loans
for each row execute function public.patafix_check_deferred_fee_disbursement();

insert into public.loan_products (
  business_id, name, description, min_amount, max_amount, interest_rate,
  interest_type, interest_period, min_term_weeks, max_term_weeks,
  processing_fee_pct, processing_fee_type, processing_fee_value, processing_fee_timing,
  registration_fee, repayment_frequency, term_unit, late_penalty_pct,
  requires_guarantor, is_active
)
select
  'BIZ-58D22296', 'Okoa Loan', 'Monthly installments; 8% processing fee with the first installment.',
  12000, 40000, 20, 'flat', 'monthly', 4, 12,
  8, 'percent', 8, 'first_installment', 0, 'monthly', 'months', 0, true, true
where not exists (
  select 1 from public.loan_products
  where business_id = 'BIZ-58D22296' and lower(trim(name)) = 'okoa loan'
);

commit;

select business_id, name, min_amount, max_amount, interest_rate, interest_period,
       min_term_weeks / 4 as min_months, max_term_weeks / 4 as max_months,
       repayment_frequency, processing_fee_value, processing_fee_timing, is_active
from public.loan_products
where business_id = 'BIZ-58D22296' and lower(trim(name)) = 'okoa loan';
