-- Run in the SQL Editor of the EXISTING simulation project only.
-- Expected project reference: skhguhocqjdhtsplncri.
-- This script is read only. Stop if the project URL or existing-record counts differ.
select current_database() as database_name,
       (select count(*) from public.orders) as existing_orders,
       (select count(*) from public.products) as existing_products,
       (select count(*) from public.locations) as existing_locations;

select table_schema,table_name
from information_schema.tables
where table_schema in ('public','private')
 and (table_name like '%forecast%' or table_name like '%replenish%'
      or table_name like '%supplier%' or table_name like '%restock%')
order by table_schema,table_name;

select table_schema, table_name, column_name, data_type, is_nullable
from information_schema.columns
where (table_schema, table_name) in (
  ('public','products'), ('public','locations'), ('public','orders'),
  ('public','order_history'), ('public','transaction_history')
)
order by table_schema, table_name, ordinal_position;

select n.nspname as schema_name, c.relname as table_name, t.tgname as trigger_name,
       pg_get_triggerdef(t.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
where not t.tgisinternal and n.nspname = 'public'
  and c.relname in ('products','locations','orders','order_history','transaction_history')
order by c.relname, t.tgname;

select n.nspname as schema_name, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as arguments
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('public','private')
  and (p.proname like '%forecast%' or p.proname like '%restock%'
       or p.proname like '%inventory%' or p.proname like '%order%')
order by n.nspname, p.proname;

select n.nspname as schema_name,c.relname as table_name,con.conname,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con join pg_class c on c.oid=con.conrelid
join pg_namespace n on n.oid=c.relnamespace
where n.nspname in ('public','private') and c.relname in
 ('products','locations','orders','order_history','transaction_history')
order by n.nspname,c.relname,con.conname;
