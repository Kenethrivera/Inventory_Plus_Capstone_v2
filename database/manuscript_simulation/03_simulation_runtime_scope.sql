-- Manual simulation-only migration; generated from live pg_get_functiondef.
BEGIN;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong simulation database'; END IF; END $$;
CREATE OR REPLACE FUNCTION private.forecast_maintenance_scope_v1(p_location_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
BEGIN
 IF p_location_id NOT IN ('5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid,'e87bda87-9bb0-5ee5-829e-a5e4d3ae9102'::uuid) THEN
  RAISE EXCEPTION 'Maintenance location is not allowed' USING ERRCODE = '42501';
 END IF;
END $function$;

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
 if p_business_date not in (date '2025-08-13', date '2025-10-08', date '2025-12-03')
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

COMMIT;
