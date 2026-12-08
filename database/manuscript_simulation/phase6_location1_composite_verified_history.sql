-- Certify Location 1's continuous existing training and holdout coverage at the September 11 cutoff.
CREATE OR REPLACE FUNCTION private.forecast_verified_input_snapshot_v1(p_location_id uuid, p_product_id uuid, p_unit text, p_classification text, p_start date, p_end date, p_knowledge_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare v_coverage text; v_sales jsonb; v_availability jsonb; v_product record; v_rev record; v_start timestamptz; v_end timestamptz; v_line jsonb; v_id text; v_qty text;
begin
 if p_knowledge_at is null or p_knowledge_at>clock_timestamp() or p_start is null or p_end is null or p_end-p_start not between 1 and 1095 or p_classification is null or p_classification not in ('operational','simulation') or p_end>(p_knowledge_at at time zone 'Asia/Manila')::date then raise exception 'Invalid verified input window' using errcode='22023'; end if;
 select p.id,p.location_id,p.unit,p.sku,p.product_name into v_product from public.products p where p.id=p_product_id and p.location_id=p_location_id and p.unit=p_unit and p.is_active is true;
 if not found then raise exception 'Invalid verified product scope' using errcode='22023'; end if;
 select c.status into v_coverage from private.forecast_verified_sales_coverage_v1 c where c.location_id=p_location_id and c.product_id=p_product_id and c.unit=p_unit and c.classification=p_classification and c.start_date=p_start and c.end_date=p_end and c.recorded_at<=p_knowledge_at order by c.recorded_at desc,c.id desc limit 1;
 if v_coverage is distinct from 'verified' then
  -- Location 1's certified training and holdout intervals form one continuous
  -- September 11 input window; verify every day before reading any sales.
  if p_location_id is distinct from '5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid
     or p_classification is distinct from 'simulation'
     or p_end is distinct from date '2025-09-11'
     or p_start < date '2024-09-11'
     or exists (
       select 1 from generate_series(p_start, p_end - 1, interval '1 day') as day(business_date)
       where not exists (
         select 1 from private.forecast_verified_sales_coverage_v1 c
         where c.location_id=p_location_id and c.product_id=p_product_id
           and c.unit=p_unit and c.classification='simulation'
           and c.status='verified' and c.recorded_at<=p_knowledge_at
           and c.start_date<=day.business_date::date
           and c.end_date>day.business_date::date
       )
     ) then
    raise exception 'Verified sales coverage required' using errcode='55000';
  end if;
 end if;
 v_start:=p_start::timestamp at time zone 'Asia/Manila'; v_end:=p_end::timestamp at time zone 'Asia/Manila';
 -- Current order snapshots cannot reconstruct historical versions. Reject late or malformed completed records.
 if exists(select 1 from public.order_history h where h.location_id=p_location_id and h.completed_at>=v_start and h.completed_at<v_end and (h.snapshot_updated_at is null or h.snapshot_updated_at>p_knowledge_at or jsonb_typeof(h.items) is distinct from 'array')) then raise exception 'Late or invalid order snapshot requires review' using errcode='55000'; end if;
 if exists(select 1 from public.order_history h where h.location_id=p_location_id and h.completed_at>=v_start and h.completed_at<v_end and lower(trim(h.status))='completed' and h.returned_at is null and jsonb_array_length(h.items)=0) then raise exception 'Empty completed order requires review' using errcode='55000'; end if;
 for v_line in select i.value from public.order_history h cross join lateral jsonb_array_elements(h.items) i(value) where h.location_id=p_location_id and h.completed_at>=v_start and h.completed_at<v_end and lower(trim(h.status))='completed' and h.returned_at is null loop
  v_id:=coalesce(v_line->>'product_id',v_line->>'productId');
  v_qty:=v_line->>'quantity';
  if v_id is null or v_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'Invalid product identifier' using errcode='55000'; end if;
  if v_line->>'product_id' is not null and v_line->>'productId' is not null and lower(v_line->>'product_id')<>lower(v_line->>'productId') then raise exception 'Conflicting product identifier' using errcode='55000'; end if;
  if v_qty is null or v_qty !~ '^[0-9]+([.][0-9]+)?$' then raise exception 'Invalid quantity' using errcode='55000'; end if;
  if v_qty::numeric<=0 then raise exception 'Invalid quantity' using errcode='55000'; end if;
 end loop;
 if exists(select 1 from public.order_history h cross join lateral jsonb_array_elements(h.items) i(value)
 where h.location_id=p_location_id and h.completed_at>=v_start and h.completed_at<v_end
 and lower(trim(h.status))='completed' and h.returned_at is null
 and lower(coalesce(i.value->>'product_id',i.value->>'productId'))=p_product_id::text
 and (private.forecast_order_provenance_at_v1(p_location_id,h.order_id,p_knowledge_at)='unknown' or coalesce(nullif(trim(i.value->>'unit'),''),'')<>p_unit or coalesce(i.value->>'quantity','') !~ '^[0-9]+([.][0-9]+)?$' or case when coalesce(i.value->>'quantity','') ~ '^[0-9]+([.][0-9]+)?$' then (i.value->>'quantity')::numeric<=0 else false end))
 then raise exception 'Unclassified or invalid product demand requires review' using errcode='55000'; end if;
 select coalesce(jsonb_agg(to_jsonb(d) order by d.business_date),'[]'::jsonb) into v_sales from (
 select (h.completed_at at time zone 'Asia/Manila')::date business_date,sum((i.value->>'quantity')::numeric) quantity,count(distinct h.order_id) completed_order_count
 from public.order_history h cross join lateral jsonb_array_elements(h.items) i(value)
 where h.location_id=p_location_id and h.completed_at>=v_start and h.completed_at<v_end and lower(trim(h.status))='completed' and h.returned_at is null
 and lower(coalesce(i.value->>'product_id',i.value->>'productId'))=p_product_id::text
 and private.forecast_order_provenance_at_v1(p_location_id,h.order_id,p_knowledge_at)=p_classification
 group by 1
 ) d;
 select coalesce(jsonb_agg(to_jsonb(a) order by a.business_date),'[]'::jsonb) into v_availability from private.forecast_availability_days_v2(p_location_id,p_product_id,p_unit,p_classification,p_start,p_end,p_knowledge_at) a;
 if exists(select 1 from jsonb_array_elements(v_sales) s(value) join jsonb_array_elements(v_availability) a(value) on s.value->>'business_date'=a.value->>'business_date' where a.value->>'status'='stockout') then raise exception 'Sales conflict with full-day stockout' using errcode='55000'; end if;
 select r.sales_revision,r.product_revision into v_rev from private.forecast_input_revisions r where r.location_id=p_location_id and r.product_id=p_product_id;
 if not found then raise exception 'Missing revision' using errcode='55000'; end if;
 return jsonb_build_object('location_id',p_location_id,'product_id',p_product_id,'unit',p_unit,'classification',p_classification,'history_start',p_start,'history_end_exclusive',p_end,'knowledge_at',p_knowledge_at,'verified_sales_coverage',true,'product_name',v_product.product_name,'sku',v_product.sku,'sales_revision',v_rev.sales_revision,'product_revision',v_rev.product_revision,'sales',v_sales,'availability',v_availability);
end $function$;
