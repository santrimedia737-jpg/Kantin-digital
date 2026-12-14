-- MIGRASI V2 — Kartu QR siswa/guru, metode pembayaran, bayar pakai poin.
-- Jalankan SETELAH supabase.sql dan bpoin-qr-migration.sql. Aman dijalankan ulang.
-- Jangan menjalankan ulang supabase.sql / bpoin-qr-migration.sql sesudah ini (fungsi lamanya akan menimpa fungsi V2);
-- bila terlanjur, cukup jalankan file ini sekali lagi.
create extension if not exists pgcrypto;

-- 1. Jenis anggota (siswa/guru) dan status pemakaian aplikasi -------------------------------------
alter table public.students add column if not exists member_type text not null default 'student';
alter table public.students drop constraint if exists students_member_type_check;
alter table public.students add constraint students_member_type_check check (member_type in ('student','teacher'));
-- true = anggota sudah punya PIN dan bisa login di BPOIN. false = hanya memakai kartu QR cetak.
alter table public.students add column if not exists app_registered boolean not null default true;

-- 2. PIN dipindah ke tabel tersendiri yang tidak bisa dibaca kasir/admin lewat API ----------------
create table if not exists public.student_credentials (
 student_id uuid primary key references public.students(id) on delete cascade,
 pin_hash text not null,
 pin_failed integer not null default 0,
 pin_locked_until timestamptz
);
alter table public.student_credentials enable row level security;
revoke all on public.student_credentials from anon, authenticated;
do $$ begin
 if exists(select 1 from information_schema.columns where table_schema='public' and table_name='students' and column_name='pin_hash') then
  insert into public.student_credentials(student_id,pin_hash) select id,pin_hash from public.students where pin_hash is not null on conflict do nothing;
  alter table public.students drop column pin_hash;
 end if;
end $$;

-- 3. Pengaturan nilai poin saat dipakai membayar --------------------------------------------------
-- rupiah_per_point        = berapa rupiah belanja untuk mendapat 1 poin (sudah ada)
-- redeem_rupiah_per_point = nilai 1 poin ketika dipakai membayar (BARU, default Rp100; ubah sesuai kebijakan sekolah)
alter table public.point_settings add column if not exists redeem_rupiah_per_point bigint not null default 100;
alter table public.point_settings drop constraint if exists point_settings_redeem_check;
alter table public.point_settings add constraint point_settings_redeem_check check (redeem_rupiah_per_point>0);

-- 4. Data pembayaran pada transaksi ----------------------------------------------------------------
alter table public.sales add column if not exists payment_method text not null default 'cash';
alter table public.sales add column if not exists points_used bigint not null default 0;
alter table public.sales add column if not exists points_value bigint not null default 0;
alter table public.sales add column if not exists cash_received bigint;
alter table public.sales drop constraint if exists sales_payment_method_check;
alter table public.sales add constraint sales_payment_method_check check (payment_method in ('cash','qris','transfer','points'));
alter table public.point_transactions drop constraint if exists point_transactions_type_check;
alter table public.point_transactions add constraint point_transactions_type_check check (type in ('earn','redeem','adjustment','spend'));

-- 5. Fungsi ----------------------------------------------------------------------------------------
-- Pemeriksa PIN internal dengan penguncian 15 menit setelah 5 kali salah. Tidak bisa dipanggil dari API.
create or replace function public._check_pin(p_student uuid,p_pin text) returns text
language plpgsql security definer set search_path=public as $$
declare c public.student_credentials%rowtype;
begin
 select * into c from public.student_credentials where student_id=p_student for update;
 if not found then return 'wrong'; end if;
 if c.pin_locked_until is not null and c.pin_locked_until>now() then return 'locked'; end if;
 if p_pin is not null and p_pin<>'' and c.pin_hash=crypt(p_pin,c.pin_hash) then
  update public.student_credentials set pin_failed=0,pin_locked_until=null where student_id=p_student;
  return 'ok';
 end if;
 update public.student_credentials set pin_failed=pin_failed+1,
  pin_locked_until=case when pin_failed+1>=5 then now()+interval '15 minutes' else null end where student_id=p_student;
 return 'wrong';
end $$;
revoke all on function public._check_pin(uuid,text) from public, anon, authenticated;

