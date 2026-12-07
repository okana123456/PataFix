-- Run after patafix-okoa-loan.sql. Does not change existing products or loans.
begin;

do $$
begin
  if to_regprocedure('public.patafix_allocate_deferred_processing_fee()') is null
     or not exists (
       select 1 from pg_catalog.pg_trigger
       where tgrelid = 'public.loan_repayments'::regclass
         and tgname = 'patafix_allocate_deferred_processing_fee' and tgenabled in ('O', 'A')
     ) then
    raise exception 'Install patafix-okoa-loan.sql before enabling custom first-installment fees.';
  end if;
end;
$$;

create or replace function public.patafix_check_deferred_fee_disbursement()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not new.processing_fee_deferred and exists (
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

commit;
