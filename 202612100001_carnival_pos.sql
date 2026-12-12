create extension if not exists pgcrypto;

create type public.staff_role as enum ('ADMIN','STAFF');
create type public.order_status as enum ('PENDING','PREPARING','READY','COMPLETED','CANCELLED');
create type public.payment_state as enum ('UNPAID','PARTIAL','PAID');

create table public.profiles (
  id uuid primary key references auth.users(id) on delete restrict,
  display_name text not null,
  role public.staff_role not null default 'STAFF',
  theme text not null default 'light' check (theme in ('light','dark')),
  created_at timestamptz not null default now()
);
create table public.app_settings (
  id boolean primary key default true check (id),
  settings jsonb not null default '{"stall_name":"Carnival Kitchen","tagline":"A great day starts with great food.","gst_enabled":false,"gst_percent":0,"gst_included":false,"service_charge":0,"extra_charges":[]}'::jsonb,
  updated_at timestamptz not null default now()
);
insert into public.app_settings(id) values(true) on conflict do nothing;
create table public.categories (
  id uuid primary key default gen_random_uuid(), name text not null unique,
  sort_order integer not null default 0, created_at timestamptz not null default now()
);
create table public.menu_items (
  id uuid primary key default gen_random_uuid(), name text not null, description text not null default '',
  photo_url text not null, price numeric(10,2) not null check(price>=0), category_id uuid references public.categories(id) on delete set null,
  available boolean not null default true, stock_quantity integer not null default 0 check(stock_quantity>=0),
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table public.orders (
  id uuid primary key default gen_random_uuid(), order_number bigint generated always as identity (start with 1),
  customer_name text not null, customer_phone text not null, status public.order_status not null default 'PENDING',
  payment_status public.payment_state not null default 'UNPAID', subtotal numeric(10,2) not null check(subtotal>=0),
  tax_total numeric(10,2) not null default 0 check(tax_total>=0), total numeric(10,2) not null check(total>=0),
  notes text not null default '', created_by uuid not null references public.profiles(id),
  cancelled_by uuid references public.profiles(id), cancellation_reason text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique(order_number), check((status <> 'CANCELLED') or cancellation_reason is not null)
);
create index orders_status_created_idx on public.orders(status,created_at);
create table public.order_items (
  id uuid primary key default gen_random_uuid(), order_id uuid not null references public.orders(id) on delete restrict,
  menu_item_id uuid references public.menu_items(id) on delete set null, name text not null, quantity integer not null check(quantity>0),
  unit_price numeric(10,2) not null check(unit_price>=0), customizations jsonb not null default '[]'::jsonb, created_at timestamptz not null default now()
);
create table public.payments (
  id uuid primary key default gen_random_uuid(), order_id uuid not null references public.orders(id) on delete restrict,
  amount numeric(10,2) not null check(amount>0), method text not null check(method in ('CASH','UPI')),
  recorded_by uuid not null references public.profiles(id), created_at timestamptz not null default now()
);
create index payments_order_idx on public.payments(order_id);
create table public.refunds (
  id uuid primary key default gen_random_uuid(), order_id uuid not null references public.orders(id) on delete restrict,
  amount numeric(10,2) not null check(amount>0), method text not null check(method in ('CASH','UPI')),
  reason text not null, recorded_by uuid not null references public.profiles(id), created_at timestamptz not null default now()
);
create table public.activity_log (
  id bigint generated always as identity primary key, actor_id uuid references public.profiles(id), action text not null,
  entity_type text not null, entity_id text, details jsonb not null default '{}'::jsonb, created_at timestamptz not null default now()
);
create table public.inventory_movements (
  id uuid primary key default gen_random_uuid(), menu_item_id uuid references public.menu_items(id) on delete set null,
  delta integer not null, reason text not null, actor_id uuid references public.profiles(id), order_id uuid references public.orders(id), created_at timestamptz not null default now()
);

create function public.is_staff() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid());
$$;
create function public.is_admin() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid() and role='ADMIN');
$$;
revoke all on function public.is_staff() from public; revoke all on function public.is_admin() from public;
grant execute on function public.is_staff(),public.is_admin() to authenticated;

