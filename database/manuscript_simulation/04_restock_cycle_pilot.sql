-- REVIEW ONLY. Additive read RPC; no inventory/history mutation.
-- Returns, per product in the admin session's location, the dates of the last 3
-- stock-in restocks within the past 180 days. The forecasting backend uses these
-- to estimate a restock cycle (capped at the 28-day forecast horizon) for the
-- Store Restock Priorities gate. See forecasting_backend/RESTOCK_CYCLE_GATE.md.
-- All application relations/functions are qualified; no writable schema is searched.
-- CREATE intentionally fails if already installed: review rather than silently replace.
BEGIN;
CREATE FUNCTION public.forecast_restock_cycles_v1(p_session_token text)
RETURNS TABLE (product_id uuid, restock_dates timestamptz[])
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS $$
DECLARE actor record;
BEGIN
 SELECT * INTO actor FROM private.require_app_session_v1(p_session_token);
 IF NOT FOUND OR actor.role IS DISTINCT FROM 'admin' OR actor.location_id IS NULL THEN
  RAISE EXCEPTION 'Admin session required' USING ERRCODE='42501';
 END IF;
 RETURN QUERY
 SELECT r.product_id::uuid,
        pg_catalog.array_agg(r.created_at::timestamptz ORDER BY r.created_at DESC, r.id DESC)
 FROM (
  SELECT t.product_id, t.created_at, t.id,
         pg_catalog.row_number() OVER (
          PARTITION BY t.product_id ORDER BY t.created_at DESC, t.id DESC
         ) AS rn
  FROM public.transaction_history t
  WHERE t.location_id = actor.location_id
   AND t.product_id IS NOT NULL
   AND t.transaction_type = 'stock_in'
   AND t.quantity_change > 0
   AND t.created_at >= (date '2025-08-14'::timestamp AT TIME ZONE 'Asia/Manila') - interval '180 days'
   AND t.created_at < (date '2025-08-14'::timestamp AT TIME ZONE 'Asia/Manila')
 ) r
 WHERE r.rn <= 3
 GROUP BY r.product_id
 ORDER BY r.product_id;
END; $$;
ALTER FUNCTION public.forecast_restock_cycles_v1(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.forecast_restock_cycles_v1(text) FROM PUBLIC,anon,authenticated;
-- App sessions are independently checked inside the RPC, matching existing opaque-session RPCs.
GRANT EXECUTE ON FUNCTION public.forecast_restock_cycles_v1(text) TO anon,service_role;
COMMIT;
