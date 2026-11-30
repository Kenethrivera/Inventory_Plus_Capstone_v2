-- Synthetic Helper/Bodegero assignments for completed orders.
-- Run only on an isolated Supabase branch or test copy. These are not facts
-- about who handled historical sales. The SIMULATED: marker remains visible
-- in Orders & activity. Run the matching _undo.sql file to restore the rows.
-- Only a needed role whose ID and display name are both blank is filled.

begin;

-- Preserve each role's prior assignment fields for the undo script.
create table if not exists private.simulation_completed_order_staff_v1 (
  order_id uuid not null references public.orders(id) on delete restrict,
  role text not null check (role in ('helper', 'bodegero')),
  previous_id text,
  previous_name text,
  simulated_id text not null,
  simulated_name text not null,
  simulated_at timestamptz not null default clock_timestamp(),
  primary key (order_id, role)
);
alter table private.simulation_completed_order_staff_v1
  enable row level security;
revoke all on private.simulation_completed_order_staff_v1
  from public, anon, authenticated;

-- Keep workload counts stable and prevent competing assignment updates.
lock table public.orders in share row exclusive mode;

do $simulation$
declare
  v_order record;
  v_has_light boolean;
  v_has_heavy boolean;
  v_need_helper boolean;
  v_need_bodegero boolean;
  v_profile_id bigint;
  v_profile_name text;
  v_helper_id text;
  v_helper_name text;
  v_bodegero_id text;
  v_bodegero_name text;
  v_helper_count integer := 0;
  v_bodegero_count integer := 0;
  v_missing_helper_profile integer := 0;
  v_missing_bodegero_profile integer := 0;
  v_affected integer;
