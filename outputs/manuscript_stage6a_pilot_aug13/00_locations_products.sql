-- SIMULATION PROJECT ONLY: skhguhocqjdhtsplncri
-- Review against 00_preflight_read_only.sql before manual execution.
BEGIN;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong database: simulation anchor absent'; END IF; END $$;
INSERT INTO public.products(id,sku,product_name,category,unit,location_id,product_quantity,max_quantity,description,created_at) VALUES ('204f7239-3ce1-54cc-a5b1-05bf7135a42e','STAGE6A-SYN-0001-6dcebb','Synthetic hardware item 0001','slow','pcs','5720f8c6-63e4-4422-924c-f12e096dcebb',0,77,'Synthetic Stage 6A seed 2606; original product 75de7e61-1823-5957-89cd-93da7e157f75','2024-05-03T00:00:00+08:00') ON CONFLICT (id) DO NOTHING;
INSERT INTO public.forecast_replenishment_configs(product_id,location_id,supplier_lead_time_days,review_period_days,safety_stock,minimum_order_quantity,supplier_pack_size,supplier_order_unit,unit_conversion_factor,supplier_availability,data_source,source_captured_at,rationale,updated_by_profile_id) VALUES ('204f7239-3ce1-54cc-a5b1-05bf7135a42e','5720f8c6-63e4-4422-924c-f12e096dcebb',11,7,6,2,2,'pcs',1,'unknown','admin_estimate',now(),'Synthetic Stage 6A policy; supplier identity and availability not evidenced',1) ON CONFLICT (product_id,location_id) DO NOTHING;
COMMIT;
