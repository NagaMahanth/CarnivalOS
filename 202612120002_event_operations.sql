-- Additional event-day controls. Run after 202612100001_carnival_pos.sql.
create table public.order_requests (
  request_id uuid primary key,
  order_id uuid not null references public.orders(id) on delete restrict,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);
create table public.expenses (
  id uuid primary key default gen_random_uuid(),
  amount numeric(10,2) not null check(amount > 0),
  category text not null,
  description text not null default '',
  spent_at timestamptz not null default now(),
  recorded_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);
do $$ begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime')
     and not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='orders') then
    alter publication supabase_realtime add table public.orders;
  end if;
end $$;
alter table public.order_requests enable row level security;
alter table public.expenses enable row level security;
create policy order_requests_staff_read on public.order_requests for select to authenticated using(public.is_staff());
create policy expenses_staff_read on public.expenses for select to authenticated using(public.is_staff());
create policy expenses_admin_write on public.expenses for all to authenticated using(public.is_admin()) with check(public.is_admin() and recorded_by=auth.uid());
grant select on public.order_requests,public.expenses to authenticated;
grant insert,update,delete on public.expenses to authenticated;
-- Block direct writes which could bypass payment/refund and stock audit checks.
revoke insert on public.refunds,public.inventory_movements from authenticated;
revoke execute on function public.create_order(text,text,jsonb,text) from authenticated;

-- Idempotent order endpoint: retrying after a hotspot interruption returns the same order.
create or replace function public.create_order_v2(
 p_request_id uuid, p_customer_name text, p_customer_phone text, p_items jsonb, p_notes text default ''
) returns jsonb language plpgsql security definer set search_path=public as $$
declare v_order public.orders; v_item jsonb; v_menu public.menu_items; v_subtotal numeric(10,2):=0; v_tax numeric(10,2):=0; v_total numeric(10,2); v_settings jsonb;
begin
 if not public.is_staff() then raise exception 'Staff login required'; end if;
 if p_request_id is null then raise exception 'Request key required'; end if;
 select o.* into v_order from public.order_requests r join public.orders o on o.id=r.order_id where r.request_id=p_request_id;
 if found then return jsonb_build_object('id',v_order.id,'order_number',v_order.order_number,'total',v_order.total,'replayed',true); end if;
 if length(trim(p_customer_name))=0 or length(regexp_replace(coalesce(p_customer_phone,''),'\D','','g')) not between 10 and 13 then raise exception 'Valid customer name and phone are required'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Order must contain items'; end if;
 select settings into v_settings from public.app_settings where id=true;
 for v_item in select * from jsonb_array_elements(p_items) loop
   if coalesce((v_item->>'quantity')::integer,0) < 1 then raise exception 'Quantity must be positive'; end if;
   select * into v_menu from public.menu_items where id=(v_item->>'menu_item_id')::uuid for update;
   if not found or not v_menu.available or v_menu.stock_quantity < (v_item->>'quantity')::integer then raise exception 'Item unavailable or out of stock'; end if;
   v_subtotal:=v_subtotal+v_menu.price*(v_item->>'quantity')::integer;
 end loop;
 if coalesce((v_settings->>'gst_enabled')::boolean,false) and not coalesce((v_settings->>'gst_included')::boolean,false) then v_tax:=round(v_subtotal*coalesce((v_settings->>'gst_percent')::numeric,0)/100,2); end if;
 v_tax:=v_tax+coalesce((v_settings->>'service_charge')::numeric,0);
 v_total:=v_subtotal+v_tax;
 insert into public.orders(customer_name,customer_phone,subtotal,tax_total,total,notes,created_by)
 values(trim(p_customer_name),regexp_replace(p_customer_phone,'\D','','g'),v_subtotal,v_tax,v_total,coalesce(p_notes,''),auth.uid()) returning * into v_order;
 for v_item in select * from jsonb_array_elements(p_items) loop
   select * into v_menu from public.menu_items where id=(v_item->>'menu_item_id')::uuid;
   insert into public.order_items(order_id,menu_item_id,name,quantity,unit_price,customizations) values(v_order.id,v_menu.id,v_menu.name,(v_item->>'quantity')::integer,v_menu.price,coalesce(v_item->'customizations','[]'::jsonb));
 end loop;
 insert into public.order_requests(request_id,order_id,created_by) values(p_request_id,v_order.id,auth.uid());
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'ORDER_CREATED','order',v_order.id::text,jsonb_build_object('order_number',v_order.order_number,'request_id',p_request_id));
 return jsonb_build_object('id',v_order.id,'order_number',v_order.order_number,'total',v_order.total,'replayed',false);
