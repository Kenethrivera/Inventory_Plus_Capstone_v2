-- Location 1 only: admit the certified three-year Seasonal Experimental input
-- window for the September 11, 2025 current operational cycle. The existing
-- per-product, per-day verified coverage check remains mandatory.
do $$
declare
  old_definition text;
  new_definition text;
begin
  select pg_get_functiondef(p.oid) into old_definition
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'private'
    and p.proname = 'forecast_verified_input_snapshot_v1';

  if old_definition is null
     or old_definition not like '%p_start < date ''2024-09-11''%'
     or old_definition not like '%p_location_id is distinct from ''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid%'
     or old_definition not like '%c.status=''verified''%'
     or old_definition not like '%c.start_date<=day.business_date::date%'
  then
    raise exception 'Unexpected verified-input guard definition';
  end if;

  new_definition := replace(
    old_definition,
    'p_start < date ''2024-09-11''',
    'p_start < date ''2024-01-01'''
  );
  execute new_definition;
end $$;
