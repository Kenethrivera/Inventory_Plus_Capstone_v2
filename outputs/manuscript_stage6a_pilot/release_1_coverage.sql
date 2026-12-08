-- SIMULATION PROJECT ONLY: skhguhocqjdhtsplncri
-- Review against 00_preflight_read_only.sql before manual execution.
BEGIN;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong database: simulation anchor absent'; END IF; END $$;
INSERT INTO private.forecast_verified_sales_coverage_v1(id,location_id,product_id,unit,classification,start_date,end_date,recorded_at,status,evidence_ref) VALUES ('5730fe66-d4d9-54af-9a5f-12662d35b7a8','5720f8c6-63e4-4422-924c-f12e096dcebb','204f7239-3ce1-54cc-a5b1-05bf7135a42e','pcs','simulation','2025-08-14','2025-10-08',now(),'verified','stage6a-original-2606:coverage:release_1:f3a90b50-ac84-5967-99e2-8dec64ce802e:75de7e61-1823-5957-89cd-93da7e157f75') ON CONFLICT (id) DO NOTHING;
INSERT INTO private.forecast_verified_sales_coverage_v1(id,location_id,product_id,unit,classification,start_date,end_date,recorded_at,status,evidence_ref) VALUES ('7ed046e3-b52f-509a-b5cf-b720e2041449','e87bda87-9bb0-5ee5-829e-a5e4d3ae9102','66dc7458-0ee8-52a9-8787-a400f2ce02f6','pcs','simulation','2025-08-14','2025-10-08',now(),'verified','stage6a-original-2606:coverage:release_1:1c9820d2-00e2-59fb-a604-6445d3490195:75de7e61-1823-5957-89cd-93da7e157f75') ON CONFLICT (id) DO NOTHING;
COMMIT;
