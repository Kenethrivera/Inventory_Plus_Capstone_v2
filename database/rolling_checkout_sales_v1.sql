-- Returns the last 7 days of checkout sales for the caller's store, used by
-- the Inventory Low / Critical stock thresholds.
-- transaction_history has row-level security with no policies, so the app's
-- direct read returned 0 rows without an error: every product showed
-- "0 sold in 7 days" and nothing could become Low or Critical.
-- This function checks the app session and only returns this store's
-- checkout rows inside the fixed 7-day window, which it works out itself.
begin;

create or replace function public.rolling_checkout_sales_v1 (
  p_session_token text
)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path to 'public', 'private', 'extensions', 'pg_temp'
  as $function$
declare
  v_profile record;
  v_now timestamptz := now();
  v_rows jsonb;
begin
  select * into v_profile
  from private.require_app_session_v1(p_session_token);
  if not found then
    raise exception 'Sales session is invalid or expired' using errcode = '28000';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
      'product_id', th.product_id,
      'quantity_change', th.quantity_change,
      'created_at', th.created_at,
      'operation_scope', th.operation_scope,
      'operation_id', th.operation_id
    ) order by th.created_at, th.id), '[]'::jsonb)
  into v_rows
  from public.transaction_history th
  where th.location_id = v_profile.location_id
    and th.transaction_type = 'checkout'
    and th.created_at > v_now - interval '7 days'
    and th.created_at <= v_now;

  return v_rows;
end;
$function$;

revoke all on function public.rolling_checkout_sales_v1(text)
  from public, authenticated;
grant execute on function public.rolling_checkout_sales_v1(text)
  to anon, service_role, postgres;

commit;
