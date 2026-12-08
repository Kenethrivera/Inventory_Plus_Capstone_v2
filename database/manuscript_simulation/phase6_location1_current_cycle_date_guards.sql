-- Simulation-only September 11 current forecast cycle. All existing origin dates and location scope checks remain.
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
    IF (p_business_date NOT IN (date '2025-08-14',date '2025-10-09',date '2025-12-04') AND NOT (p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND p_business_date = date '2025-09-11')) THEN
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
     OR (p_business_date NOT IN (date '2025-08-14',date '2025-10-09',date '2025-12-04') AND NOT (p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND p_business_date = date '2025-09-11'))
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
 OR (p_business_date NOT IN (date '2025-08-14',date '2025-10-09',date '2025-12-04') AND NOT (p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND p_business_date = date '2025-09-11'))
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
    IF (p_business_date NOT IN (date '2025-08-14',date '2025-10-09',date '2025-12-04') AND NOT (p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND p_business_date = date '2025-09-11')) THEN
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

CREATE OR REPLACE FUNCTION public.forecast_verified_runtime_input_v1(p_mode text, p_location_id uuid, p_product_id uuid, p_business_date date, p_history_days integer, p_session_token text DEFAULT NULL::text, p_job_id uuid DEFAULT NULL::uuid, p_lease_token uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_profile record; v_job private.forecast_jobs%rowtype;
 v_product record; v_start date; v_knowledge timestamptz:=clock_timestamp(); v_snapshot jsonb;
begin
 -- This rollout is restricted to the existing isolated maintenance location.
 perform private.forecast_maintenance_scope_v1(p_location_id);
 if (p_business_date not in (date '2025-08-14', date '2025-10-09', date '2025-12-04') AND NOT (p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND p_business_date = date '2025-09-11'))
 or p_history_days is null or p_history_days not in (365,1095) then
 raise exception 'Invalid runtime input window' using errcode='22023'; end if;
 if p_mode='interactive' then
  if p_session_token is null or p_job_id is not null or p_lease_token is not null then raise exception 'Invalid interactive authorization' using errcode='42501'; end if;
  select * into v_profile from private.require_app_session_v1(p_session_token);
  if not found or v_profile.role is distinct from 'admin' or v_profile.location_id is distinct from p_location_id then raise exception 'Forecast input access denied' using errcode='42501'; end if;
 elsif p_mode='worker' then
  if p_session_token is not null or p_job_id is null or p_lease_token is null then raise exception 'Invalid worker authorization' using errcode='42501'; end if;
  select * into v_job from private.forecast_jobs j where j.id=p_job_id and j.location_id=p_location_id and j.product_id=p_product_id
   and j.status='running' and j.lease_token=p_lease_token and j.lease_expires_at>v_knowledge
   and j.as_of_business_date=p_business_date and j.history_window_days=p_history_days;
  if not found then raise exception 'Forecast worker lease or scope invalid' using errcode='42501'; end if;
 elsif p_mode='maintenance' then
  if p_session_token is not null or p_job_id is not null or p_lease_token is not null then raise exception 'Invalid maintenance authorization' using errcode='42501'; end if;
 else raise exception 'Invalid forecast input mode' using errcode='42501';
 end if;
 select p.unit,p.created_at into v_product from public.products p where p.id=p_product_id and p.location_id=p_location_id and p.is_active is true;
 if not found or v_product.created_at is null or v_product.unit is null then raise exception 'Invalid forecast product scope' using errcode='22023'; end if;
 v_start:=greatest(p_business_date-p_history_days,(v_product.created_at at time zone 'Asia/Manila')::date + case when (v_product.created_at at time zone 'Asia/Manila')::time=time '00:00' then 0 else 1 end);
 if v_start>=p_business_date then raise exception 'No completed verified history window' using errcode='55000'; end if;
 v_snapshot:=private.forecast_verified_input_snapshot_v1(p_location_id,p_product_id,v_product.unit,'simulation',v_start,p_business_date,v_knowledge);
 if p_mode='worker' and ((v_snapshot->>'sales_revision')::bigint is distinct from v_job.sales_revision or (v_snapshot->>'product_revision')::bigint is distinct from v_job.product_revision) then
 raise exception 'Forecast worker input revisions superseded' using errcode='55000'; end if;
 return v_snapshot;
end $function$;