drop function if exists public.student_login(text,text);
create or replace function public.student_login(p_nis text,p_pin text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v public.students%rowtype; v_state text; v_token text;
begin
 select * into v from public.students where nis=trim(p_nis) and active;
 if v.id is null or not v.app_registered then
  return jsonb_build_object('error','NIS atau PIN salah. Belum punya akun? Daftar dulu atau aktifkan kartu QR dari sekolah.');
 end if;
 v_state:=public._check_pin(v.id,p_pin);
 if v_state='locked' then return jsonb_build_object('error','Terlalu banyak salah PIN. Coba lagi 15 menit lagi atau minta Admin mengatur ulang PIN.'); end if;
 if v_state<>'ok' then return jsonb_build_object('error','NIS atau PIN salah'); end if;
 v_token:=encode(gen_random_bytes(32),'hex');
 insert into public.student_sessions(student_id,token_hash,expires_at) values(v.id,encode(digest(v_token,'sha256'),'hex'),now()+interval '30 days');
 return jsonb_build_object('session_token',v_token,'student',jsonb_build_object('id',v.id,'nis',v.nis,'name',v.full_name,'class_name',v.class_name,'points',v.points));
end $$;

-- Pendaftaran mandiri. Bila NIS sudah dibuat sekolah (kartu QR, belum aktif) maka wajib kode aktivasi dari kartu.
drop function if exists public.student_register(text,text,text,text);
create or replace function public.student_register(p_nis text,p_full_name text,p_class_name text,p_pin text,p_activation_code text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v public.students%rowtype; v_id uuid; v_qr uuid; v_code text;
begin
 if length(trim(coalesce(p_nis,'')))<3 then raise exception 'NIS minimal 3 karakter'; end if;
 if length(trim(coalesce(p_full_name,'')))<2 then raise exception 'Nama wajib diisi'; end if;
 if length(trim(coalesce(p_class_name,'')))<1 then raise exception 'Kelas wajib diisi'; end if;
 if length(coalesce(p_pin,''))<4 then raise exception 'PIN minimal 4 karakter'; end if;
 select * into v from public.students where nis=trim(p_nis) for update;
 if found then
  if v.app_registered then raise exception 'NIS sudah terdaftar'; end if;
  v_code:=upper(left(replace(v.qr_token::text,'-',''),8));
  if upper(trim(coalesce(p_activation_code,'')))<>v_code then
   raise exception 'NIS ini sudah punya kartu QR dari sekolah. Isi Kode Aktivasi yang tercetak pada kartu.';
  end if;
  insert into public.student_credentials(student_id,pin_hash) values(v.id,crypt(p_pin,gen_salt('bf')))
   on conflict (student_id) do update set pin_hash=excluded.pin_hash,pin_failed=0,pin_locked_until=null;
  update public.students set app_registered=true where id=v.id;
  return jsonb_build_object('id',v.id,'qr_token',v.qr_token,'message','Kartu berhasil diaktifkan. Poin yang sudah terkumpul tetap aman.');
 end if;
 insert into public.students(nis,full_name,class_name,app_registered) values(trim(p_nis),trim(p_full_name),trim(p_class_name),true) returning id,qr_token into v_id,v_qr;
 insert into public.student_credentials(student_id,pin_hash) values(v_id,crypt(p_pin,gen_salt('bf')));
 return jsonb_build_object('id',v_id,'qr_token',v_qr,'message','Pendaftaran BPOIN berhasil. Silakan login.');
exception when unique_violation then raise exception 'NIS sudah terdaftar';
end $$;

-- Admin menambah satu anggota. PIN boleh kosong (anggota hanya memakai kartu QR).
drop function if exists public.admin_create_student(text,text,text,text);
create or replace function public.admin_create_student(p_nis text,p_full_name text,p_class_name text,p_pin text default null,p_member_type text default 'student')
returns uuid language plpgsql security definer set search_path=public as $$
declare v_id uuid; v_has_pin boolean:=length(coalesce(p_pin,''))>0;
begin
 if not public.is_admin() then raise exception 'Hanya Admin yang dapat menambah anggota'; end if;
 if p_member_type not in ('student','teacher') then raise exception 'Jenis anggota tidak valid'; end if;
 if length(trim(coalesce(p_nis,'')))<1 or length(trim(coalesce(p_full_name,'')))<1 then raise exception 'NIS dan nama wajib diisi'; end if;
 if v_has_pin and length(p_pin)<4 then raise exception 'PIN minimal 4 karakter'; end if;
 insert into public.students(nis,full_name,class_name,member_type,app_registered) values(trim(p_nis),trim(p_full_name),trim(coalesce(p_class_name,'')),p_member_type,v_has_pin) returning id into v_id;
 insert into public.student_credentials(student_id,pin_hash) values(v_id,crypt(case when v_has_pin then p_pin else encode(gen_random_bytes(12),'hex') end,gen_salt('bf')));
 return v_id;
exception when unique_violation then raise exception 'NIS/NIP % sudah terdaftar',p_nis;
end $$;

-- Impor massal: [{"nis":"..","name":"..","class_name":"..","member_type":"student|teacher"}]
create or replace function public.admin_import_members(p_members jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare m jsonb; v_id uuid; v_created int:=0; v_skipped int:=0; v_invalid int:=0; v_type text;
begin
 if not public.is_admin() then raise exception 'Hanya Admin yang dapat mengimpor anggota'; end if;
 if jsonb_typeof(p_members)<>'array' then raise exception 'Format impor tidak valid'; end if;
 if jsonb_array_length(p_members)>2000 then raise exception 'Maksimal 2000 baris per impor'; end if;
 for m in select * from jsonb_array_elements(p_members) loop
  v_id:=null;
  if length(trim(coalesce(m->>'nis','')))<1 or length(trim(coalesce(m->>'name','')))<1 then v_invalid:=v_invalid+1; continue; end if;
  v_type:=case when m->>'member_type'='teacher' then 'teacher' else 'student' end;
  insert into public.students(nis,full_name,class_name,member_type,app_registered)
   values(trim(m->>'nis'),trim(m->>'name'),trim(coalesce(m->>'class_name','')),v_type,false)
   on conflict (nis) do nothing returning id into v_id;
  if v_id is null then v_skipped:=v_skipped+1; else
   insert into public.student_credentials(student_id,pin_hash) values(v_id,crypt(encode(gen_random_bytes(12),'hex'),gen_salt('bf')));
   v_created:=v_created+1;
  end if;
 end loop;
 return jsonb_build_object('created',v_created,'skipped',v_skipped,'invalid',v_invalid);
end $$;

-- Kartu hilang/bocor: terbitkan QR baru (QR lama langsung tidak berlaku).
create or replace function public.admin_regenerate_qr(p_student_id uuid) returns uuid
language plpgsql security definer set search_path=public as $$
declare v_qr uuid;
begin
 if not public.is_admin() then raise exception 'Hanya Admin yang dapat mengganti QR'; end if;
 update public.students set qr_token=gen_random_uuid() where id=p_student_id returning qr_token into v_qr;
 if v_qr is null then raise exception 'Anggota tidak ditemukan'; end if;
 return v_qr;
end $$;

create or replace function public.staff_lookup_student_qr(p_qr_token text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v public.students%rowtype;
begin
 if not public.is_staff() then raise exception 'Hanya kasir/Admin yang dapat memindai QR siswa'; end if;
 select * into v from public.students where qr_token=p_qr_token::uuid and active;
 if not found then raise exception 'QR tidak ditemukan atau akun tidak aktif'; end if;
 return jsonb_build_object('id',v.id,'nis',v.nis,'name',v.full_name,'full_name',v.full_name,'class_name',v.class_name,'points',v.points,'member_type',v.member_type,'app_registered',v.app_registered);
exception when invalid_text_representation then raise exception 'Format QR BPOIN tidak valid';
end $$;

-- Transaksi kasir: metode bayar (cash|qris|transfer|points), bisa campur dengan poin.
-- Poin hanya diberikan untuk bagian yang dibayar dengan uang (bukan bagian yang dibayar poin).
-- Anggota yang sudah memakai aplikasi (app_registered) wajib memasukkan PIN untuk membayar dengan poin;
-- anggota kartu-saja dianggap sah karena memegang kartu fisik.
drop function if exists public.create_sale(uuid,jsonb,text);
create or replace function public.create_sale(p_student_id uuid,p_items jsonb,p_payment_method text default 'cash',p_points_used bigint default 0,p_pin text default null,p_cash_received bigint default null,p_note text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_item jsonb; v_product public.products%rowtype; v_student public.students%rowtype; v_qty numeric; v_total bigint:=0; v_points bigint:=0;
 v_rate bigint; v_redeem bigint; v_double boolean; v_sale public.sales%rowtype; v_result_items jsonb:='[]'::jsonb; v_sub bigint;
 v_need bigint; v_value bigint:=0; v_cash bigint; v_pin_state text; v_method text:=lower(coalesce(p_payment_method,'cash')); v_used bigint:=greatest(coalesce(p_points_used,0),0);
begin
 if not public.is_staff() then raise exception 'Akses kasir/admin diperlukan'; end if;
 if v_method not in ('cash','qris','transfer','points') then raise exception 'Metode pembayaran tidak valid'; end if;
 select * into v_student from public.students where id=p_student_id and active for update;
 if not found then raise exception 'Siswa tidak ditemukan atau nonaktif'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Keranjang kosong'; end if;
 select rupiah_per_point,double_friday,redeem_rupiah_per_point into v_rate,v_double,v_redeem from public.point_settings where id=1;
 for v_item in select * from jsonb_array_elements(p_items) loop
  select * into v_product from public.products where id=(v_item->>'product_id')::uuid and active for update;
  if not found then raise exception 'Produk tidak ditemukan'; end if;
  v_qty:=(v_item->>'qty')::numeric; if v_qty<=0 then raise exception 'Jumlah barang tidak valid'; end if;
  if v_product.stock<v_qty then raise exception 'Stok tidak cukup untuk %',v_product.name; end if;
  v_total:=v_total+(v_product.price*v_qty)::bigint;
 end loop;
 -- bagian poin
 v_need:=ceil(v_total::numeric/v_redeem)::bigint;
 if v_method='points' then v_used:=v_need; end if;
 if v_used>v_need then raise exception 'Poin yang dipakai melebihi total belanja'; end if;
 if v_used>v_student.points then raise exception 'Poin tidak cukup. Dibutuhkan % poin, saldo % poin',v_used,v_student.points; end if;
 if v_used>0 then
  v_value:=least(v_total,v_used*v_redeem);
  if v_student.app_registered then
   v_pin_state:=public._check_pin(p_student_id,p_pin);
   if v_pin_state='locked' then return jsonb_build_object('error','PIN terkunci 15 menit karena salah berulang kali'); end if;
   if v_pin_state<>'ok' then return jsonb_build_object('error','PIN siswa salah'); end if;
  end if;
 end if;
 v_cash:=v_total-v_value;
 if v_cash=0 and v_total>0 then v_method:='points'; end if;
 if v_method='points' and v_cash>0 then raise exception 'Poin tidak mencukupi untuk membayar penuh'; end if;
 if v_method='cash' and v_cash>0 and p_cash_received is not null and p_cash_received<v_cash then raise exception 'Uang diterima kurang dari yang harus dibayar'; end if;
 v_points:=floor(v_cash::numeric/v_rate)::bigint;
 if v_double and extract(dow from now() at time zone 'Asia/Jakarta')=5 then v_points:=v_points*2; end if;
 insert into public.sales(student_id,cashier_id,total_amount,points_earned,payment_method,points_used,points_value,cash_received)
  values(p_student_id,auth.uid(),v_total,v_points,v_method,v_used,v_value,case when v_method='cash' then p_cash_received end) returning * into v_sale;
 for v_item in select * from jsonb_array_elements(p_items) loop
  select * into v_product from public.products where id=(v_item->>'product_id')::uuid for update;
  v_qty:=(v_item->>'qty')::numeric; v_sub:=(v_product.price*v_qty)::bigint;
  update public.products set stock=stock-v_qty,updated_at=now() where id=v_product.id;
  insert into public.sale_items(sale_id,product_id,product_name,qty,unit_price,unit_cost,subtotal) values(v_sale.id,v_product.id,v_product.name,v_qty,v_product.price,v_product.cost_price,v_sub);
  insert into public.inventory_movements(product_id,movement_type,qty,reference_id,created_by) values(v_product.id,'sale',-v_qty,v_sale.id,auth.uid());
  v_result_items:=v_result_items||jsonb_build_array(jsonb_build_object('name',v_product.name,'qty',v_qty,'price',v_product.price,'subtotal',v_sub));
 end loop;
 update public.students set points=points-v_used+v_points where id=p_student_id returning * into v_student;
 if v_used>0 then insert into public.point_transactions(student_id,sale_id,type,points,description) values(p_student_id,v_sale.id,'spend',-v_used,'Bayar pakai poin, transaksi '||v_sale.receipt_no); end if;
 if v_points>0 then insert into public.point_transactions(student_id,sale_id,type,points,description) values(p_student_id,v_sale.id,'earn',v_points,'Poin dari transaksi '||v_sale.receipt_no); end if;
 return jsonb_build_object('id',v_sale.id,'receipt_no',v_sale.receipt_no,'created_at',v_sale.created_at,'total',v_total,'points',v_points,'items',v_result_items,
  'payment_method',v_method,'points_used',v_used,'points_value',v_value,'cash_paid',v_cash,'cash_received',v_sale.cash_received,
  'change',case when v_method='cash' and v_sale.cash_received is not null then v_sale.cash_received-v_cash end,
  'student',jsonb_build_object('name',v_student.full_name,'nis',v_student.nis,'class_name',v_student.class_name,'points',v_student.points));
end $$;

create or replace function public.student_portal_data(p_session_token text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_id uuid; v_student jsonb; v_history jsonb; v_sales jsonb; v_rewards jsonb; v_settings jsonb; v_spent bigint;
begin
 select student_id into v_id from public.student_sessions where token_hash=encode(digest(p_session_token,'sha256'),'hex') and expires_at>now();
 if v_id is null then raise exception 'Sesi siswa tidak valid atau kedaluwarsa'; end if;
 select jsonb_build_object('id',id,'nis',nis,'name',full_name,'class_name',class_name,'points',points,'qr_token',qr_token,'member_type',member_type) into v_student from public.students where id=v_id and active;
 if v_student is null then raise exception 'Akun tidak aktif'; end if;
 select coalesce(sum(total_amount),0) into v_spent from public.sales where student_id=v_id;
 select coalesce(jsonb_agg(jsonb_build_object('description',description,'points',points,'created_at',created_at,'type',type) order by created_at desc),'[]'::jsonb) into v_history from (select * from public.point_transactions where student_id=v_id order by created_at desc limit 100) q;
 select coalesce(jsonb_agg(jsonb_build_object('receipt_no',receipt_no,'total_amount',total_amount,'points_earned',points_earned,'created_at',created_at,'payment_method',payment_method,'points_used',points_used,'points_value',points_value,
   'items',(select coalesce(jsonb_agg(jsonb_build_object('product_name',si.product_name,'qty',si.qty,'unit_price',si.unit_price,'subtotal',si.subtotal)),'[]'::jsonb) from public.sale_items si where si.sale_id=s.id)) order by created_at desc),'[]'::jsonb) into v_sales from (select * from public.sales where student_id=v_id order by created_at desc limit 100) s;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'points_cost',points_cost,'stock',stock) order by points_cost),'[]'::jsonb) into v_rewards from public.rewards where active;
 select jsonb_build_object('rupiah_per_point',rupiah_per_point,'redeem_rupiah_per_point',redeem_rupiah_per_point,'double_friday',double_friday) into v_settings from public.point_settings where id=1;
 return jsonb_build_object('student',v_student,'history',v_history,'sales',v_sales,'rewards',v_rewards,'settings',v_settings,'total_spent',v_spent);
end $$;

-- 6. Hak akses (fungsi yang di-drop kehilangan grant-nya) ------------------------------------------
grant execute on function public.student_login(text,text) to anon,authenticated;
grant execute on function public.student_register(text,text,text,text,text) to anon,authenticated;
grant execute on function public.student_portal_data(text) to anon,authenticated;
grant execute on function public.staff_lookup_student_qr(text) to authenticated;
grant execute on function public.create_sale(uuid,jsonb,text,bigint,text,bigint,text) to authenticated;
grant execute on function public.admin_create_student(text,text,text,text,text) to authenticated;
grant execute on function public.admin_import_members(jsonb) to authenticated;
grant execute on function public.admin_regenerate_qr(uuid) to authenticated;