end $$;
revoke all on function public.create_order_v2(uuid,text,text,jsonb,text) from public;
grant execute on function public.create_order_v2(uuid,text,text,jsonb,text) to authenticated;

create or replace function public.cancel_order(p_order_id uuid,p_reason text) returns void
language plpgsql security definer set search_path=public as $$
declare v_order public.orders;
begin
 if not public.is_staff() then raise exception 'Staff login required'; end if;
 if length(trim(coalesce(p_reason,'')))<3 then raise exception 'Cancellation reason is required'; end if;
 select * into v_order from public.orders where id=p_order_id for update;
 if not found or v_order.status not in ('PENDING','PREPARING') then raise exception 'Only pending or preparing orders can be cancelled'; end if;
 if v_order.status='PREPARING' then
   update public.menu_items m set stock_quantity=m.stock_quantity+i.quantity,updated_at=now() from public.order_items i where i.order_id=p_order_id and i.menu_item_id=m.id;
   insert into public.inventory_movements(menu_item_id,delta,reason,actor_id,order_id) select menu_item_id,quantity,'ORDER_CANCELLED_RETURN',auth.uid(),p_order_id from public.order_items where order_id=p_order_id and menu_item_id is not null;
 end if;
 update public.orders set status='CANCELLED',cancelled_by=auth.uid(),cancellation_reason=trim(p_reason),updated_at=now() where id=p_order_id;
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'ORDER_CANCELLED','order',p_order_id::text,jsonb_build_object('reason',trim(p_reason)));
end $$;

create or replace function public.adjust_stock(p_menu_item_id uuid,p_delta integer,p_reason text) returns void
language plpgsql security definer set search_path=public as $$
begin
 if not public.is_admin() then raise exception 'Admin role required'; end if;
 if p_delta=0 or length(trim(coalesce(p_reason,'')))<3 then raise exception 'Stock change and reason are required'; end if;
 update public.menu_items set stock_quantity=stock_quantity+p_delta,updated_at=now() where id=p_menu_item_id and stock_quantity+p_delta>=0;
 if not found then raise exception 'Item not found or stock cannot be negative'; end if;
 insert into public.inventory_movements(menu_item_id,delta,reason,actor_id) values(p_menu_item_id,p_delta,trim(p_reason),auth.uid());
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'STOCK_ADJUSTED','menu_item',p_menu_item_id::text,jsonb_build_object('delta',p_delta,'reason',trim(p_reason)));
end $$;

create or replace function public.record_refund(p_order_id uuid,p_amount numeric,p_method text,p_reason text) returns void
language plpgsql security definer set search_path=public as $$
declare v_paid numeric; v_refunded numeric;
begin
 if not public.is_admin() then raise exception 'Admin role required'; end if;
 if p_amount<=0 or p_method not in ('CASH','UPI') or length(trim(coalesce(p_reason,'')))<3 then raise exception 'Valid refund amount, method, and reason are required'; end if;
 perform 1 from public.orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 select coalesce(sum(amount),0) into v_paid from public.payments where order_id=p_order_id;
 select coalesce(sum(amount),0) into v_refunded from public.refunds where order_id=p_order_id;
 if v_refunded+p_amount>v_paid then raise exception 'Refund cannot exceed confirmed payments'; end if;
 insert into public.refunds(order_id,amount,method,reason,recorded_by) values(p_order_id,p_amount,p_method,trim(p_reason),auth.uid());
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'REFUND_RECORDED','order',p_order_id::text,jsonb_build_object('amount',p_amount,'method',p_method,'reason',trim(p_reason)));
end $$;
revoke all on function public.cancel_order(uuid,text),public.adjust_stock(uuid,integer,text),public.record_refund(uuid,numeric,text,text) from public;
grant execute on function public.cancel_order(uuid,text),public.adjust_stock(uuid,integer,text),public.record_refund(uuid,numeric,text,text) to authenticated;

create or replace function public.transfer_admin(p_new_admin uuid) returns void
language plpgsql security definer set search_path=public as $$
begin
 if not public.is_admin() then raise exception 'Admin role required'; end if;
 if not exists(select 1 from public.profiles where id=p_new_admin) then raise exception 'Staff profile not found'; end if;
 update public.profiles set role='STAFF' where role='ADMIN';
 update public.profiles set role='ADMIN' where id=p_new_admin;
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'ADMIN_TRANSFERRED','profile',p_new_admin::text,'{}'::jsonb);
end $$;
revoke all on function public.transfer_admin(uuid) from public;
grant execute on function public.transfer_admin(uuid) to authenticated;