create function public.create_order(p_customer_name text,p_customer_phone text,p_items jsonb,p_notes text default '')
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_order public.orders; v_item jsonb; v_menu public.menu_items; v_subtotal numeric(10,2):=0; v_tax numeric(10,2):=0; v_total numeric(10,2); v_settings jsonb;
begin
 if not public.is_staff() then raise exception 'Staff login required'; end if;
 if length(trim(p_customer_name))=0 or length(regexp_replace(p_customer_phone,'\D','','g')) not between 10 and 13 then raise exception 'Valid customer name and phone are required'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Order must contain items'; end if;
 select settings into v_settings from public.app_settings where id=true;
 for v_item in select * from jsonb_array_elements(p_items) loop
   select * into v_menu from public.menu_items where id=(v_item->>'menu_item_id')::uuid for update;
   if not found or not v_menu.available or v_menu.stock_quantity < (v_item->>'quantity')::integer then raise exception 'Item unavailable or out of stock'; end if;
   if (v_item->>'quantity')::integer < 1 then raise exception 'Quantity must be positive'; end if;
   v_subtotal:=v_subtotal+v_menu.price*(v_item->>'quantity')::integer;
 end loop;
 if coalesce((v_settings->>'gst_enabled')::boolean,false) and not coalesce((v_settings->>'gst_included')::boolean,false) then v_tax:=round(v_subtotal*coalesce((v_settings->>'gst_percent')::numeric,0)/100,2); end if;
 v_tax:=v_tax+coalesce((v_settings->>'service_charge')::numeric,0);
 v_total:=v_subtotal+v_tax;
 insert into public.orders(customer_name,customer_phone,subtotal,tax_total,total,notes,created_by)
 values(trim(p_customer_name),regexp_replace(p_customer_phone,'\D','','g'),v_subtotal,v_tax,v_total,coalesce(p_notes,''),auth.uid()) returning * into v_order;
 for v_item in select * from jsonb_array_elements(p_items) loop
   select * into v_menu from public.menu_items where id=(v_item->>'menu_item_id')::uuid;
   insert into public.order_items(order_id,menu_item_id,name,quantity,unit_price) values(v_order.id,v_menu.id,v_menu.name,(v_item->>'quantity')::integer,v_menu.price);
 end loop;
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'ORDER_CREATED','order',v_order.id::text,jsonb_build_object('order_number',v_order.order_number));
 return jsonb_build_object('id',v_order.id,'order_number',v_order.order_number,'total',v_order.total);
end $$;

create function public.transition_order(p_order_id uuid,p_status public.order_status) returns void
language plpgsql security definer set search_path=public as $$
declare v_order public.orders; v_item record;
begin
 if not public.is_staff() then raise exception 'Staff login required'; end if;
 select * into v_order from public.orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 if not ((v_order.status='PENDING' and p_status='PREPARING') or (v_order.status='PREPARING' and p_status='READY') or (v_order.status='READY' and p_status='COMPLETED')) then raise exception 'Invalid order status transition'; end if;
 if p_status='PREPARING' then
   for v_item in select * from public.order_items where order_id=p_order_id and menu_item_id is not null loop
     update public.menu_items set stock_quantity=stock_quantity-v_item.quantity,updated_at=now() where id=v_item.menu_item_id and stock_quantity>=v_item.quantity;
     if not found then raise exception 'Insufficient stock to accept order'; end if;
     insert into public.inventory_movements(menu_item_id,delta,reason,actor_id,order_id) values(v_item.menu_item_id,-v_item.quantity,'ORDER_ACCEPTED',auth.uid(),p_order_id);
   end loop;
 end if;
 update public.orders set status=p_status,updated_at=now() where id=p_order_id;
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'ORDER_STATUS_CHANGED','order',p_order_id::text,jsonb_build_object('from',v_order.status,'to',p_status));
end $$;

create function public.record_payment(p_order_id uuid,p_amount numeric,p_method text) returns void
language plpgsql security definer set search_path=public as $$
declare v_order public.orders; v_paid numeric;
begin
 if not public.is_staff() then raise exception 'Staff login required'; end if;
 if p_method not in ('CASH','UPI') or p_amount<=0 then raise exception 'Invalid payment entry'; end if;
 select * into v_order from public.orders where id=p_order_id for update;
 select coalesce(sum(amount),0) into v_paid from public.payments where order_id=p_order_id;
 if v_paid+p_amount>v_order.total then raise exception 'Payment exceeds outstanding balance'; end if;
 insert into public.payments(order_id,amount,method,recorded_by) values(p_order_id,p_amount,p_method,auth.uid());
 select coalesce(sum(amount),0) into v_paid from public.payments where order_id=p_order_id;
 update public.orders set payment_status=case when v_paid=total then 'PAID'::public.payment_state when v_paid>0 then 'PARTIAL'::public.payment_state else 'UNPAID'::public.payment_state end where id=p_order_id;
 insert into public.activity_log(actor_id,action,entity_type,entity_id,details) values(auth.uid(),'PAYMENT_RECORDED','order',p_order_id::text,jsonb_build_object('amount',p_amount,'method',p_method));
