-- Saves a product's Store Map placement (products.map_element_id).
-- The products table only allows reads for the app key, so direct updates
-- from the app changed 0 rows without an error and assignments vanished on
-- refresh. This function checks the app session, requires Admin, and only
-- touches products in the admin's own store location.
begin;

create or replace function public.product_map_assignment_v1 (
  p_session_token  text,
  p_product_id     uuid,
  p_map_element_id text
)
  returns boolean
  language plpgsql
  security definer
  set search_path to 'public', 'private', 'extensions', 'pg_temp'
  as $function$
declare
  v_profile record;
begin
  select * into v_profile
  from private.require_app_session_v1(p_session_token);
  if not found then
    raise exception 'Product session is invalid or expired' using errcode = '28000';
  end if;
  if v_profile.role <> 'admin' then
    raise exception 'product_map_assignment_not_allowed' using errcode = '42501';
  end if;
  if length(coalesce(p_map_element_id, '')) > 200 then
    raise exception 'invalid_product_input' using errcode = '22023';
  end if;

  update public.products
  set map_element_id = nullif(btrim(p_map_element_id), '')
  where id = p_product_id
    and location_id = v_profile.location_id;
  if not found then
    raise exception 'product_not_found' using errcode = 'P0002';
  end if;
  return true;
end;
$function$;

revoke all on function public.product_map_assignment_v1(text, uuid, text)
  from public, authenticated;
grant execute on function public.product_map_assignment_v1(text, uuid, text)
  to anon, service_role, postgres;

commit;
