-- Run only against skhguhocqjdhtsplncri after a reviewed manual import.
-- A returned mismatch means stop before forecasting.
with movements as (
 select product_id, location_id, sum(quantity_change) as delta,
        count(*) filter (where transaction_type='checkout') as checkout_movements
 from public.transaction_history
 where operation_scope='manuscript_simulation'
 group by product_id, location_id
), sales as (
 select o.location_id, (item->>'product_id')::uuid as product_id,
        sum((item->>'quantity')::numeric) as units
 from public.orders o cross join lateral jsonb_array_elements(o.items) item
 where o.checkout_operation_id like 'stage6a-original-2606:%'
   and o.status='completed'
 group by o.location_id,(item->>'product_id')::uuid
)
select p.id,p.sku,p.product_quantity,m.delta as movement_balance,
       s.units as completed_sales,
       -sum(t.quantity_change) filter (where t.transaction_type='checkout') as deducted_sales
from public.products p
join movements m on m.product_id=p.id and m.location_id=p.location_id
left join sales s on s.product_id=p.id and s.location_id=p.location_id
left join public.transaction_history t on t.product_id=p.id and t.location_id=p.location_id
 and t.operation_scope='manuscript_simulation'
group by p.id,p.sku,p.product_quantity,m.delta,s.units
having p.product_quantity<>m.delta or coalesce(s.units,0)<>
       coalesce(-sum(t.quantity_change) filter (where t.transaction_type='checkout'),0)
order by p.sku;
