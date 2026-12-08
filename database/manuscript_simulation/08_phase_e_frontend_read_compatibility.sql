-- Apply only to the isolated Stage 6A simulation database.
-- Read-path compatibility: historical coverage clock, bounded full training scan,
-- monitored result selection, and indexed applied-restock lookup.
DO $phase_e$
DECLARE
  loc constant uuid := '5720f8c6-63e4-4422-924c-f12e096dcebb';
  f text;
  n text;
  old_date text := '(CURRENT_TIMESTAMP AT TIME ZONE ''Asia/Manila'')::date';
  new_date text := '(CASE WHEN p_location_id = ''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid THEN DATE ''2025-08-14'' ELSE (CURRENT_TIMESTAMP AT TIME ZONE ''Asia/Manila'')::date END)';
BEGIN
  IF (SELECT count(*) FROM public.products WHERE location_id=loc AND is_active) <> 100
     OR (SELECT count(*) FROM private.forecast_execution_results
         WHERE location_id=loc AND as_of_business_date=DATE '2025-08-14') < 400 THEN
    RAISE EXCEPTION 'Stage 6A simulation identity or frozen forecasts not verified';
  END IF;

  FOREACH n IN ARRAY ARRAY['forecast_history_coverage_v2','forecast_history_breakdown_page_v1'] LOOP
    SELECT pg_get_functiondef(p.oid) INTO f
      FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
     WHERE ns.nspname='public' AND p.proname=n;
    IF f IS NULL OR position(old_date IN f)=0 OR position('LIMIT 5001' IN f)=0
       OR position('LIMIT 5000' IN f)=0 OR position('count(*)<=5000' IN f)=0 THEN
      RAISE EXCEPTION 'Unexpected live coverage definition: %',n;
    END IF;
    f := replace(f,old_date,new_date);
    f := replace(f,'LIMIT 5001','LIMIT (CASE WHEN p_location_id = loc THEN 40001 ELSE 5001 END)');
    f := replace(f,'LIMIT 5000','LIMIT (CASE WHEN p_location_id = loc THEN 40000 ELSE 5000 END)');
    f := replace(f,'count(*)<=5000','count(*) <= (CASE WHEN p_location_id = loc THEN 40000 ELSE 5000 END)');
    f := replace(f,'''order_limit'',5000','''order_limit'',(CASE WHEN p_location_id = loc THEN 40000 ELSE 5000 END)');
    -- Dynamic function text must contain literal UUID, not this DO block's local variable.
    f := replace(f,'p_location_id = loc','p_location_id = ''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid');
    EXECUTE f;
  END LOOP;

  SELECT pg_get_functiondef(p.oid) INTO f
    FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
   WHERE ns.nspname='public' AND p.proname='forecast_performance_runs_v2';
  IF f IS NULL OR position('AND (j.completed_at AT TIME ZONE ''Asia/Manila'')::date=r.forecast_start_date' IN f)=0
     OR position('ORDER BY r.forecast_start_date,r.requested_model_key,j.completed_at,r.id' IN f)=0
     OR position('-- First successfully published result' IN f)=0 THEN
    RAISE EXCEPTION 'Unexpected live forecast performance definition';
  END IF;
  f := replace(f,'-- First successfully published result',
    'IF p_classification=''simulation'' AND v_profile.location_id=''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid THEN v_today := DATE ''2025-08-14''; END IF;' || chr(10) ||
    ' -- First successfully published result');
  f := replace(f,
    'AND (j.completed_at AT TIME ZONE ''Asia/Manila'')::date=r.forecast_start_date',
    'AND ((p_classification=''simulation'' AND v_profile.location_id=''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid) OR (j.completed_at AT TIME ZONE ''Asia/Manila'')::date=r.forecast_start_date)');
  f := replace(f,
    'ORDER BY r.forecast_start_date,r.requested_model_key,j.completed_at,r.id',
    'ORDER BY r.forecast_start_date,r.requested_model_key,' ||
    ' CASE WHEN p_classification=''simulation'' AND v_profile.location_id=''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid THEN j.completed_at END DESC NULLS LAST,' ||
    ' CASE WHEN p_classification<>''simulation'' OR v_profile.location_id<>''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid THEN j.completed_at END ASC NULLS LAST,' ||
    ' r.id DESC');
  EXECUTE f;
END $phase_e$;

CREATE INDEX IF NOT EXISTS transaction_history_simulation_stock_in_lookup_idx
  ON public.transaction_history(location_id,product_id,created_at DESC,id DESC)
  WHERE transaction_type='stock_in' AND quantity_change>0;

-- Historical supplier deliveries have no approval evidence. The existing
-- applied-restock RPC must return an empty set, never fabricate approvals.
