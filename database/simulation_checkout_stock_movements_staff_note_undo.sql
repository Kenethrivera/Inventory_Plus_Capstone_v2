-- Undo simulation_checkout_stock_movements_staff_note.sql.
-- Stops if an audited movement's attribution or identifying scope changed.

begin;

lock table public.transaction_history in share row exclusive mode;

do $undo$
declare
  v_mismatches integer;
  v_restored integer;
begin
  if to_regclass('private.simulation_checkout_stock_movements_v1') is null then
    raise exception 'Simulation audit table is missing';
  end if;

  select count(*) into v_mismatches
  from private.simulation_checkout_stock_movements_v1 audit
  left join public.transaction_history t on t.id = audit.transaction_id
  where t.id is null
     or t.location_id is distinct from audit.location_id
     or t.operation_id is distinct from audit.operation_id
     or t.transaction_type is distinct from 'checkout'
     or t.operation_scope is distinct from 'checkout'
     or t.user_id is distinct from audit.simulated_user_id
     or t.user_name is distinct from audit.simulated_user_name
     or t.note is distinct from audit.simulated_note;
  if v_mismatches > 0 then
    raise exception '% simulated movement(s) changed; review before undo',
      v_mismatches;
  end if;

  update public.transaction_history t
  set user_id = audit.previous_user_id,
      user_name = audit.previous_user_name,
      note = audit.previous_note
  from private.simulation_checkout_stock_movements_v1 audit
  where audit.transaction_id = t.id;
  get diagnostics v_restored = row_count;
  raise notice 'Restored % checkout stock movements.', v_restored;
end;
$undo$;

drop table private.simulation_checkout_stock_movements_v1;

commit;