begin
  if to_regclass('public.order_history') is null
     or to_regclass('public.bodegero_loading_clocks') is null
     or to_regclass('public.order_loading_proofs') is null
     or to_regclass('public.order_heavy_scans') is null
     or not exists (
       select 1 from pg_trigger
       where tgrelid = 'public.orders'::regclass
         and tgname = 'orders_zz_bodegero_clock_v1'
         and tgenabled = 'O'
     ) then
    raise exception 'Order history and Bodegero loading migrations are required';
  end if;

  -- Name-only historical rows must not be confused with identical profiles.
  if exists (
    select 1 from public.profiles p
    where p.role in ('helper', 'bodegero') and p.is_active is true
    group by p.location_id, p.role, lower(btrim(p.name))
    having count(*) > 1 or lower(btrim(p.name)) = ''
  ) then
    raise exception 'Active staff names must be nonblank and unique per location and role';
  end if;

  for v_order in
    select o.id, o.location_id, o.items,
           o.assigned_helper_id, o.assigned_helper_name,
           o.assigned_bodegero_id, o.assigned_bodegero_name
    from public.orders o
    where o.status = 'completed'
      and o.location_id is not null
      and jsonb_typeof(o.items) = 'array'
      and (
        (o.assigned_helper_id is null
         and nullif(btrim(o.assigned_helper_name), '') is null)
        or
        (o.assigned_bodegero_id is null
         and nullif(btrim(o.assigned_bodegero_name), '') is null)
      )
    order by o.location_id, o.created_at, o.id
    for update of o
  loop
    v_helper_id := null;
    v_helper_name := null;
    v_bodegero_id := null;
    v_bodegero_name := null;

    -- Match the app: a missing requires_loading flag means a Helper item.
    select coalesce(bool_or((item.value ->> 'requires_loading')
                            is distinct from 'true'), false),
           coalesce(bool_or((item.value ->> 'requires_loading') = 'true'),
                    false)
      into v_has_light, v_has_heavy
    from jsonb_array_elements(v_order.items) as item(value);

    v_need_helper := v_has_light
      and v_order.assigned_helper_id is null
      and nullif(btrim(v_order.assigned_helper_name), '') is null;
    v_need_bodegero := v_has_heavy
      and v_order.assigned_bodegero_id is null
      and nullif(btrim(v_order.assigned_bodegero_name), '') is null;
    if not (v_need_helper or v_need_bodegero) then
      continue;
    end if;

    -- Every orders UPDATE syncs the entire history row and invokes the
    -- Bodegero clock trigger. Reject inconsistent existing history before
    -- either role is changed, including on mixed orders.
    if v_order.assigned_bodegero_id is not null
       or not exists (select 1 from public.order_history h
                      where h.order_id = v_order.id::text)
       or exists (
         select 1 from public.order_history h
         where h.order_id = v_order.id::text
           and (h.assigned_helper_id is distinct from v_order.assigned_helper_id
             or h.assigned_helper_name is distinct from v_order.assigned_helper_name
             or h.assigned_bodegero_id is distinct from v_order.assigned_bodegero_id
             or h.assigned_bodegero_name is distinct from v_order.assigned_bodegero_name
             or h.bodegero_assigned_at is not null
             or h.loading_started_at is not null
             or h.loading_paused_seconds is not null)
       ) or exists (select 1 from public.bodegero_loading_clocks c
                    where c.order_id = v_order.id)
         or exists (select 1 from public.order_loading_proofs proof
                    where proof.order_id = v_order.id)
         or exists (select 1 from public.order_heavy_scans scan
                    where scan.order_id = v_order.id) then
      raise exception 'Order % has existing Bodegero work or inconsistent history; review before simulating',
        v_order.id;
    end if;

    if v_need_helper then
      -- Recount after each assignment. Existing IDs and matching name-only
      -- rows both contribute to the load of each active local worker.
      select p.id, p.name into v_profile_id, v_profile_name
      from public.profiles p
      where p.location_id = v_order.location_id
        and p.role = 'helper' and p.is_active is true
      order by (
        select count(*) from public.orders assigned_order
        where assigned_order.location_id = v_order.location_id
          and (assigned_order.assigned_helper_id = p.id::text
            or (assigned_order.assigned_helper_id is null
              and lower(btrim(coalesce(assigned_order.assigned_helper_name, '')))
                in (lower(btrim(p.name)),
                    lower('SIMULATED: ' || btrim(p.name)))))
      ), md5(v_order.id::text || ':' || p.id::text), p.id
      limit 1;

      if found then
        v_helper_id := v_profile_id::text;
        v_helper_name := 'SIMULATED: ' || btrim(v_profile_name);
      else
        v_missing_helper_profile := v_missing_helper_profile + 1;
      end if;
    end if;

    if v_need_bodegero then
      select p.id, p.name into v_profile_id, v_profile_name
      from public.profiles p
      where p.location_id = v_order.location_id
        and p.role = 'bodegero' and p.is_active is true
      order by (
        select count(*) from public.orders assigned_order
        where assigned_order.location_id = v_order.location_id
          and (assigned_order.assigned_bodegero_id = p.id::text
            or (assigned_order.assigned_bodegero_id is null
              and lower(btrim(coalesce(assigned_order.assigned_bodegero_name, '')))
                in (lower(btrim(p.name)),
                    lower('SIMULATED: ' || btrim(p.name)))))
      ), md5(v_order.id::text || ':' || p.id::text), p.id
      limit 1;

      if found then
        v_bodegero_id := v_profile_id::text;
        v_bodegero_name := 'SIMULATED: ' || btrim(v_profile_name);
      else
        v_missing_bodegero_profile := v_missing_bodegero_profile + 1;
      end if;
    end if;

    if v_helper_id is not null then
      insert into private.simulation_completed_order_staff_v1
        (order_id, role, previous_id, previous_name,
         simulated_id, simulated_name)
      values (v_order.id, 'helper', v_order.assigned_helper_id,
              v_order.assigned_helper_name, v_helper_id, v_helper_name);

      update public.orders o
      set assigned_helper_id = v_helper_id,
          assigned_helper_name = v_helper_name
      where o.id = v_order.id and o.status = 'completed'
        and o.assigned_helper_id is null
        and nullif(btrim(o.assigned_helper_name), '') is null;
      get diagnostics v_affected = row_count;
      if v_affected <> 1 then
        raise exception 'Helper simulation update failed for order %', v_order.id;
      end if;
      v_helper_count := v_helper_count + 1;
    end if;

    if v_bodegero_id is not null then
      insert into private.simulation_completed_order_staff_v1
        (order_id, role, previous_id, previous_name,
         simulated_id, simulated_name)
      values (v_order.id, 'bodegero', v_order.assigned_bodegero_id,
              v_order.assigned_bodegero_name,
              v_bodegero_id, v_bodegero_name);

      update public.orders o
      set assigned_bodegero_id = v_bodegero_id,
          assigned_bodegero_name = v_bodegero_name
      where o.id = v_order.id and o.status = 'completed'
        and o.assigned_bodegero_id is null
        and nullif(btrim(o.assigned_bodegero_name), '') is null;
      get diagnostics v_affected = row_count;
      if v_affected <> 1 then
        raise exception 'Bodegero simulation update failed for order %', v_order.id;
      end if;

      -- The existing trigger creates a loading clock and history timestamp.
      -- Remove those synthetic timing records before this transaction commits;
      -- keep the simulated ID/name in orders and order_history for the UI.
      delete from public.bodegero_loading_clocks c
      where c.order_id = v_order.id
        and c.bodegero_id = v_bodegero_id::bigint;
      get diagnostics v_affected = row_count;
      if v_affected <> 1 then
        raise exception 'Expected one new loading clock for order %', v_order.id;
      end if;

      update public.order_history h
      set bodegero_assigned_at = null,
          loading_started_at = null,
          loading_paused_seconds = null
      where h.order_id = v_order.id::text
        and h.assigned_bodegero_id = v_bodegero_id;
      get diagnostics v_affected = row_count;
      if v_affected <> 1 then
        raise exception 'Bodegero history cleanup failed for order %', v_order.id;
      end if;
      v_bodegero_count := v_bodegero_count + 1;
    end if;
  end loop;

  if exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.bodegero_loading_clocks c on c.order_id = audit.order_id
    where audit.role = 'bodegero'
  ) or exists (
    select 1 from private.simulation_completed_order_staff_v1 audit
    join public.order_history h on h.order_id = audit.order_id::text
    where audit.role = 'bodegero'
      and (h.bodegero_assigned_at is not null
        or h.loading_started_at is not null
        or h.loading_paused_seconds is not null)
  ) then
    raise exception 'A simulated Bodegero has a loading clock or performance timing';
  end if;

  raise notice 'Simulated % Helper and % Bodegero assignments.',
    v_helper_count, v_bodegero_count;
  raise notice 'No active same-location profile for % Helper and % Bodegero vacancies.',
    v_missing_helper_profile, v_missing_bodegero_profile;
end;
$simulation$;

commit;

select role, count(*) as simulated_assignments
from private.simulation_completed_order_staff_v1
group by role
order by role;
