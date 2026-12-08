-- Run only on simulation project skhguhocqjdhtsplncri.
DO $guard$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.locations
      WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid
        AND location_name='Forecasting Accuracy Simulation')
     OR EXISTS (SELECT 1 FROM public.profiles WHERE id=2
         AND (username<>'forecast_sim_admin_2'
           OR location_id<>'e87bda87-9bb0-5ee5-829e-a5e4d3ae9102'::uuid))
  THEN RAISE EXCEPTION 'Second-location simulation bootstrap scope mismatch'; END IF;
END $guard$;

INSERT INTO public.locations(id,location_name,store_key,address)
VALUES ('e87bda87-9bb0-5ee5-829e-a5e4d3ae9102',
        'Stage 6A Research Store 2','STAGE6A-2606-2','Synthetic research location')
ON CONFLICT (id) DO NOTHING;

-- Reuse the existing simulation Admin credential without reading or exporting it.
-- The distinct profile and location keep sessions and data scopes separate.
INSERT INTO public.profiles(id,name,username,password,role,location_id,must_change_password,is_active)
SELECT 2,'Forecast Simulation Admin 2','forecast_sim_admin_2',password,
       'admin','e87bda87-9bb0-5ee5-829e-a5e4d3ae9102'::uuid,false,true
FROM public.profiles
WHERE id=1 AND username='forecast_sim_admin' AND role='admin'
  AND location_id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND is_active
ON CONFLICT (id) DO NOTHING;

CREATE TABLE IF NOT EXISTS private.stage6a_phase6_frozen_gate (
  location_id uuid PRIMARY KEY,
  fingerprint text NOT NULL,
  frozen_count integer NOT NULL CHECK (frozen_count=400),
  recorded_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON private.stage6a_phase6_frozen_gate FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.stage6a_phase_f_date_guard()
RETURNS trigger LANGUAGE plpgsql
SET search_path TO pg_catalog, private, pg_temp
AS $function$
DECLARE
  v_day date;
  v_row_day date;
  v_location uuid;
  v_applies boolean := false;
BEGIN
  IF TG_TABLE_NAME='transaction_history' THEN
    v_applies := NEW.operation_scope='manuscript_simulation'
      AND NEW.operation_id LIKE 'stage6a-original-2606:%';
    v_row_day := (NEW.created_at AT TIME ZONE 'Asia/Manila')::date;
    v_location := NEW.location_id;
  ELSIF TG_TABLE_NAME='orders' THEN
    v_applies := NEW.checkout_operation_id LIKE 'stage6a-original-2606:%';
    v_row_day := (NEW.completed_at AT TIME ZONE 'Asia/Manila')::date;
    v_location := NEW.location_id;
  ELSIF TG_TABLE_NAME='forecast_availability_intervals_v1' THEN
    v_applies := NEW.source_ref LIKE 'stage6a-original-2606:%';
    v_row_day := (NEW.interval_start AT TIME ZONE 'Asia/Manila')::date;
    v_location := NEW.location_id;
    IF v_applies AND NEW.interval_end<>NEW.interval_start+interval '1 day' THEN
      RAISE EXCEPTION 'Stage 6A availability interval must span one day';
    END IF;
  ELSIF TG_TABLE_NAME='forecast_order_provenance_v1' THEN
    v_applies := NEW.evidence_ref LIKE 'stage6a-original-2606:%';
    SELECT (o.completed_at AT TIME ZONE 'Asia/Manila')::date INTO v_row_day
      FROM public.orders o WHERE o.id::text=NEW.order_id
        AND o.location_id=NEW.location_id;
    v_location := NEW.location_id;
  END IF;
  IF NOT v_applies THEN RETURN NEW; END IF;

  IF v_location='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid THEN
    v_day := nullif(current_setting('phase_f.import_day',true),'')::date;
    IF v_day IS NULL OR v_day NOT BETWEEN DATE '2025-08-14' AND DATE '2025-09-10'
       OR v_row_day IS DISTINCT FROM v_day THEN
      RAISE EXCEPTION 'Phase F first-location date guard rejected import';
    END IF;
  ELSIF v_location='e87bda87-9bb0-5ee5-829e-a5e4d3ae9102'::uuid THEN
    IF v_row_day BETWEEN DATE '2024-01-01' AND DATE '2025-08-13' THEN
      IF current_setting('phase6.training_import',true) IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'Phase 6 training import guard rejected row';
      END IF;
    ELSIF v_row_day BETWEEN DATE '2025-08-14' AND DATE '2025-09-10' THEN
      v_day := nullif(current_setting('phase6.holdout_day',true),'')::date;
      IF v_day IS DISTINCT FROM v_row_day OR NOT EXISTS (
        SELECT 1 FROM private.stage6a_phase6_frozen_gate g
        WHERE g.location_id=v_location AND g.frozen_count=400) THEN
        RAISE EXCEPTION 'Phase 6 holdout requires 400 frozen forecasts and exact import date';
      END IF;
    ELSE
      RAISE EXCEPTION 'Phase 6 date guard rejected row outside first evaluation';
    END IF;
  ELSE
    RAISE EXCEPTION 'Stage 6A import location guard rejected row';
  END IF;
  RETURN NEW;
END $function$;
