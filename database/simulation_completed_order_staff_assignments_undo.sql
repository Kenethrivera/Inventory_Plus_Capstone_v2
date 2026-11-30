-- Undo simulation_completed_order_staff_assignments.sql.
-- A mismatch aborts the transaction and keeps the audit table for review.

begin;

lock table public.orders in share row exclusive mode;

do $undo$
declare
  v_mismatches integer;
  v_helpers integer;
  v_bodegeros integer;
begin
  if to_regclass('private.simulation_completed_order_staff_v1') is null then
    raise exception 'Simulation audit table is missing';
  end if;

  select count(*) into v_mismatches
  from private.simulation_completed_order_staff_v1 audit
  left join public.orders o on o.id = audit.order_id
  left join public.order_history h on h.order_id = audit.order_id::text
  where o.id is null or o.status <> 'completed' or h.order_id is null
     or case audit.role
          when 'helper' then
            o.assigned_helper_id is distinct from audit.simulated_id
            or o.assigned_helper_name is distinct from audit.simulated_name
            or h.assigned_helper_id is distinct from audit.simulated_id
            or h.assigned_helper_name is distinct from audit.simulated_name
          when 'bodegero' then
            o.assigned_bodegero_id is distinct from audit.simulated_id
            or o.assigned_bodegero_name is distinct from audit.simulated_name
            or h.assigned_bodegero_id is distinct from audit.simulated_id
            or h.assigned_bodegero_name is distinct from audit.simulated_name
        end;
  if v_mismatches > 0 then
    raise exception '% simulated assignment(s) changed; review before undo',
      v_mismatches;
  end if;

  -- Restoring a Helper also fires the Bodegero trigger. Never run it over
  -- genuine Bodegero work added after this simulation.
  if exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.orders o on o.id = audit.order_id
    where o.assigned_bodegero_id is not null
      and not exists (
        select 1 from private.simulation_completed_order_staff_v1 b
        where b.order_id = audit.order_id and b.role = 'bodegero'
      )
  ) then
    raise exception 'A Bodegero was assigned after simulation; review before undo';
  end if;

  if exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.bodegero_loading_clocks c on c.order_id = audit.order_id
  ) or exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.order_loading_proofs proof on proof.order_id = audit.order_id
  ) or exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.order_heavy_scans scan on scan.order_id = audit.order_id
  ) or exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.order_history h on h.order_id = audit.order_id::text
    where h.bodegero_assigned_at is not null
        or h.loading_started_at is not null
        or h.loading_paused_seconds is not null
  ) then
    raise exception 'Bodegero work or timing was added; review before undo';
  end if;

  update public.orders o
  set assigned_helper_id = audit.previous_id,
      assigned_helper_name = audit.previous_name
  from private.simulation_completed_order_staff_v1 audit
  where audit.order_id = o.id and audit.role = 'helper';
  get diagnostics v_helpers = row_count;

  update public.orders o
  set assigned_bodegero_id = audit.previous_id,
      assigned_bodegero_name = audit.previous_name
  from private.simulation_completed_order_staff_v1 audit
  where audit.order_id = o.id and audit.role = 'bodegero';
  get diagnostics v_bodegeros = row_count;

  raise notice 'Restored % Helper and % Bodegero assignments.',
    v_helpers, v_bodegeros;
end;
$undo$;

drop table private.simulation_completed_order_staff_v1;

commit;
