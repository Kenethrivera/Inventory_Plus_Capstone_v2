-- When an order becomes 'completed', remove its helper/bodegero order
-- notifications (newOrder, orderAssigned) from every feed by marking them
-- resolved. notification_feed_v1 already hides resolved rows, and the
-- notifications realtime trigger makes open clients refetch right away.
-- Runs in the database, so it works no matter which screen completes the order.
begin;

create or replace function public.resolve_order_notifications_on_complete_v1()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
  if new.status = 'completed'
     and old.status is distinct from 'completed' then
    update public.notifications
       set is_resolved = true,
           resolved_at = coalesce(new.completed_at, clock_timestamp())
     where location_id = new.location_id::text
       and type in ('newOrder', 'orderAssigned')
       and payload ->> 'orderId' = new.id::text
       and is_resolved = false;
  end if;
  return new;
end;
$function$;

revoke all on function public.resolve_order_notifications_on_complete_v1()
  from public, anon, authenticated;

drop trigger if exists orders_resolve_notifications_on_complete_v1
  on public.orders;
create trigger orders_resolve_notifications_on_complete_v1
  after update of status on public.orders
  for each row execute function public.resolve_order_notifications_on_complete_v1();

-- Clean up notifications left behind by orders that were already completed.
update public.notifications n
   set is_resolved = true,
       resolved_at = coalesce(o.completed_at, clock_timestamp())
  from public.orders o
 where o.id::text = n.payload ->> 'orderId'
   and o.location_id::text = n.location_id
   and o.status = 'completed'
   and n.type in ('newOrder', 'orderAssigned')
   and n.is_resolved = false;

commit;
