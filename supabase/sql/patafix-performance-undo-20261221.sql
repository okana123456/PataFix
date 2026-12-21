-- Undo the PataFix performance fix: puts back the security rules saved
-- before the fix ran. Indexes are left in place (they only speed up reads).
begin;
do $$
declare b record; v_sql text;
begin
  if to_regclass('patafix_backup.policies_20261221') is null then
    raise exception 'No saved copy found. Nothing was changed.';
  end if;
  for b in
    select k.* from patafix_backup.policies_20261221 k
    join pg_policies p using (schemaname, tablename, policyname)
    where coalesce(p.qual,'') is distinct from coalesce(k.qual,'')
       or coalesce(p.with_check,'') is distinct from coalesce(k.with_check,'')
  loop
    v_sql := format('alter policy %I on %I.%I', b.policyname, b.schemaname, b.tablename);
    if b.qual is not null then v_sql := v_sql || ' using (' || b.qual || ')'; end if;
    if b.with_check is not null then v_sql := v_sql || ' with check (' || b.with_check || ')'; end if;
    execute v_sql;
  end loop;
end $$;
commit;
select 'PataFix rules restored' as status,
  (select count(*) from pg_policies p join patafix_backup.policies_20261221 k using (schemaname, tablename, policyname)
    where coalesce(p.qual,'') is distinct from coalesce(k.qual,'') or coalesce(p.with_check,'') is distinct from coalesce(k.with_check,'')) as differences_should_be_0;
