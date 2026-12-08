-- Sales history sufficiency for the single archived simulation location.
-- Certified training and holdout coverage is checked independently from
-- forecast-result freshness. Stockout events give a conservative lower bound
-- on usable LightGBM rows; no forecast output or job status is consulted.
CREATE OR REPLACE FUNCTION private.forecast_location1_history_evidence_v1(
  p_location_id uuid, p_product_id uuid, p_unit text, p_model_key text
) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path TO ''
AS $function$
WITH product AS (
  SELECT greatest(date '2024-09-11',
           (p.created_at AT TIME ZONE 'Asia/Manila')::date +
           CASE WHEN (p.created_at AT TIME ZONE 'Asia/Manila')::time = time '00:00' THEN 0 ELSE 1 END
         ) AS start_date
  FROM public.products p
  WHERE p_location_id = '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid
    AND p.location_id = p_location_id AND p.id = p_product_id
    AND p.unit = p_unit AND p.is_active IS TRUE
    AND p_model_key IN ('mean28','lightgbm','blend','seasonal_experimental')
), evidence AS (
  SELECT p.start_date, (date '2025-09-11' - p.start_date) AS calendar_days,
    EXISTS (
      SELECT 1 FROM private.forecast_verified_sales_coverage_v1 c
      WHERE c.location_id=p_location_id AND c.product_id=p_product_id
        AND c.unit=p_unit AND c.classification='simulation'
        AND c.status='verified' AND c.recorded_at<=pg_catalog.clock_timestamp()
        AND c.start_date<=p.start_date AND c.end_date>=date '2025-08-14'
    ) AND EXISTS (
      SELECT 1 FROM private.forecast_verified_sales_coverage_v1 c
      WHERE c.location_id=p_location_id AND c.product_id=p_product_id
        AND c.unit=p_unit AND c.classification='simulation'
        AND c.status='verified' AND c.recorded_at<=pg_catalog.clock_timestamp()
        AND c.start_date<=date '2025-08-14' AND c.end_date>=date '2025-09-11'
    ) AS sales_verified,
    (SELECT count(*)::integer FROM private.forecast_availability_intervals_v1 a
      WHERE a.location_id=p_location_id AND a.product_id=p_product_id
        AND a.unit=p_unit AND a.source_classification='simulation'
        AND a.status='stockout' AND a.recorded_at<=pg_catalog.clock_timestamp()
        AND a.interval_start>=(p.start_date::timestamp AT TIME ZONE 'Asia/Manila')
        AND a.interval_start<(date '2025-09-11'::timestamp AT TIME ZONE 'Asia/Manila')
    ) AS stockout_event_upper_bound
  FROM product p
)
SELECT pg_catalog.jsonb_build_object(
  'state',CASE
    WHEN NOT sales_verified OR calendar_days<=0 THEN 'not_evaluated'
    WHEN p_model_key='mean28' AND calendar_days>=28 THEN 'sufficient'
    WHEN p_model_key='mean28' THEN 'limited'
    WHEN calendar_days>=84 AND calendar_days-28-stockout_event_upper_bound>=40 THEN 'sufficient'
    ELSE 'limited' END,
  'reason_code',CASE
    WHEN NOT sales_verified OR calendar_days<=0 THEN 'historical_evidence_incomplete'
    WHEN p_model_key='mean28' AND calendar_days<28 THEN 'limited_model_history'
    WHEN p_model_key<>'mean28' AND (calendar_days<84 OR calendar_days-28-stockout_event_upper_bound<40) THEN 'limited_model_history'
    WHEN p_model_key='seasonal_experimental' THEN 'sufficient_effective_lightgbm_history'
    ELSE 'sufficient_verified_history' END,
  'calendar_days',calendar_days,'sales_verified',sales_verified,
  'uncensored_training_rows_lower_bound',greatest(0,calendar_days-28-stockout_event_upper_bound)
) FROM evidence;
$function$;
