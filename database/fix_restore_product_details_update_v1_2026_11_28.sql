-- Restore product_details_update_v1, which v2 -> v3 -> v4 depend on.
-- Copied from stage_6b7_product_access_rpcs.sql (only this function, so the
-- other v1 functions in that file are not overwritten).

create or replace function public.product_details_update_v1(
  p_session_token text,
  p_product_id uuid,
  p_product_name text,
  p_sku text,
  p_product_price numeric,
  p_description text,
  p_manufacturer text,
  p_model text,
  p_product_size text,
  p_shelf_level text,
  p_bin_number text,
  p_image_url text,
  p_unit text,
  p_max_quantity numeric
) returns boolean
language plpgsql
volatile
security definer
set search_path = public, private, extensions, pg_temp
as $$
declare
  v_session record;
begin
  select * into v_session
  from private.require_app_session_v1(p_session_token);
  if not found then
    raise exception 'invalid_or_expired_session' using errcode = '28000';
  end if;
  if v_session.role <> 'admin' then
    raise exception 'admin_required' using errcode = '42501';
  end if;
  if p_product_id is null
     or nullif(trim(coalesce(p_product_name, '')), '') is null
     or nullif(trim(coalesce(p_sku, '')), '') is null
     or nullif(trim(coalesce(p_unit, '')), '') is null
     or p_product_price is null or p_product_price < 0
     or p_max_quantity is null or p_max_quantity < 0
     or length(p_product_name) > 300
     or length(p_sku) > 100
     or length(p_unit) > 50
     or length(coalesce(p_description, '')) > 4000
     or length(coalesce(p_image_url, '')) > 2048 then
    raise exception 'invalid_product_input' using errcode = '22023';
  end if;

  update public.products product_row
  set product_name = trim(p_product_name),
      sku = trim(p_sku),
      product_price = p_product_price,
      description = nullif(trim(coalesce(p_description, '')), ''),
      manufacturer = nullif(trim(coalesce(p_manufacturer, '')), ''),
      model = nullif(trim(coalesce(p_model, '')), ''),
      product_size = nullif(trim(coalesce(p_product_size, '')), ''),
      shelf_level = nullif(trim(coalesce(p_shelf_level, '')), ''),
      bin_number = nullif(trim(coalesce(p_bin_number, '')), ''),
      image_url = nullif(trim(coalesce(p_image_url, '')), ''),
      unit = trim(p_unit),
      max_quantity = p_max_quantity,
      updated_at = clock_timestamp()
  where product_row.id = p_product_id
    and product_row.location_id = v_session.location_id;

  if not found then
    raise exception 'product_not_found' using errcode = 'P0002';
  end if;
  return true;
end;
$$;

revoke all on function public.product_details_update_v1(text, uuid, text, text, numeric, text, text, text, text, text, text, text, text, numeric) from public, authenticated;
grant execute on function public.product_details_update_v1(text, uuid, text, text, numeric, text, text, text, text, text, text, text, text, numeric) to anon, service_role;

notify pgrst, 'reload schema';
