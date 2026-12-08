-- Simulation-only maintenance date gate; original authorization remains.
BEGIN;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong simulation database'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.forecast_maintenance_demand_v1(p_location_id uuid, p_business_date date, p_offset integer DEFAULT 0, p_limit integer DEFAULT 1000)
 RETURNS TABLE(business_date date, location_id uuid, product_id uuid, sku text, product_name text, unit text, quantity numeric, completed_order_count bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'private', 'pg_temp'
AS $function$
DECLARE
    v_tz constant text := 'Asia/Manila';
    v_start timestamptz;
    v_end timestamptz;
    v_order record;
    v_item jsonb;
    v_product_id_text text;
    v_quantity_text text;
BEGIN
    IF p_offset IS NULL OR p_offset < 0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 1000 THEN
        RAISE EXCEPTION 'Invalid demand page bounds' USING ERRCODE = '22023';
    END IF;
    PERFORM private.forecast_maintenance_scope_v1(p_location_id);
    IF p_business_date NOT IN (date '2025-08-13',date '2025-10-08',date '2025-12-03') THEN
        RAISE EXCEPTION 'Maintenance requires the current business date' USING ERRCODE = '22023';
    END IF;
    v_start := ((p_business_date - 365)::timestamp AT TIME ZONE v_tz);
    v_end := (p_business_date::timestamp AT TIME ZONE v_tz);

    -- Keep the existing demand extractor's fail-closed validation semantics.
    IF p_offset = 0 THEN
        FOR v_order IN
            SELECT h.order_id, h.items
              FROM public.order_history AS h
             WHERE h.location_id = p_location_id
               AND lower(trim(h.status)) = 'completed'
               AND h.completed_at >= v_start AND h.completed_at < v_end
               AND h.returned_at IS NULL
        LOOP
            IF jsonb_typeof(v_order.items) IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'Completed demand order has invalid item data' USING ERRCODE = '22000';
            END IF;
            IF jsonb_array_length(v_order.items) = 0 THEN
                RAISE EXCEPTION 'Completed demand order has invalid item data' USING ERRCODE = '22000';
            END IF;
            FOR v_item IN SELECT value FROM jsonb_array_elements(v_order.items)
            LOOP
                v_product_id_text := coalesce(v_item->>'product_id', v_item->>'productId');
                v_quantity_text := v_item->>'quantity';
                IF v_product_id_text IS NULL OR v_quantity_text IS NULL
                   OR v_quantity_text !~ '^[0-9]+([.][0-9]+)?$'
                   OR v_quantity_text::numeric <= 0 THEN
                    RAISE EXCEPTION 'Completed demand order has an invalid item line' USING ERRCODE = '22000';
                END IF;
                BEGIN
                    PERFORM v_product_id_text::uuid;
                EXCEPTION WHEN invalid_text_representation THEN
                    RAISE EXCEPTION 'Completed demand order has an invalid product identifier' USING ERRCODE = '22000';
                END;
            END LOOP;
        END LOOP;
    END IF;

    RETURN QUERY
    WITH completed_orders AS (
        SELECT h.order_id, h.location_id, h.completed_at, h.items
          FROM public.order_history AS h
         WHERE h.location_id = p_location_id
           AND lower(trim(h.status)) = 'completed'
           AND h.completed_at >= v_start AND h.completed_at < v_end
           AND h.returned_at IS NULL
    ), expanded AS (
        SELECT o.order_id, o.location_id,
               (o.completed_at AT TIME ZONE v_tz)::date AS business_date,
               coalesce(i.value->>'product_id', i.value->>'productId')::uuid AS product_id,
               coalesce(nullif(trim(i.value->>'product_name'), ''),
                        nullif(trim(i.value->>'productName'), ''), 'Unknown product') AS product_name,
               coalesce(nullif(trim(i.value->>'unit'), ''), 'pcs') AS unit,
               (i.value->>'quantity')::numeric AS quantity
          FROM completed_orders AS o
          CROSS JOIN LATERAL jsonb_array_elements(o.items) AS i(value)
    )
    SELECT e.business_date, e.location_id, e.product_id, p.sku,
           max(e.product_name)::text, e.unit, sum(e.quantity),
           count(DISTINCT e.order_id)
      FROM expanded AS e
      LEFT JOIN public.products AS p
        ON p.id = e.product_id AND p.location_id = e.location_id
     GROUP BY e.business_date, e.location_id, e.product_id, p.sku, e.unit
     ORDER BY e.business_date, e.product_id
     LIMIT p_limit OFFSET p_offset;
END;
$function$;
CREATE OR REPLACE FUNCTION public.forecast_maintenance_lightgbm_page_v1(p_location_id uuid, p_business_date date, p_config_digest text, p_implementation_digest text, p_after uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE v_result jsonb;
BEGIN
  PERFORM private.forecast_maintenance_scope_v1(p_location_id);
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 25
     OR p_business_date NOT IN (date '2025-08-13',date '2025-10-08',date '2025-12-03')
     OR p_config_digest IS NULL OR p_config_digest !~ '^[0-9a-f]{64}$'
     OR p_implementation_digest IS NULL OR p_implementation_digest !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid LightGBM maintenance page' USING ERRCODE='22023';
  END IF;
  WITH scoped AS MATERIALIZED (
    SELECT p.id, p.location_id, p.product_name, p.sku, p.unit, p.created_at,
           coalesce(r.sales_revision,0) sales_revision,
           coalesce(r.product_revision,0) product_revision,
           CASE WHEN nullif(btrim(p.unit),'') IS NULL THEN 'excluded'
                WHEN j.id IS NULL THEN CASE WHEN EXISTS (
                  SELECT 1 FROM private.forecast_jobs old
                  WHERE old.location_id=p.location_id AND old.product_id=p.id
                    AND old.requested_model_key='lightgbm'
                ) THEN 'stale' ELSE 'missing' END
                WHEN j.status='succeeded' THEN 'current'
                WHEN j.status='queued' AND j.attempt_count>0 THEN 'retry_pending'
                ELSE j.status END state,
           j.safe_error_code
    FROM public.products p
    LEFT JOIN private.forecast_input_revisions r
      ON r.location_id=p.location_id AND r.product_id=p.id
    LEFT JOIN LATERAL (
      SELECT q.* FROM private.forecast_jobs q
      WHERE q.location_id=p.location_id AND q.product_id=p.id
        AND q.requested_model_key='lightgbm' AND q.requested_model_version='1'
        AND q.requested_model_config_digest=p_config_digest
        AND q.requested_implementation_digest=p_implementation_digest
        AND q.horizon_days=28 AND q.history_window_days=365
        AND q.as_of_business_date=p_business_date
        AND q.sales_revision=coalesce(r.sales_revision,0)
        AND q.product_revision=coalesce(r.product_revision,0)
      ORDER BY q.created_at DESC,q.id DESC LIMIT 1
    ) j ON true
    WHERE p.location_id=p_location_id AND p.is_active IS TRUE
  ), page AS (
    SELECT * FROM scoped WHERE p_after IS NULL OR id>p_after
    ORDER BY id LIMIT p_limit
  ), counts AS (
    SELECT state,count(*) n FROM scoped GROUP BY state
  )
  SELECT jsonb_build_object(
    'items',coalesce((SELECT jsonb_agg(to_jsonb(page) ORDER BY id) FROM page),'[]'::jsonb),
    'coverage',coalesce((SELECT jsonb_object_agg(state,n) FROM counts),'{}'::jsonb),
    'revision_fingerprint',(SELECT md5(coalesce(string_agg(
      id::text||':'||sales_revision::text||':'||product_revision::text,
      ',' ORDER BY id),'')) FROM scoped),
    'active_products',(SELECT count(*) FROM scoped)
  ) INTO v_result;
  RETURN v_result;
END $function$;
CREATE OR REPLACE FUNCTION public.forecast_maintenance_page_v1(p_location_id uuid, p_business_date date, p_config_digest text, p_implementation_digest text, p_after uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE v_result jsonb;
BEGIN
 PERFORM private.forecast_maintenance_scope_v1(p_location_id);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 25
 OR p_business_date NOT IN (date '2025-08-13',date '2025-10-08',date '2025-12-03')
 OR p_config_digest IS NULL OR p_config_digest !~ '^[0-9a-f]{64}$'
 OR p_implementation_digest IS NULL OR p_implementation_digest !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Invalid maintenance page' USING ERRCODE='22023';
 END IF;
 WITH scoped AS MATERIALIZED (
 SELECT p.id, p.location_id, p.product_name, p.sku, p.unit, p.created_at,
 coalesce(r.sales_revision,0) sales_revision, coalesce(r.product_revision,0) product_revision,
 CASE WHEN nullif(btrim(p.unit),'') IS NULL THEN 'excluded'
 WHEN j.id IS NULL THEN CASE WHEN EXISTS (
  SELECT 1 FROM private.forecast_jobs old WHERE old.location_id=p.location_id AND old.product_id=p.id
   AND old.requested_model_key='blend') THEN 'stale' ELSE 'missing' END
 WHEN j.status='succeeded' THEN 'current'
 WHEN j.status='queued' AND j.attempt_count>0 THEN 'retry_pending'
 ELSE j.status END state, j.safe_error_code
 FROM public.products p
 LEFT JOIN private.forecast_input_revisions r ON r.location_id=p.location_id AND r.product_id=p.id
 LEFT JOIN LATERAL (
 SELECT q.* FROM private.forecast_jobs q WHERE q.location_id=p.location_id AND q.product_id=p.id
 AND q.requested_model_key='blend' AND q.requested_model_version='1'
 AND q.requested_model_config_digest=p_config_digest AND q.requested_implementation_digest=p_implementation_digest
 AND q.horizon_days=28 AND q.history_window_days=365 AND q.as_of_business_date=p_business_date
 AND q.sales_revision=coalesce(r.sales_revision,0) AND q.product_revision=coalesce(r.product_revision,0)
 ORDER BY q.created_at DESC,q.id DESC LIMIT 1
 ) j ON true
 WHERE p.location_id=p_location_id AND p.is_active IS TRUE
 ), page AS (SELECT * FROM scoped WHERE p_after IS NULL OR id>p_after ORDER BY id LIMIT p_limit),
 counts AS (SELECT state,count(*) n FROM scoped GROUP BY state)
 SELECT jsonb_build_object('items',coalesce((SELECT jsonb_agg(to_jsonb(page) ORDER BY id) FROM page),'[]'::jsonb),
 'coverage',coalesce((SELECT jsonb_object_agg(state,n) FROM counts),'{}'::jsonb),
 'revision_fingerprint',(SELECT md5(coalesce(string_agg(id::text||':'||sales_revision::text||':'||product_revision::text,',' ORDER BY id),'')) FROM scoped),
 'active_products',(SELECT count(*) FROM scoped)) INTO v_result;
 RETURN v_result;
END $function$;
COMMIT;
