-- Dedicated Location 1 sales-history classification. It does not use
-- forecast result freshness and cannot authorize an operational forecast.
CREATE OR REPLACE FUNCTION public.forecast_location1_history_rows_v1(
  p_location_id uuid, p_model_key text, p_unit text DEFAULT NULL,
  p_search text DEFAULT NULL, p_category text DEFAULT NULL,
  p_product_id uuid DEFAULT NULL, p_scope_search text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog','pg_temp'
AS $function$
DECLARE v_result jsonb;
BEGIN
  IF p_location_id IS DISTINCT FROM '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid
    OR p_model_key IS NULL OR p_model_key NOT IN ('mean28','lightgbm','blend','seasonal_experimental')
    OR length(p_unit)>50 OR length(p_search)>120 OR length(p_category)>120
    OR length(p_scope_search)>120 THEN
    RAISE EXCEPTION 'Invalid simulation history scope' USING ERRCODE='42501';
  END IF;
  WITH filtered AS MATERIALIZED (
    SELECT p.id,p.product_name,p.sku,p.unit,p.category
    FROM public.products p
    WHERE p.location_id=p_location_id AND p.is_active IS TRUE
      AND (p_product_id IS NULL OR p.id=p_product_id)
      AND (p_category IS NULL OR coalesce(nullif(btrim(p.category),''),'Uncategorized')=p_category)
      AND (p_unit IS NULL OR lower(btrim(p.unit))=lower(btrim(p_unit)))
      AND (p_scope_search IS NULL OR btrim(p_scope_search)='' OR
           p.product_name ILIKE ('%'||btrim(p_scope_search)||'%') OR
           p.sku ILIKE ('%'||btrim(p_scope_search)||'%'))
      AND (p_search IS NULL OR btrim(p_search)='' OR
           p.product_name ILIKE ('%'||btrim(p_search)||'%') OR
           p.sku ILIKE ('%'||btrim(p_search)||'%'))
  ), orders AS MATERIALIZED (
    SELECT h.order_id,h.items,h.completed_at FROM public.order_history h
    WHERE h.location_id=p_location_id AND lower(btrim(h.status))='completed'
      AND h.returned_at IS NULL
      AND h.completed_at>=(date '2024-09-11'::timestamp AT TIME ZONE 'Asia/Manila')
      AND h.completed_at<(date '2025-09-11'::timestamp AT TIME ZONE 'Asia/Manila')
    ORDER BY h.completed_at DESC,h.order_id LIMIT 40001
  ), bounded_orders AS MATERIALIZED (
    SELECT * FROM orders ORDER BY completed_at DESC,order_id LIMIT 40000
  ), lines AS MATERIALIZED (
    SELECT i.value,
      coalesce(i.value->>'product_id',i.value->>'productId') AS product_text,
      i.value->>'quantity' AS quantity_text,
      (jsonb_typeof(i.value->'unit') IS NULL OR jsonb_typeof(i.value->'unit') IN ('string','null')) AS unit_valid
    FROM bounded_orders h CROSS JOIN LATERAL jsonb_array_elements(
      CASE WHEN jsonb_typeof(h.items)='array' THEN
        CASE WHEN jsonb_array_length(h.items) BETWEEN 1 AND 100 THEN h.items ELSE '[]'::jsonb END
      ELSE '[]'::jsonb END) i(value)
  ), checked AS MATERIALIZED (
    SELECT CASE WHEN pg_input_is_valid(product_text,'uuid') THEN product_text::uuid END AS product_id,
      unit_valid,
      CASE WHEN length(quantity_text)<=64 AND quantity_text ~ '^[0-9]+([.][0-9]+)?$'
        THEN quantity_text::numeric>0 ELSE false END AS quantity_valid
    FROM lines
  ), quality AS (
    SELECT (SELECT count(*)<=40000 FROM orders)
      AND NOT EXISTS(SELECT 1 FROM bounded_orders h WHERE CASE WHEN jsonb_typeof(h.items)='array'
          THEN jsonb_array_length(h.items) NOT BETWEEN 1 AND 100 ELSE true END)
      AND NOT EXISTS(SELECT 1 FROM checked WHERE product_id IS NULL OR unit_valid IS NOT TRUE OR quantity_valid IS NOT TRUE)
      AND NOT EXISTS(SELECT 1 FROM public.order_history h WHERE h.location_id=p_location_id
        AND lower(btrim(h.status))='completed' AND h.returned_at IS NULL AND h.completed_at IS NULL)
      AS complete
  ), sales AS (
    SELECT DISTINCT product_id FROM checked WHERE product_id IS NOT NULL AND quantity_valid
  ), classified AS (
    SELECT p.id,p.product_name,p.sku,p.unit,
      CASE WHEN NOT q.complete THEN 'not_evaluated'
           WHEN s.product_id IS NULL THEN 'no_sales'
           ELSE coalesce(h.evidence->>'state','not_evaluated') END AS state,
      CASE WHEN NOT q.complete THEN 'sales_evidence_incomplete'
           WHEN s.product_id IS NULL THEN 'no_recorded_sales'
           ELSE coalesce(h.evidence->>'reason_code','historical_evidence_incomplete') END AS reason_code
    FROM filtered p CROSS JOIN quality q LEFT JOIN sales s ON s.product_id=p.id
    LEFT JOIN LATERAL (
      SELECT CASE WHEN q.complete AND s.product_id IS NOT NULL
        THEN private.forecast_location1_history_evidence_v1(p_location_id,p.id,p.unit,p_model_key)
      END AS evidence
    ) h ON true
  )
  SELECT jsonb_build_object(
    'available',true,'source','certified_simulation_sales_history',
    'business_date',date '2025-09-11',
    'history_start',date '2024-09-11','history_end_exclusive',date '2025-09-11',
    'sales_evidence_complete',(SELECT complete FROM quality),
    'orders_scanned',(SELECT count(*) FROM bounded_orders),
    'total',(SELECT count(*) FROM classified),
    'items',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'product_id',id,'product_name',product_name,'sku',sku,'unit',unit,
      'state',state,'reason_code',reason_code,
      'reason',CASE reason_code
        WHEN 'sales_evidence_incomplete' THEN 'Completed-sales records could not be verified for this scope.'
        WHEN 'no_recorded_sales' THEN 'No completed sales were recorded in the historical window; demand remains unknown.'
        WHEN 'limited_model_history' THEN 'Verified history does not yet meet the selected model’s established training threshold.'
        WHEN 'sufficient_effective_lightgbm_history' THEN 'Verified history supports the effective LightGBM fallback.'
        WHEN 'sufficient_verified_history' THEN 'Verified completed sales and history length support this classification.'
        ELSE 'Certified historical evidence is unavailable.' END
    ) ORDER BY lower(product_name),id) FROM classified),'[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.forecast_location1_history_rows_v1(uuid,text,text,text,text,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.forecast_location1_history_rows_v1(uuid,text,text,text,text,uuid,text) TO service_role;
