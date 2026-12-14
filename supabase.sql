-- KANTIN DIGITAL SEKOLAH — jalankan seluruh script ini di Supabase SQL Editor.
create extension if not exists pgcrypto;

create table if not exists public.profiles (
 id uuid primary key references auth.users(id) on delete cascade,
 full_name text not null,
 role text not null check (role in ('admin','cashier')),
 active boolean not null default true,
 created_at timestamptz not null default now()
);
create table if not exists public.students (
 id uuid primary key default gen_random_uuid(), nis text not null unique,
 full_name text not null, class_name text not null default '',
 pin_hash text not null, points bigint not null default 0 check(points>=0), qr_token uuid not null unique default gen_random_uuid(),
 active boolean not null default true, created_at timestamptz not null default now()
);
create table if not exists public.student_sessions (
 id uuid primary key default gen_random_uuid(), student_id uuid not null references public.students(id) on delete cascade,
 token_hash text not null unique, expires_at timestamptz not null, created_at timestamptz not null default now()
);
create table if not exists public.products (
 id uuid primary key default gen_random_uuid(), sku text unique, name text not null,
 category text not null default 'Umum', price bigint not null check(price>=0),
 cost_price numeric(14,2) not null default 0 check(cost_price>=0),
 stock numeric(14,3) not null default 0 check(stock>=0), min_stock numeric(14,3) not null default 0,
 active boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.suppliers (
 id uuid primary key default gen_random_uuid(), name text not null, phone text, address text,
 active boolean not null default true, created_at timestamptz not null default now()
);
create table if not exists public.purchases (
 id uuid primary key default gen_random_uuid(), purchase_no text not null unique default ('PO-'||to_char(now(),'YYYYMMDD')||'-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8))),
 supplier_id uuid references public.suppliers(id), purchased_at date not null default current_date,
 total_cost numeric(14,2) not null default 0, note text, created_by uuid references public.profiles(id), created_at timestamptz not null default now()
);
create table if not exists public.purchase_items (
 id uuid primary key default gen_random_uuid(), purchase_id uuid not null references public.purchases(id) on delete cascade,
 product_id uuid not null references public.products(id), qty numeric(14,3) not null check(qty>0),
 unit_cost numeric(14,2) not null check(unit_cost>=0), subtotal numeric(14,2) generated always as (qty*unit_cost) stored
);
create table if not exists public.sales (
 id uuid primary key default gen_random_uuid(), receipt_no text not null unique default ('TRX-'||to_char(now(),'YYYYMMDD')||'-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8))),
 student_id uuid not null references public.students(id), cashier_id uuid not null references public.profiles(id),
 total_amount bigint not null check(total_amount>=0), points_earned bigint not null default 0,
 created_at timestamptz not null default now()
);
create table if not exists public.sale_items (
 id uuid primary key default gen_random_uuid(), sale_id uuid not null references public.sales(id) on delete cascade,
 product_id uuid references public.products(id), product_name text not null, qty numeric(14,3) not null check(qty>0),
 unit_price bigint not null, unit_cost numeric(14,2) not null default 0, subtotal bigint not null
);
create table if not exists public.point_settings (
 id integer primary key default 1 check(id=1), rupiah_per_point bigint not null default 1000 check(rupiah_per_point>0),
 double_friday boolean not null default true, updated_at timestamptz not null default now()
);
insert into public.point_settings(id) values(1) on conflict do nothing;
create table if not exists public.rewards (
 id uuid primary key default gen_random_uuid(), name text not null, points_cost bigint not null check(points_cost>0),
 stock integer, active boolean not null default true, created_at timestamptz not null default now(), check(stock is null or stock>=0)
);
create table if not exists public.point_transactions (
 id uuid primary key default gen_random_uuid(), student_id uuid not null references public.students(id),
 sale_id uuid references public.sales(id), reward_id uuid references public.rewards(id),
 type text not null check(type in ('earn','redeem','adjustment')),
 points bigint not null, description text not null, created_at timestamptz not null default now()
);
create table if not exists public.reward_redemptions (
 id uuid primary key default gen_random_uuid(), student_id uuid not null references public.students(id),
 reward_id uuid not null references public.rewards(id), points_spent bigint not null,
 processed_by uuid references public.profiles(id), created_at timestamptz not null default now()
);
create table if not exists public.inventory_movements (
 id uuid primary key default gen_random_uuid(), product_id uuid not null references public.products(id),
 movement_type text not null check(movement_type in ('purchase','sale','adjustment')),
 qty numeric(14,3) not null, reference_id uuid, note text, created_by uuid references public.profiles(id), created_at timestamptz not null default now()
);
create table if not exists public.app_settings (
 id integer primary key default 1 check(id=1), receipt_name text not null default 'Kantin Sekolah',
 receipt_address text not null default '', receipt_width integer not null default 58 check(receipt_width in (58,80))
);
insert into public.app_settings(id) values(1) on conflict do nothing;

create or replace function public.is_staff() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid() and active and role in ('admin','cashier'));
$$;
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid() and active and role='admin');
$$;

-- Kasir/admin membuat transaksi dalam satu transaksi PostgreSQL: lock stok, jual, kurangi stok, tambah poin.
create or replace function public.create_sale(p_student_id uuid,p_items jsonb,p_cashier_note text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_item jsonb; v_product public.products%rowtype; v_qty numeric; v_total bigint:=0; v_points bigint:=0; v_rate bigint; v_double boolean; v_sale public.sales%rowtype; v_result_items jsonb:='[]'::jsonb; v_sub bigint;
begin
 if not public.is_staff() then raise exception 'Akses kasir/admin diperlukan'; end if;
 if not exists(select 1 from public.students where id=p_student_id and active) then raise exception 'Siswa tidak ditemukan atau nonaktif'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Keranjang kosong'; end if;
 select rupiah_per_point,double_friday into v_rate,v_double from public.point_settings where id=1;
 for v_item in select * from jsonb_array_elements(p_items) loop
   select * into v_product from public.products where id=(v_item->>'product_id')::uuid and active for update;
   if not found then raise exception 'Produk tidak ditemukan'; end if;
   v_qty:=(v_item->>'qty')::numeric; if v_qty<=0 then raise exception 'Jumlah barang tidak valid'; end if;
   if v_product.stock<v_qty then raise exception 'Stok tidak cukup untuk %',v_product.name; end if;
   v_sub:=v_product.price*v_qty; v_total:=v_total+v_sub;
 end loop;
 v_points:=floor(v_total::numeric/v_rate)::bigint;
 if v_double and extract(dow from now() at time zone 'Asia/Jakarta')=5 then v_points:=v_points*2; end if;
 insert into public.sales(student_id,cashier_id,total_amount,points_earned) values(p_student_id,auth.uid(),v_total,v_points) returning * into v_sale;
 for v_item in select * from jsonb_array_elements(p_items) loop
   select * into v_product from public.products where id=(v_item->>'product_id')::uuid for update;
   v_qty:=(v_item->>'qty')::numeric; v_sub:=v_product.price*v_qty;
   update public.products set stock=stock-v_qty,updated_at=now() where id=v_product.id;
   insert into public.sale_items(sale_id,product_id,product_name,qty,unit_price,unit_cost,subtotal)
   values(v_sale.id,v_product.id,v_product.name,v_qty,v_product.price,v_product.cost_price,v_sub);
   insert into public.inventory_movements(product_id,movement_type,qty,reference_id,created_by) values(v_product.id,'sale',-v_qty,v_sale.id,auth.uid());
   v_result_items:=v_result_items||jsonb_build_array(jsonb_build_object('name',v_product.name,'qty',v_qty,'price',v_product.price,'subtotal',v_sub));
 end loop;
 update public.students set points=points+v_points where id=p_student_id;
 insert into public.point_transactions(student_id,sale_id,type,points,description) values(p_student_id,v_sale.id,'earn',v_points,'Poin dari transaksi '||v_sale.receipt_no);
 return jsonb_build_object('id',v_sale.id,'receipt_no',v_sale.receipt_no,'created_at',v_sale.created_at,'total',v_total,'points',v_points,'items',v_result_items,'student',(select jsonb_build_object('name',full_name,'nis',nis,'class_name',class_name) from public.students where id=p_student_id));
end $$;

create or replace function public.record_purchase(p_supplier_id uuid,p_product_id uuid,p_qty numeric,p_unit_cost numeric,p_purchased_at date default current_date,p_note text default null)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_purchase uuid; v_old numeric; v_stock numeric; v_new_cost numeric;
begin
 if not public.is_admin() then raise exception 'Hanya Admin yang dapat mencatat pembelian'; end if;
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

create or replace function public.admin_create_student(p_nis text,p_full_name text,p_class_name text,p_pin text)
returns uuid language plpgsql security definer set search_path=public as $$ declare v_id uuid;
begin
 if not public.is_admin() then raise exception 'Hanya Admin yang dapat menambah siswa'; end if;
 if length(p_pin)<4 then raise exception 'PIN minimal 4 karakter'; end if;
 insert into public.students(nis,full_name,class_name,pin_hash) values(p_nis,p_full_name,p_class_name,crypt(p_pin,gen_salt('bf'))) returning id into v_id; return v_id;
end $$;

create or replace function public.student_login(p_nis text,p_pin text)
returns jsonb language plpgsql security definer set search_path=public as $$ declare v public.students%rowtype; v_token text;
begin
 select * into v from public.students where nis=p_nis and active;
 if not found or v.pin_hash<>crypt(p_pin,v.pin_hash) then raise exception 'NIS atau PIN salah'; end if;
 v_token:=encode(gen_random_bytes(32),'hex');
 insert into public.student_sessions(student_id,token_hash,expires_at) values(v.id,encode(digest(v_token,'sha256'),'hex'),now()+interval '30 days');
 return jsonb_build_object('session_token',v_token,'student',jsonb_build_object('id',v.id,'nis',v.nis,'name',v.full_name,'class_name',v.class_name,'points',v.points));
end $$;
create or replace function public.student_portal_data(p_session_token text)
returns jsonb language plpgsql security definer set search_path=public as $$ declare v_id uuid; v_student jsonb; v_history jsonb; v_sales jsonb;
begin
 select student_id into v_id from public.student_sessions where token_hash=encode(digest(p_session_token,'sha256'),'hex') and expires_at>now();
 if v_id is null then raise exception 'Sesi siswa tidak valid atau kedaluwarsa'; end if;
 select jsonb_build_object('id',id,'nis',nis,'name',full_name,'class_name',class_name,'points',points,'qr_token',qr_token) into v_student from public.students where id=v_id and active;
 select coalesce(jsonb_agg(jsonb_build_object('description',description,'points',points,'created_at',created_at,'type',type) order by created_at desc),'[]'::jsonb) into v_history from (select * from public.point_transactions where student_id=v_id order by created_at desc limit 100) q;
 select coalesce(jsonb_agg(jsonb_build_object('receipt_no',receipt_no,'total_amount',total_amount,'points_earned',points_earned,'created_at',created_at,'items',(select coalesce(jsonb_agg(jsonb_build_object('product_name',si.product_name,'qty',si.qty,'unit_price',si.unit_price,'subtotal',si.subtotal)),'[]'::jsonb) from public.sale_items si where si.sale_id=s.id)) order by created_at desc),'[]'::jsonb) into v_sales from (select * from public.sales where student_id=v_id order by created_at desc limit 100) s;
 return jsonb_build_object('student',v_student,'history',v_history,'sales',v_sales);
end $$;
create or replace function public.redeem_student_reward(p_nis text,p_reward_id uuid)
returns void language plpgsql security definer set search_path=public as $$ declare v_student public.students%rowtype; v_reward public.rewards%rowtype;
begin
 if not public.is_staff() then raise exception 'Akses kasir/admin diperlukan untuk memproses penukaran'; end if;
 select * into v_student from public.students where nis=p_nis and active for update; if not found then raise exception 'Siswa tidak ditemukan'; end if;
 select * into v_reward from public.rewards where id=p_reward_id and active for update; if not found then raise exception 'Hadiah tidak ditemukan'; end if;
 if v_student.points<v_reward.points_cost then raise exception 'Poin siswa tidak cukup'; end if;
 if v_reward.stock is not null and v_reward.stock<1 then raise exception 'Stok hadiah habis'; end if;
 update public.students set points=points-v_reward.points_cost where id=v_student.id;
 if v_reward.stock is not null then update public.rewards set stock=stock-1 where id=v_reward.id; end if;
 insert into public.reward_redemptions(student_id,reward_id,points_spent,processed_by) values(v_student.id,v_reward.id,v_reward.points_cost,auth.uid());
 insert into public.point_transactions(student_id,reward_id,type,points,description) values(v_student.id,v_reward.id,'redeem',-v_reward.points_cost,'Penukaran hadiah: '||v_reward.name);
end $$;

-- RLS: seluruh tabel bisnis hanya dapat dibaca/diubah staf yang login. Siswa hanya melalui RPC bertoken.
do $$ declare t text; begin
 foreach t in array array['profiles','students','student_sessions','products','suppliers','purchases','purchase_items','sales','sale_items','point_settings','rewards','point_transactions','reward_redemptions','inventory_movements','app_settings'] loop
  execute format('alter table public.%I enable row level security',t);
  execute format('drop policy if exists staff_select on public.%I',t);
  execute format('create policy staff_select on public.%I for select to authenticated using (public.is_staff())',t);
  execute format('drop policy if exists admin_write on public.%I',t);
  execute format('create policy admin_write on public.%I for all to authenticated using (public.is_admin()) with check (public.is_admin())',t);
 end loop;
end $$;
-- Kasir boleh membaca data operasional; hanya Admin yang boleh mengelola data. Fungsi SECURITY DEFINER di atas menangani transaksi.
revoke all on all tables in schema public from anon, authenticated;
grant select on public.profiles,public.students,public.products,public.suppliers,public.purchases,public.purchase_items,public.sales,public.sale_items,public.point_settings,public.rewards,public.point_transactions,public.reward_redemptions,public.inventory_movements,public.app_settings to authenticated;
grant insert,update,delete on public.products,public.suppliers,public.rewards,public.point_settings,public.app_settings to authenticated;
grant execute on function public.create_sale(uuid,jsonb,text) to authenticated;
grant execute on function public.record_purchase(uuid,uuid,numeric,numeric,date,text) to authenticated;
grant execute on function public.admin_create_student(text,text,text,text) to authenticated;
grant execute on function public.student_login(text,text) to anon,authenticated;
grant execute on function public.student_portal_data(text) to anon,authenticated;
grant execute on function public.redeem_student_reward(text,uuid) to authenticated;

-- Setelah membuat akun di Authentication, masukkan profil admin/kasir:
-- insert into public.profiles(id,full_name,role) values ('AUTH_USER_UUID','Nama Admin','admin');
-- Untuk membuat produk/supplier/reward awal, login sebagai Admin lalu gunakan UI atau SQL Editor.

-- Penukaran hadiah mandiri dari PWA siswa dengan token sesi tervalidasi.
create or replace function public.student_redeem_reward(p_session_token text,p_reward_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_id uuid; v_student public.students%rowtype; v_reward public.rewards%rowtype;
begin
 select student_id into v_id from public.student_sessions where token_hash=encode(digest(p_session_token,'sha256'),'hex') and expires_at>now();
 if v_id is null then raise exception 'Sesi siswa tidak valid atau kedaluwarsa'; end if;
 select * into v_student from public.students where id=v_id and active for update;
 select * into v_reward from public.rewards where id=p_reward_id and active for update;
 if not found then raise exception 'Hadiah tidak tersedia'; end if;
 if v_student.points<v_reward.points_cost then raise exception 'Poin tidak cukup'; end if;
 if v_reward.stock is not null and v_reward.stock<1 then raise exception 'Stok hadiah habis'; end if;
 update public.students set points=points-v_reward.points_cost where id=v_id;
 if v_reward.stock is not null then update public.rewards set stock=stock-1 where id=v_reward.id; end if;
 insert into public.reward_redemptions(student_id,reward_id,points_spent) values(v_id,v_reward.id,v_reward.points_cost);
 insert into public.point_transactions(student_id,reward_id,type,points,description) values(v_id,v_reward.id,'redeem',-v_reward.points_cost,'Penukaran hadiah: '||v_reward.name);
end $$;
grant execute on function public.student_redeem_reward(text,uuid) to anon,authenticated;

-- Batasi riwayat transaksi kasir pada transaksi miliknya sendiri; Admin tetap dapat melihat semua.
drop policy if exists staff_select on public.sales;
create policy sales_read_policy on public.sales for select to authenticated using (public.is_admin() or cashier_id=auth.uid());

-- View laporan ringkas untuk query Admin (gunakan dari SQL Editor / aplikasi Admin).
create or replace view public.daily_sales_summary with (security_invoker=true) as
 select date_trunc('day',created_at at time zone 'Asia/Jakarta')::date as sales_date,
        count(*) as transaction_count,sum(total_amount) as gross_sales,sum(points_earned) as points_issued
 from public.sales group by 1;
create or replace view public.top_students_points with (security_invoker=true) as
 select id,nis,full_name,class_name,points from public.students where active order by points desc;
create or replace view public.redeemed_points_summary with (security_invoker=true) as
 select coalesce(sum(points_spent),0)::bigint as total_points_redeemed,count(*) as redemption_count from public.reward_redemptions;
create or replace view public.product_profit_summary with (security_invoker=true) as
 select product_id,product_name,sum(qty) as quantity_sold,sum(subtotal) as sales_total,
        sum(qty*unit_cost) as cost_total,sum(subtotal)-sum(qty*unit_cost) as gross_profit
 from public.sale_items group by product_id,product_name;
grant select on public.daily_sales_summary,public.top_students_points,public.redeemed_points_summary,public.product_profit_summary to authenticated;

-- Aktifkan perubahan realtime untuk tabel yang dipantau aplikasi (abaikan bila sudah terdaftar).
do $$ begin
  alter publication supabase_realtime add table public.sales;
exception when duplicate_object then null; when undefined_object then raise notice 'Publication supabase_realtime belum tersedia; aktifkan Realtime dari Dashboard Supabase.';
end $$;
do $$ begin
  alter publication supabase_realtime add table public.products;
exception when duplicate_object then null; when undefined_object then raise notice 'Publication supabase_realtime belum tersedia; aktifkan Realtime dari Dashboard Supabase.';
end $$;
do $$ begin
  alter publication supabase_realtime add table public.students;
exception when duplicate_object then null; when undefined_object then raise notice 'Publication supabase_realtime belum tersedia; aktifkan Realtime dari Dashboard Supabase.';
end $$;


-- BPOIN: identitas QR pribadi dan pendaftaran mandiri siswa.
alter table public.students add column if not exists qr_token uuid not null default gen_random_uuid();
create unique index if not exists students_qr_token_uidx on public.students(qr_token);

create or replace function public.student_register(p_nis text,p_full_name text,p_class_name text,p_pin text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_id uuid; v_qr uuid;
begin
 if length(trim(coalesce(p_nis,'')))<3 then raise exception 'NIS minimal 3 karakter'; end if;
 if length(trim(coalesce(p_full_name,'')))<2 then raise exception 'Nama wajib diisi'; end if;
 if length(trim(coalesce(p_class_name,'')))<1 then raise exception 'Kelas wajib diisi'; end if;
 if length(coalesce(p_pin,''))<4 then raise exception 'PIN minimal 4 karakter'; end if;
 insert into public.students(nis,full_name,class_name,pin_hash)
 values(trim(p_nis),trim(p_full_name),trim(p_class_name),crypt(p_pin,gen_salt('bf')))
 returning id,qr_token into v_id,v_qr;
 return jsonb_build_object('id',v_id,'qr_token',v_qr,'message','Pendaftaran BPOIN berhasil. Silakan login.');
exception when unique_violation then raise exception 'NIS sudah terdaftar';
end $$;

create or replace function public.staff_lookup_student_qr(p_qr_token text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v public.students%rowtype;
begin
 if not public.is_staff() then raise exception 'Hanya kasir/Admin yang dapat memindai QR siswa'; end if;
 select * into v from public.students where qr_token=p_qr_token::uuid and active;
 if not found then raise exception 'QR siswa tidak ditemukan atau akun tidak aktif'; end if;
 return jsonb_build_object('id',v.id,'nis',v.nis,'name',v.full_name,'full_name',v.full_name,'class_name',v.class_name,'points',v.points);
exception when invalid_text_representation then raise exception 'Format QR BPOIN tidak valid';
end $$;

grant execute on function public.student_register(text,text,text,text) to anon,authenticated;
grant execute on function public.staff_lookup_student_qr(text) to authenticated;
