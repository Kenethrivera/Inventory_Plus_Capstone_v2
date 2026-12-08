-- Simulation-only attribution of receipt-history checkout stock movements.
-- Run on an isolated Supabase branch or test copy. The old receipts do not
-- establish who cashiered them; this script assigns them to Keneth Rivera
-- for the requested display. The Stock movements page will show:
--   Staff: Keneth Rivera       Reason / note: checkout
-- Run simulation_checkout_stock_movements_staff_note_undo.sql to revert.

begin;

create table if not exists private.simulation_checkout_stock_movements_v1 (
  transaction_id uuid primary key
    references public.transaction_history(id) on delete restrict,
  location_id uuid not null,
  operation_id text not null,
  previous_user_id bigint,
  previous_user_name text,
  previous_note text,
  simulated_user_id bigint not null,
  simulated_user_name text not null,
  simulated_note text not null,
  applied_at timestamptz not null default clock_timestamp()
);
alter table private.simulation_checkout_stock_movements_v1
  enable row level security;
revoke all on private.simulation_checkout_stock_movements_v1
  from public, anon, authenticated;

-- Keep the checked set stable until the audit rows and update commit.
lock table public.transaction_history in share row exclusive mode;

do $simulation$
declare
  v_cashier_id bigint;
  v_cashier_name text;
  v_location_id uuid;
  v_candidates integer;
  v_saved integer;
  v_updated integer;
begin
  select p.id, p.name, p.location_id
    into v_cashier_id, v_cashier_name, v_location_id
  from public.profiles p
  where p.id = 6
    and p.username = 'keneth'
    and p.name = 'Keneth Rivera'
    and p.role = 'staff'
    and p.is_active is true;
  if not found or v_location_id is null then
    raise exception 'Active Keneth Rivera cashier profile is missing or changed';
  end if;

  select count(*) into v_candidates
  from public.transaction_history t
  where t.location_id = v_location_id
    and t.transaction_type = 'checkout'
    and t.operation_scope = 'checkout'
    and t.operation_id like 'receipt-history-repair-v1:%'
    and t.user_id is null
    and t.user_name = 'checkout'
    and t.note = '-';
  if v_candidates <> 306 then
    raise exception 'Expected 306 matching checkout movement rows, found %; review the scope',
      v_candidates;
  end if;

  insert into private.simulation_checkout_stock_movements_v1 (
    transaction_id, location_id, operation_id,
    previous_user_id, previous_user_name, previous_note,
    simulated_user_id, simulated_user_name, simulated_note
  )
  select t.id, t.location_id, t.operation_id,
         t.user_id, t.user_name, t.note,
         v_cashier_id, v_cashier_name, t.user_name
  from public.transaction_history t
  where t.location_id = v_location_id
    and t.transaction_type = 'checkout'
    and t.operation_scope = 'checkout'
    and t.operation_id like 'receipt-history-repair-v1:%'
    and t.user_id is null
    and t.user_name = 'checkout'
    and t.note = '-';
  get diagnostics v_saved = row_count;
  if v_saved <> v_candidates then
    raise exception 'Saved % audit rows for % candidates', v_saved, v_candidates;
  end if;

  update public.transaction_history t
  set user_id = audit.simulated_user_id,
      user_name = audit.simulated_user_name,
      note = audit.simulated_note
  from private.simulation_checkout_stock_movements_v1 audit
  where audit.transaction_id = t.id
    and t.location_id = v_location_id
    and t.transaction_type = 'checkout'
    and t.operation_scope = 'checkout'
    and t.operation_id like 'receipt-history-repair-v1:%'
    and t.user_id is null
    and t.user_name = 'checkout'
    and t.note = '-';
  get diagnostics v_updated = row_count;
  if v_updated <> v_candidates then
    raise exception 'Updated % checkout movements, expected %',
      v_updated, v_candidates;
  end if;

  raise notice 'Moved checkout to Reason / note and assigned Keneth Rivera to % stock movements.',
    v_updated;
end;
$simulation$;

commit;

select count(*) as simulated_stock_movements
from private.simulation_checkout_stock_movements_v1;