end $$;

create function public.save_branding(p_settings jsonb) returns void language plpgsql security definer set search_path=public as $$
begin if not public.is_admin() then raise exception 'Admin role required'; end if;
 update public.app_settings set settings=settings||p_settings,updated_at=now() where id=true;
 insert into public.activity_log(actor_id,action,entity_type,details) values(auth.uid(),'BRANDING_UPDATED','settings',p_settings);
end $$;
revoke all on function public.create_order(text,text,jsonb,text),public.transition_order(uuid,public.order_status),public.record_payment(uuid,numeric,text),public.save_branding(jsonb) from public;
grant execute on function public.create_order(text,text,jsonb,text),public.transition_order(uuid,public.order_status),public.record_payment(uuid,numeric,text),public.save_branding(jsonb) to authenticated;

alter table public.profiles enable row level security; alter table public.app_settings enable row level security;
alter table public.categories enable row level security; alter table public.menu_items enable row level security;
alter table public.orders enable row level security; alter table public.order_items enable row level security;
alter table public.payments enable row level security; alter table public.refunds enable row level security;
alter table public.activity_log enable row level security; alter table public.inventory_movements enable row level security;
create policy profile_read_staff on public.profiles for select to authenticated using(public.is_staff());
-- Staff can only update their theme; account roles and identities are controlled by an admin workflow.
grant select on public.profiles,public.app_settings,public.categories,public.menu_items,public.orders,public.order_items,public.payments,public.refunds,public.activity_log,public.inventory_movements to authenticated;
revoke update on public.profiles from authenticated,anon;
grant update(theme) on public.profiles to authenticated;
grant insert,update,delete on public.categories,public.menu_items to authenticated;
grant insert on public.refunds,public.inventory_movements to authenticated;
create policy profile_update_self on public.profiles for update to authenticated using(id=auth.uid()) with check(id=auth.uid());
create policy settings_read_staff on public.app_settings for select to authenticated using(public.is_staff());
create policy categories_read_staff on public.categories for select to authenticated using(public.is_staff());
create policy categories_admin_write on public.categories for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy menu_read_staff on public.menu_items for select to authenticated using(public.is_staff());
create policy menu_admin_write on public.menu_items for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy orders_read_staff on public.orders for select to authenticated using(public.is_staff());
create policy order_items_read_staff on public.order_items for select to authenticated using(public.is_staff());
create policy payments_read_staff on public.payments for select to authenticated using(public.is_staff());
create policy refunds_read_staff on public.refunds for select to authenticated using(public.is_staff());
create policy refunds_admin_insert on public.refunds for insert to authenticated with check(public.is_admin() and recorded_by=auth.uid());
create policy activity_read_staff on public.activity_log for select to authenticated using(public.is_staff());
create policy inventory_read_staff on public.inventory_movements for select to authenticated using(public.is_staff());
create policy inventory_admin_write on public.inventory_movements for insert to authenticated with check(public.is_admin());

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('food-photos','food-photos',true,5242880,array['image/jpeg','image/png','image/webp']) on conflict(id) do nothing;
create policy food_photos_read on storage.objects for select to public using(bucket_id='food-photos');
create policy food_photos_admin_add on storage.objects for insert to authenticated with check(bucket_id='food-photos' and public.is_admin());
create policy food_photos_admin_update on storage.objects for update to authenticated using(bucket_id='food-photos' and public.is_admin()) with check(bucket_id='food-photos' and public.is_admin());
create policy food_photos_admin_delete on storage.objects for delete to authenticated using(bucket_id='food-photos' and public.is_admin());

-- Provision staff through the Supabase Dashboard (Auth > Users), then insert profile rows
-- from the SQL editor using those auth user UUIDs. Do not enable public sign-ups.
