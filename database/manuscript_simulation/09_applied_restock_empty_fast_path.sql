-- Simulation-only fast path. Keep the Admin session check and the original
-- approval-linked applied-restock query. Synthetic supplier deliveries have
-- no approval requests and therefore are not applied recommendations.
DO $phase_e_restock$
DECLARE
  f text;
BEGIN
  IF (SELECT count(*) FROM public.products
      WHERE location_id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid) <> 100 THEN
    RAISE EXCEPTION 'Stage 6A simulation identity not verified';
  END IF;
  SELECT pg_get_functiondef(p.oid) INTO f
    FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
   WHERE ns.nspname='public' AND p.proname='forecast_applied_restocks_v1';
  IF f IS NULL OR position('RETURN QUERY' IN f)=0 OR
     position('private.require_app_session_v1(p_session_token)' IN f)=0 THEN
    RAISE EXCEPTION 'Unexpected applied-restock RPC definition';
  END IF;
  f := replace(f,'RETURN QUERY',
    'IF actor.location_id = ''5720f8c6-63e4-4422-924c-f12e096dcebb''::uuid AND NOT EXISTS (' ||
    'SELECT 1 FROM public.approval_requests ar WHERE ar.location_id=actor.location_id ' ||
    'AND ar.product_id=p_product_id AND ar.status=''approved'' AND ar.request_type=''restock'' ' ||
    'AND ar.transaction_id IS NOT NULL) THEN RETURN; END IF;' || chr(10) ||
    ' RETURN QUERY');
  EXECUTE f;
END $phase_e_restock$;
