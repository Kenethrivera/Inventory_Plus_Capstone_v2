-- Apply in the Supabase SQL editor to update the existing daily cleanup job.
-- Retention is 2 years (was 1 month, which wiped all sales on 2026-11-29).
-- Only finished orders are removed; public.order_history keeps a permanent copy.
SELECT cron.schedule_in_database(
  'delete-old-receipts',
  '0 0 * * *',
  'DELETE FROM public.orders WHERE created_at < NOW() - INTERVAL ''2 years'' AND status IN (''completed'',''cancelled'');',
  'postgres',
  NULL,
  true
);
