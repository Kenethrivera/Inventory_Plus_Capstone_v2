-- Removes product_map_assignment_v1. Store Map assignment will stop working
-- until the app is pointed at another save path.
begin;

drop function if exists public.product_map_assignment_v1(text, uuid, text);

commit;
