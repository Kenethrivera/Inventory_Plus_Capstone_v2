-- Simulation-only recommendation persistence for Location 1, September 11, 2025.
-- The production save RPC remains unchanged. Saved results, revisions, Admin
-- authorization, pending approval and current stock are rechecked at save time.
alter table public.forecast_recommendation_snapshots
  add column simulation_forecast_result_id uuid
  references private.forecast_execution_results(id);

CREATE OR REPLACE FUNCTION public.save_forecast_recommendation_snapshot_stage6a_v1(p_session_token text, p_request_id uuid, p_result_id uuid, p_product_id uuid, p_forecast_model text, p_forecast_version text, p_training_history_days integer, p_experimental_model boolean, p_forecast_generated_at timestamp with time zone, p_forecast_source_data_as_of timestamp with time zone, p_planning_horizon_days integer, p_forecast_period_start date, p_forecast_period_end date, p_predicted_demand numeric, p_available_inventory numeric, p_inventory_unit text, p_assumptions jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'extensions', 'pg_temp'
AS $function$
declare
  v_profile record;
  v_product public.products%rowtype;
  v_existing public.forecast_recommendation_snapshots%rowtype;
  v_snapshot public.forecast_recommendation_snapshots%rowtype;
  v_payload jsonb;
  v_payload_hash text;
  v_recommended numeric;
  v_now timestamptz := date '2025-09-11'::timestamp at time zone 'Asia/Manila';
  v_real_now timestamptz := clock_timestamp();
  v_result private.forecast_execution_results%rowtype;
  v_job private.forecast_jobs%rowtype;
  v_revisions private.forecast_input_revisions%rowtype;
begin
  select * into v_profile
  from private.require_app_session_v1(p_session_token);
  if not found then
    raise exception 'Recommendation session is invalid or expired';
  end if;
  if v_profile.role <> 'admin' then
    raise exception 'Only Admin accounts may save recommendation snapshots';
  end if;

  if v_profile.location_id is distinct from '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid then
    raise exception 'Simulation recommendation location is not authorized';
  end if;

  if p_request_id is null
      or p_result_id is null
      or p_product_id is null
      or lower(btrim(coalesce(p_forecast_model, ''))) <> 'lightgbm'
      or btrim(coalesce(p_forecast_version, '')) <> '1'
      or p_training_history_days is distinct from 365
      or p_experimental_model is distinct from false
      or p_planning_horizon_days is distinct from 28
      or p_forecast_period_start is null
      or p_forecast_period_end is null
      or p_forecast_period_end < p_forecast_period_start
      or p_forecast_period_end <>
        p_forecast_period_start + (p_planning_horizon_days - 1)
      or p_predicted_demand is null
      or p_predicted_demand < 0
      or p_predicted_demand::text in ('NaN', 'Infinity', '-Infinity')
      or p_available_inventory is null
      or p_available_inventory < 0
      or p_available_inventory::text in ('NaN', 'Infinity', '-Infinity')
      or length(btrim(coalesce(p_inventory_unit, ''))) = 0
      or p_forecast_generated_at is distinct from v_now
      or p_forecast_source_data_as_of is distinct from v_now
      or p_forecast_generated_at < v_now - interval '24 hours'
      or p_forecast_generated_at > v_now + interval '5 minutes'
      or p_forecast_source_data_as_of < v_now - interval '24 hours'
      or p_forecast_source_data_as_of > v_now + interval '5 minutes'
      or p_forecast_source_data_as_of <
        p_forecast_generated_at - interval '24 hours'
      or p_forecast_source_data_as_of >
        p_forecast_generated_at + interval '5 minutes'
      or p_forecast_period_start <>
        (p_forecast_generated_at at time zone 'Asia/Manila')::date
      or jsonb_typeof(coalesce(p_assumptions, '[]'::jsonb)) <> 'array' then
    raise exception 'forecast_recommendation_snapshot_invalid_or_unapproved';
  end if;

  v_payload := jsonb_build_object(
    'product_id', p_product_id,
    'forecast_result_id', p_result_id,
    'forecast_model', 'lightgbm',
    'forecast_version', '1',
    'training_history_days', 365,
    'experimental_model', false,
    'forecast_generated_at', p_forecast_generated_at,
    'forecast_source_data_as_of', p_forecast_source_data_as_of,
    'planning_horizon_days', 28,
    'forecast_period_start', p_forecast_period_start,
    'forecast_period_end', p_forecast_period_end,
    'predicted_demand', trim_scale(p_predicted_demand),
    'available_inventory', trim_scale(p_available_inventory),
    'inventory_unit', lower(btrim(p_inventory_unit)),
    'assumptions', coalesce(p_assumptions, '[]'::jsonb)
  );
  v_payload_hash := encode(
    extensions.digest(convert_to(v_payload::text, 'UTF8'), 'sha256'),
    'hex'
  );

  -- Serialize the idempotency key before reading or inserting.
  perform pg_advisory_xact_lock(
    hashtextextended(
      'forecast-recommendation:' || v_profile.location_id::text || ':' ||
        p_request_id::text,
      0
    )
  );

  -- Important: the retry check happens before looking at current stock.
  -- Therefore a genuine retry remains idempotent after inventory changes.
  select snapshot.* into v_existing
  from public.forecast_recommendation_snapshots snapshot
  where snapshot.location_id_snapshot = v_profile.location_id
    and snapshot.request_id = p_request_id;
  if found then
    if v_existing.request_payload_sha256 is distinct from v_payload_hash then
      raise exception 'forecast_recommendation_request_conflict';
    end if;
    return jsonb_build_object(
      'recommendation_id', v_existing.id,
      'reused', true
    );
  end if;

  -- Only an immutable current-cycle result with unchanged input revisions is
  -- eligible. Real worker time is provenance; freshness uses the approved clock.
  select result.* into v_result
  from private.forecast_execution_results result
  where result.id = p_result_id
    and result.location_id = v_profile.location_id
    and result.product_id = p_product_id
    and result.requested_model_key = 'lightgbm'
    and result.requested_model_version = '1'
    and result.history_window_days = 365
    and result.horizon_days = 28
    and result.as_of_business_date = date '2025-09-11'
    and result.as_of_at = v_now
    and result.source_data_as_of = v_now
    and result.forecast_start_date = date '2025-09-11'
    and result.forecast_end_date = date '2025-10-08'
    and result.created_at <= v_real_now + interval '5 minutes'
  for share;
  if not found then
    raise exception 'forecast_recommendation_saved_result_invalid_or_stale';
  end if;
  select job.* into v_job from private.forecast_jobs job
  where job.id = v_result.job_id and job.status = 'succeeded'
    and job.location_id = v_result.location_id
    and job.product_id = v_result.product_id
    and job.requested_model_key = v_result.requested_model_key
    and job.requested_implementation_digest = v_result.requested_implementation_digest
    and job.requested_model_config_digest = v_result.requested_model_config_digest
    and job.request_input_digest = v_result.request_input_digest
    and job.sales_revision = v_result.sales_revision
    and job.product_revision = v_result.product_revision
  for share;
  if not found then
    raise exception 'forecast_recommendation_saved_job_invalid_or_stale';
  end if;
  select revisions.* into v_revisions
  from private.forecast_input_revisions revisions
  where revisions.location_id = v_result.location_id
    and revisions.product_id = v_result.product_id
  for share;
  if not found or v_revisions.sales_revision is distinct from v_result.sales_revision
    or v_revisions.product_revision is distinct from v_result.product_revision
    or v_revisions.initial_forecast_pending is true then
    raise exception 'forecast_recommendation_forecast_revisions_stale';
  end if;
  if not exists (
    select 1 from public.approval_requests approval
    where approval.id = p_request_id
      and approval.location_id = v_profile.location_id
      and approval.product_id = p_product_id
      and approval.request_type = 'restock'
      and approval.status = 'pending'
      and approval.requested_quantity > 0
  ) then
    raise exception 'forecast_recommendation_pending_restock_required';
  end if;

  -- First-save freshness is checked against canonical Supabase state. The
  -- trusted FastAPI caller must submit the exact inventory snapshot used by
  -- its approved 365-day LightGBM calculation.
  select product.* into v_product
  from public.products product
  where product.id = p_product_id
    and product.location_id = v_profile.location_id
    and product.is_active = true
  for share;
  if not found then
    raise exception 'Product not found, inactive, or outside the active location';
  end if;
  if v_product.product_quantity is null
      or v_product.product_quantity < 0
      or v_product.product_quantity::text in ('NaN', 'Infinity', '-Infinity') then
    raise exception 'Current saleable inventory is unavailable or invalid';
  end if;
  if v_product.product_quantity is distinct from p_available_inventory then
    raise exception 'forecast_recommendation_inventory_snapshot_is_stale';
  end if;
  if lower(btrim(coalesce(v_product.unit, ''))) <>
      lower(btrim(p_inventory_unit)) then
    raise exception 'forecast_recommendation_inventory_unit_mismatch';
  end if;

  v_recommended := greatest(
    0::numeric,
    ceil(p_predicted_demand - p_available_inventory)
  );

  insert into public.forecast_recommendation_snapshots (
    request_id,
    simulation_forecast_result_id,
    location_id_snapshot,
    product_id_snapshot,
    product_name_snapshot,
    product_sku_snapshot,
    inventory_unit_snapshot,
    saved_by_profile_id_snapshot,
    saved_by_name_snapshot,
    forecast_model,
    forecast_version,
    training_history_days,
    experimental_model,
    forecast_generated_at,
    forecast_source_data_as_of,
    planning_horizon_days,
    forecast_period_start,
    forecast_period_end,
    predicted_demand,
    available_inventory,
    recommended_restock_quantity,
    assumptions,
    request_payload_sha256
  ) values (
    p_request_id,
    p_result_id,
    v_profile.location_id,
    v_product.id,
    v_product.product_name,
    v_product.sku,
    v_product.unit,
    v_profile.profile_id,
    v_profile.profile_name,
    'lightgbm',
    '1',
    365,
    false,
    p_forecast_generated_at,
    p_forecast_source_data_as_of,
    28,
    p_forecast_period_start,
    p_forecast_period_end,
    p_predicted_demand,
    p_available_inventory,
    v_recommended,
    coalesce(p_assumptions, '[]'::jsonb),
    v_payload_hash
  ) returning * into v_snapshot;

  return jsonb_build_object(
    'recommendation_id', v_snapshot.id,
    'reused', false
  );
end;
$function$;

revoke all on function public.save_forecast_recommendation_snapshot_stage6a_v1(text,uuid,uuid,uuid,text,text,integer,boolean,timestamptz,timestamptz,integer,date,date,numeric,numeric,text,jsonb) from public, anon, authenticated;
grant execute on function public.save_forecast_recommendation_snapshot_stage6a_v1(text,uuid,uuid,uuid,text,text,integer,boolean,timestamptz,timestamptz,integer,date,date,numeric,numeric,text,jsonb) to service_role;

CREATE OR REPLACE FUNCTION public.forecast_recommendation_snapshot_by_request_v1(p_session_token text, p_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'extensions', 'pg_temp'
AS $function$
declare
  v_profile record;
  v_snapshot public.forecast_recommendation_snapshots%rowtype;
begin
  select * into v_profile
  from private.require_app_session_v1(p_session_token);
  if not found then
    raise exception 'Recommendation session is invalid or expired';
  end if;
  if v_profile.role <> 'admin' then
    raise exception 'Only Admin accounts may view recommendation snapshots';
  end if;
  if p_request_id is null then
    raise exception 'recommendation_request_id_invalid';
  end if;

  select snapshot.* into v_snapshot
  from public.forecast_recommendation_snapshots snapshot
  where snapshot.location_id_snapshot = v_profile.location_id
    and snapshot.request_id = p_request_id;
  if not found then
    return null;
  end if;

  return jsonb_build_object(
    'recommendation_id', v_snapshot.id,
    'request_id', v_snapshot.request_id,
    'location_id_snapshot', v_snapshot.location_id_snapshot,
    'product_id_snapshot', v_snapshot.product_id_snapshot,
    'product_name_snapshot', v_snapshot.product_name_snapshot,
    'product_sku_snapshot', v_snapshot.product_sku_snapshot,
    'inventory_unit_snapshot', v_snapshot.inventory_unit_snapshot,
    'forecast_model', v_snapshot.forecast_model,
    'forecast_version', v_snapshot.forecast_version,
    'training_history_days', v_snapshot.training_history_days,
    'experimental_model', v_snapshot.experimental_model,
    'forecast_generated_at', v_snapshot.forecast_generated_at,
    'forecast_source_data_as_of', v_snapshot.forecast_source_data_as_of,
    'planning_horizon_days', v_snapshot.planning_horizon_days,
    'forecast_period_start', v_snapshot.forecast_period_start,
    'forecast_period_end', v_snapshot.forecast_period_end,
    'predicted_demand', v_snapshot.predicted_demand,
    'available_inventory', v_snapshot.available_inventory,
    'recommended_restock_quantity', v_snapshot.recommended_restock_quantity,
    'simulation_forecast_result_id', v_snapshot.simulation_forecast_result_id,
    'created_at', v_snapshot.created_at
  );
end;
$function$;
