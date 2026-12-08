-- DANGEROUS: manual use in confirmed simulation project only, after backup.
-- Removes only deterministic Stage 6A imports. Do not execute automatically.
begin;
-- Evidence may be immutable. Review retention/withdrawal RPCs before rollback.
-- This script deliberately does not delete evidence rows.
delete from public.order_history h using public.orders o
 where h.order_id=o.id::text and o.checkout_operation_id like 'stage6a-original-2606:%';
delete from public.orders where checkout_operation_id like 'stage6a-original-2606:%';
delete from public.transaction_history where operation_scope='manuscript_simulation'
  and operation_id like 'stage6a-original-2606:%';
delete from public.products where sku like 'STAGE6A-%'
  and description like 'Synthetic Stage 6A seed 2606;%';
delete from public.locations where store_key in ('STAGE6A-2606-1','STAGE6A-2606-2')
  and not exists (select 1 from public.products p where p.location_id=locations.id);
commit;
