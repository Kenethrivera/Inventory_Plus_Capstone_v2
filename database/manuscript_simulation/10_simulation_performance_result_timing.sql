-- Existing Stage 6A worker results can be persisted milliseconds after their
-- job completion record. Both are real execution timestamps. Treat persistence
-- as publication for this simulation only; preserve production rules.
DO $phase_e_result_timing$
DECLARE f text;
BEGIN
  IF (SELECT count(*) FROM private.forecast_execution_results
      WHERE location_id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid
        AND requested_model_key='lightgbm'
        AND as_of_business_date=DATE '2025-08-14') < 100 THEN
    RAISE EXCEPTION 'Stage 6A frozen LightGBM results not verified';
  END IF;
  SELECT pg_get_functiondef(p.oid) INTO f
    FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
   WHERE ns.nspname='public' AND p.proname='forecast_performance_runs_v2';
  IF f IS NULL OR position('AND j.completed_at>=r.created_at' IN f)=0
     OR position('''published_at'',r.completed_at' IN f)=0 THEN
    RAISE EXCEPTION 'Unexpected live performance definition';
  END IF;
  f := replace(f,'AND j.completed_at>=r.created_at',
    'AND (j.completed_at>=r.created_at OR (p_classification=''simulation'' AND v_profile.location_id=''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid))');
  f := replace(f,'''published_at'',r.completed_at',
    '''published_at'',(CASE WHEN p_classification=''simulation'' AND v_profile.location_id=''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid THEN greatest(r.completed_at,r.created_at) ELSE r.completed_at END)');
  EXECUTE f;
END $phase_e_result_timing$;
