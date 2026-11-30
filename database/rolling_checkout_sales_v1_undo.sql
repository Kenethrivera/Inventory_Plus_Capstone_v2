-- Removes rolling_checkout_sales_v1. The Inventory 7-day sales count will
-- fail to load until the app is pointed at another source.
begin;

drop function if exists public.rolling_checkout_sales_v1(text);

commit;
