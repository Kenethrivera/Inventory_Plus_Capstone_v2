-- Simulation-only extended maintenance read; original RPC remains unchanged.
BEGIN;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong simulation database'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.forecast_simulation_maintenance_demand_v1(p_location_id uuid, p_business_date date, p_history_days integer, p_offset integer DEFAULT 0, p_limit integer DEFAULT 1000)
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
    IF p_business_date NOT IN (date '2025-08-14',date '2025-10-09',date '2025-12-04') THEN
        RAISE EXCEPTION 'Maintenance requires the current business date' USING ERRCODE = '22023';
    END IF;
    IF p_history_days NOT IN (365,1095) THEN RAISE EXCEPTION 'Invalid simulation history window' USING ERRCODE='22023'; END IF;
    v_start := ((p_business_date - p_history_days)::timestamp AT TIME ZONE v_tz);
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
REVOKE ALL ON FUNCTION public.forecast_simulation_maintenance_demand_v1(uuid,date,integer,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.forecast_simulation_maintenance_demand_v1(uuid,date,integer,integer,integer) TO service_role;
COMMIT;
