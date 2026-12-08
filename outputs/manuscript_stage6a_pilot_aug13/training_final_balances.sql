-- SIMULATION PROJECT ONLY: skhguhocqjdhtsplncri
-- Review against 00_preflight_read_only.sql before manual execution.
BEGIN;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong database: simulation anchor absent'; END IF; END $$;
UPDATE public.products SET product_quantity=21,updated_at=now() WHERE id='204f7239-3ce1-54cc-a5b1-05bf7135a42e' AND sku LIKE 'STAGE6A-%';
COMMIT;
