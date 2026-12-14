-- MIGRASI V4 — Akun pengguna dikelola Admin, jabatan Kepala Gudang, akses per jabatan, identitas aplikasi (nama, logo, maskot).
-- Jalankan SETELAH migration-v3.sql. Aman dijalankan ulang.
create extension if not exists pgcrypto;

-- 1. Jabatan + username --------------------------------------------------------------------------
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('admin','cashier','warehouse'));
alter table public.profiles add column if not exists username text;
alter table public.profiles add column if not exists email text;
create unique index if not exists profiles_username_key on public.profiles (lower(username)) where username is not null;

-- 2. Akses per jabatan -----------------------------------------------------------------------------
-- Halaman yang bisa diatur: dashboard, pos, products, purchases, transactions. Menu Master (akun, akses, identitas, poin, siswa, pengaturan) khusus Admin.
create table if not exists public.role_permissions (
 role text not null check (role in ('cashier','warehouse')),
 page text not null check (page in ('dashboard','pos','products','purchases','transactions')),
 allowed boolean not null default false,
 primary key (role,page)
);
insert into public.role_permissions(role,page,allowed) values
 ('cashier','dashboard',false),('cashier','pos',true),('cashier','products',false),('cashier','purchases',false),('cashier','transactions',true),
 ('warehouse','dashboard',true),('warehouse','pos',false),('warehouse','products',true),('warehouse','purchases',true),('warehouse','transactions',false)
on conflict do nothing;
alter table public.role_permissions enable row level security;

create or replace function public.is_member() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid() and active and role in ('admin','cashier','warehouse'));
$$;
create or replace function public.can(p_page text) returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles pr where pr.id=auth.uid() and pr.active and (pr.role='admin' or
  exists(select 1 from public.role_permissions rp where rp.role=pr.role and rp.page=p_page and rp.allowed)));
$$;
-- is_staff() kini berarti "boleh memakai Kasir (POS)": dipakai create_sale, scan QR, penukaran hadiah.
create or replace function public.is_staff() returns boolean language sql stable security definer set search_path=public as $$
 select public.can('pos');
$$;
grant execute on function public.is_member(), public.can(text), public.is_staff() to authenticated;

-- 3. Kebijakan baca/tulis per jabatan -----------------------------------------------------------------
do $$ declare t text; begin
 foreach t in array array['profiles','products','suppliers','purchases','purchase_items','inventory_movements','rewards','point_settings','app_settings','announcements','role_permissions'] loop
  execute format('drop policy if exists staff_select on public.%I',t);
  execute format('create policy staff_select on public.%I for select to authenticated using (public.is_member())',t);
 end loop;
 foreach t in array array['students'] loop
  execute format('drop policy if exists staff_select on public.%I',t);
  execute format('create policy staff_select on public.%I for select to authenticated using (public.can(''pos''))',t);
 end loop;
 foreach t in array array['sales','sale_items','point_transactions','reward_redemptions'] loop
  execute format('drop policy if exists staff_select on public.%I',t);
  execute format('create policy staff_select on public.%I for select to authenticated using (public.can(''pos'') or public.can(''transactions'') or public.can(''dashboard''))',t);
 end loop;
 execute 'drop policy if exists staff_select on public.student_sessions';
 -- Tulis: produk = jabatan dengan akses Produk, supplier = akses Pembelian.
 execute 'drop policy if exists admin_write on public.products';
 execute 'drop policy if exists perm_write on public.products';
 execute 'create policy perm_write on public.products for all to authenticated using (public.can(''products'')) with check (public.can(''products''))';
 execute 'drop policy if exists admin_write on public.suppliers';
 execute 'drop policy if exists perm_write on public.suppliers';
 execute 'create policy perm_write on public.suppliers for all to authenticated using (public.can(''purchases'')) with check (public.can(''purchases''))';
end $$;
drop policy if exists admin_write on public.role_permissions;
create policy admin_write on public.role_permissions for all to authenticated using (public.is_admin()) with check (public.is_admin());
revoke all on public.role_permissions from anon, authenticated;
grant select on public.role_permissions to authenticated;
grant insert,update,delete on public.role_permissions to authenticated;
grant update,insert,delete on public.profiles to authenticated;
drop policy if exists admin_write on public.profiles;
create policy admin_write on public.profiles for all to authenticated using (public.is_admin()) with check (public.is_admin());
-- Pembelian: akses lewat jabatan (bukan hanya Admin)
create or replace function public.record_purchase(p_supplier_id uuid,p_product_id uuid,p_qty numeric,p_unit_cost numeric,p_purchased_at date default current_date,p_note text default null)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_purchase uuid; v_old numeric; v_stock numeric; v_new_cost numeric;
begin
 if not public.can('purchases') then raise exception 'Jabatan Anda tidak memiliki akses pembelian'; end if;
 if p_qty<=0 or p_unit_cost<0 then raise exception 'Jumlah atau harga modal tidak valid'; end if;
 select stock,cost_price into v_stock,v_old from public.products where id=p_product_id and active for update;
 if not found then raise exception 'Produk tidak ditemukan'; end if;
 insert into public.purchases(supplier_id,purchased_at,total_cost,note,created_by) values(p_supplier_id,p_purchased_at,p_qty*p_unit_cost,p_note,auth.uid()) returning id into v_purchase;
 insert into public.purchase_items(purchase_id,product_id,qty,unit_cost) values(v_purchase,p_product_id,p_qty,p_unit_cost);
 v_new_cost:=case when v_stock+p_qty=0 then p_unit_cost else ((v_stock*v_old)+(p_qty*p_unit_cost))/(v_stock+p_qty) end;
 update public.products set stock=stock+p_qty,cost_price=v_new_cost,updated_at=now() where id=p_product_id;
 insert into public.inventory_movements(product_id,movement_type,qty,reference_id,note,created_by) values(p_product_id,'purchase',p_qty,v_purchase,p_note,auth.uid());
 return v_purchase;
end $$;
grant execute on function public.record_purchase(uuid,uuid,numeric,numeric,date,text) to authenticated;

-- 4. Identitas aplikasi: nama, logo, maskot -----------------------------------------------------------
alter table public.app_settings add column if not exists app_name text not null default 'Kantin Digital';
alter table public.app_settings add column if not exists app_logo text not null default '';
alter table public.app_settings add column if not exists app_mascot text not null default '';
alter table public.app_settings add column if not exists branding_updated_at timestamptz not null default now();
alter table public.app_settings drop constraint if exists app_settings_brand_size;
alter table public.app_settings add constraint app_settings_brand_size check (length(app_logo)<=400000 and length(app_mascot)<=400000 and length(app_name)<=60);
create or replace function public._touch_branding() returns trigger language plpgsql as $$
begin
 if new.app_name is distinct from old.app_name or new.app_logo is distinct from old.app_logo or new.app_mascot is distinct from old.app_mascot then new.branding_updated_at:=now(); end if;
 return new;
end $$;
drop trigger if exists app_settings_branding on public.app_settings;
create trigger app_settings_branding before update on public.app_settings for each row execute function public._touch_branding();

-- Identitas publik (boleh dilihat sebelum login, tidak berisi data sensitif)
create or replace function public.public_branding() returns jsonb language sql stable security definer set search_path=public as $$
 select jsonb_build_object('name',app_name,'logo',app_logo,'mascot',app_mascot,'v',extract(epoch from branding_updated_at)::bigint) from public.app_settings where id=1;
$$;
grant execute on function public.public_branding() to anon, authenticated;
