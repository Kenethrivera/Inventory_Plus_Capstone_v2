-- Simulation-only read. Reuse the same per-day coverage and provenance checks
-- as Forecast Accuracy, including verified days with no completed orders.
CREATE OR REPLACE FUNCTION public.forecast_simulation_monitoring_sales_v1(
  p_session_token text,
  p_location_id uuid,
  p_product_ids uuid[],
  p_start date,
  p_end date
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO pg_catalog
AS $function$
DECLARE
  v_profile record;
  v_product_id uuid;
  v_sales jsonb;
  v_items jsonb := '[]'::jsonb;
BEGIN
  IF p_location_id IS DISTINCT FROM '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid
     OR p_start IS DISTINCT FROM DATE '2025-08-14'
     OR p_end IS DISTINCT FROM DATE '2025-09-11'
     OR p_product_ids IS NULL
     OR cardinality(p_product_ids) NOT BETWEEN 1 AND 50
     OR array_position(p_product_ids, NULL) IS NOT NULL
     OR (SELECT count(DISTINCT id) FROM unnest(p_product_ids) AS requested(id)) <> cardinality(p_product_ids)
  THEN
    RAISE EXCEPTION 'Invalid simulation monitoring scope' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_profile FROM private.require_app_session_v1(p_session_token);
  IF NOT FOUND OR v_profile.role IS DISTINCT FROM 'admin'
     OR v_profile.location_id IS DISTINCT FROM p_location_id
  THEN
    RAISE EXCEPTION 'Admin session required for simulation monitoring' USING ERRCODE = '42501';
  END IF;
  IF (SELECT count(*) FROM public.products p
      WHERE p.location_id = p_location_id AND p.is_active IS TRUE
        AND p.id = ANY(p_product_ids)) <> cardinality(p_product_ids)
  THEN
    RAISE EXCEPTION 'Monitoring product outside authorized active catalog' USING ERRCODE = '42501';
  END IF;

  FOR v_product_id IN SELECT id FROM unnest(p_product_ids) AS requested(id) ORDER BY id LOOP
    v_sales := public.historical_forecast_sales_days_v1(
      p_session_token, v_product_id, 'simulation', p_start, p_end);
    IF v_sales->>'classification' IS DISTINCT FROM 'simulation'
       OR v_sales#>>'{product,location_id}' IS DISTINCT FROM p_location_id::text
       OR v_sales#>>'{product,product_id}' IS DISTINCT FROM v_product_id::text
       OR jsonb_typeof(v_sales->'rows') IS DISTINCT FROM 'array'
       OR jsonb_array_length(v_sales->'rows') <> 28
    THEN
      RAISE EXCEPTION 'Invalid verified simulation sales response';
    END IF;
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'product_id', v_product_id,
      'unit', v_sales#>>'{product,unit}',
      'rows', v_sales->'rows'));
  END LOOP;

  RETURN jsonb_build_object(
    'classification', 'simulation',
    'start_date', p_start,
    'end_date_exclusive', p_end,
    'items', v_items);
END;
$function$;

REVOKE ALL ON FUNCTION public.forecast_simulation_monitoring_sales_v1(text,uuid,uuid[],date,date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.forecast_simulation_monitoring_sales_v1(text,uuid,uuid[],date,date) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION public.forecast_simulation_monitoring_sales_v1(text,uuid,uuid[],date,date) TO service_role;
