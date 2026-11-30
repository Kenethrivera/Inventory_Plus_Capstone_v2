-- Removes the auto-resolve trigger. Notifications already resolved stay hidden.
begin;

drop trigger if exists orders_resolve_notifications_on_complete_v1
  on public.orders;
drop function if exists public.resolve_order_notifications_on_complete_v1();

commit;
