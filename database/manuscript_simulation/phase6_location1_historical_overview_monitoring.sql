-- Keep Location 1 Overview monitoring on the completed frozen period while restock reads the current cycle.
CREATE OR REPLACE FUNCTION public.forecast_monitoring_cycle_page_v1(p_location_id uuid, p_product_ids uuid[], p_model_key text, p_as_of_business_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_today date := coalesce(
    p_as_of_business_date,
    (current_timestamp AT TIME ZONE 'Asia/Manila')::date
  );
  v_items jsonb;
  v_limit_exceeded boolean;
BEGIN
  IF p_location_id IS NULL
     OR p_product_ids IS NULL
     OR cardinality(p_product_ids) NOT BETWEEN 1 AND 50
     OR array_position(p_product_ids, NULL) IS NOT NULL
     OR p_model_key IS NULL
     OR p_model_key NOT IN ('mean28', 'lightgbm', 'blend', 'seasonal_experimental')
  THEN
    RAISE EXCEPTION 'Invalid monitoring forecast scope' USING ERRCODE = '22023';
  END IF;

  WITH RECURSIVE
  requested_products AS (
    SELECT DISTINCT unnest(p_product_ids) AS product_id
  ),
  cycles AS (
    -- Earliest successfully saved and structurally complete 28-day run for each
    -- product. Ties are broken by save time and immutable result UUID.
    (
      SELECT DISTINCT ON (r.product_id)
        r.product_id,
        r.id AS result_id,
        r.forecast_start_date,
        r.forecast_end_date,
        r.created_at,
        1::integer AS cycle_number
      FROM private.forecast_execution_results AS r
      JOIN requested_products AS p ON p.product_id = r.product_id
      WHERE r.location_id = p_location_id
        AND r.requested_model_key = p_model_key
        AND r.horizon_days = 28
        AND r.forecast_start_date <= v_today
        AND (p_location_id IS DISTINCT FROM '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid OR v_today IS DISTINCT FROM DATE '2025-09-11' OR r.forecast_start_date < DATE '2025-09-11')
        AND r.output_bundle #>> '{outputs,requested_forecasts,status}' = 'available'
        AND jsonb_typeof(r.output_bundle #> '{outputs,requested_forecasts,series,0,points}') = 'array'
        AND jsonb_array_length(CASE
              WHEN jsonb_typeof(r.output_bundle #> '{outputs,requested_forecasts,series,0,points}') = 'array'
              THEN r.output_bundle #> '{outputs,requested_forecasts,series,0,points}'
              ELSE '[]'::jsonb END) = 28
      ORDER BY r.product_id, r.forecast_start_date ASC,
               CASE WHEN p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND v_today = DATE '2025-09-11' THEN r.created_at END DESC, r.created_at ASC, r.id ASC
    )
    UNION ALL
    -- Select the first eligible run strictly after the previous cycle's end.
    -- All overlapping daily forecasts remain saved but cannot reset the cycle.
    SELECT c.product_id, nxt.result_id, nxt.forecast_start_date,
           nxt.forecast_end_date, nxt.created_at, c.cycle_number + 1
    FROM cycles AS c
    JOIN LATERAL (
      SELECT r.id AS result_id, r.forecast_start_date,
             r.forecast_end_date, r.created_at
      FROM private.forecast_execution_results AS r
      WHERE r.location_id = p_location_id
        AND r.product_id = c.product_id
        AND r.requested_model_key = p_model_key
        AND r.horizon_days = 28
        AND r.forecast_start_date > c.forecast_end_date
        AND r.forecast_start_date <= v_today
        AND (p_location_id IS DISTINCT FROM '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid OR v_today IS DISTINCT FROM DATE '2025-09-11' OR r.forecast_start_date < DATE '2025-09-11')
        AND r.output_bundle #>> '{outputs,requested_forecasts,status}' = 'available'
        AND jsonb_typeof(r.output_bundle #> '{outputs,requested_forecasts,series,0,points}') = 'array'
        AND jsonb_array_length(CASE
              WHEN jsonb_typeof(r.output_bundle #> '{outputs,requested_forecasts,series,0,points}') = 'array'
              THEN r.output_bundle #> '{outputs,requested_forecasts,series,0,points}'
              ELSE '[]'::jsonb END) = 28
      ORDER BY r.forecast_start_date ASC, CASE WHEN p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND v_today = DATE '2025-09-11' THEN r.created_at END DESC, r.created_at ASC, r.id ASC
      LIMIT 1
    ) AS nxt ON true
    WHERE c.cycle_number < 2000
  ),
  selected AS (
    SELECT DISTINCT ON (product_id) *
    FROM cycles
    ORDER BY product_id, cycle_number DESC
  ),
  final AS (
    SELECT s.*, r.job_id, r.requested_model_key, r.requested_model_version,
           r.inventory_unit, r.source_data_as_of,
           r.requested_implementation_digest, r.output_bundle,
           EXISTS (
             SELECT 1
             FROM private.forecast_execution_results AS later
             WHERE s.cycle_number >= 2000
               AND later.location_id = p_location_id
               AND later.product_id = s.product_id
               AND later.requested_model_key = p_model_key
               AND later.horizon_days = 28
               AND later.forecast_start_date > s.forecast_end_date
               AND later.forecast_start_date <= v_today
               AND later.output_bundle #>> '{outputs,requested_forecasts,status}' = 'available'
               AND jsonb_typeof(later.output_bundle #> '{outputs,requested_forecasts,series,0,points}') = 'array'
               AND jsonb_array_length(CASE
                 WHEN jsonb_typeof(later.output_bundle #> '{outputs,requested_forecasts,series,0,points}') = 'array'
                 THEN later.output_bundle #> '{outputs,requested_forecasts,series,0,points}'
                 ELSE '[]'::jsonb END) = 28
           ) AS has_later_cycle
    FROM selected AS s
    JOIN private.forecast_execution_results AS r ON r.id = s.result_id
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'product_id', f.product_id,
           'result_id', f.result_id,
           'job_id', f.job_id,
           'model_key', f.requested_model_key,
           'effective_model_key', f.output_bundle #>> '{outputs,requested_forecasts,series,0,points,0,metadata,model_name}',
           'fallback_reason', f.output_bundle #>> '{outputs,requested_forecasts,fallback_reason}',
           'model_version', f.requested_model_version,
           'forecast_start_date', f.forecast_start_date,
           'forecast_end_date', f.forecast_end_date,
           'inventory_unit', f.inventory_unit,
           'saved_at', f.created_at,
           'source_data_as_of', f.source_data_as_of,
           'implementation_digest', f.requested_implementation_digest,
           'cycle_number', f.cycle_number,
           'cycle_status', CASE WHEN v_today > f.forecast_end_date
                               THEN 'completed' ELSE 'in_progress' END,
           'day_of_cycle', least(greatest(v_today - f.forecast_start_date + 1, 0), 28),
           'days_remaining', greatest(f.forecast_end_date - v_today, 0),
           'points', coalesce((
             SELECT jsonb_agg(jsonb_build_object(
               'date', point.value->>'date',
               'quantity', point.value->>'quantity',
               'unit', point.value->>'unit'
             ) ORDER BY point.ordinality)
             FROM jsonb_array_elements(
               f.output_bundle #> '{outputs,requested_forecasts,series,0,points}'
             ) WITH ORDINALITY AS point(value, ordinality)
           ), '[]'::jsonb),
           'data_quality_warnings', coalesce(
             f.output_bundle #> '{outputs,requested_forecasts,series,0,points,0,metadata,data_quality,warnings}',
             '[]'::jsonb)
         ) ORDER BY f.product_id), '[]'::jsonb),
         coalesce(bool_or(f.cycle_number >= 2000 AND f.has_later_cycle), false)
  INTO v_items, v_limit_exceeded
  FROM final AS f;

  -- Never silently choose the wrong baseline if a hypothetical huge history
  -- exceeds the recursion safety cap.
  IF v_limit_exceeded THEN
    RAISE EXCEPTION 'Monitoring cycle history limit exceeded' USING ERRCODE = '54000';
  END IF;

  RETURN jsonb_build_object(
    'as_of_business_date', v_today,
    'model_key', p_model_key,
    'items', v_items
  );
END;
$function$;
