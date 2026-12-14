-- MIGRASI V3 — Pendaftaran BPOIN wajib NIK + No HP, pengumuman (notifikasi), kontak bantuan.
-- Jalankan SETELAH migration-v2.sql. Aman dijalankan ulang.
create extension if not exists pgcrypto;

-- 1. Data pribadi (NIK, HP) di tabel tertutup: tidak bisa dibaca lewat API oleh siapa pun. NIK disimpan sebagai hash + 4 digit akhir.
create table if not exists public.student_private (
 student_id uuid primary key references public.students(id) on delete cascade,
 nik_hash text not null unique,
 nik_last4 text not null,
 phone text not null,
 created_at timestamptz not null default now()
);
alter table public.student_private enable row level security;
revoke all on public.student_private from anon, authenticated;

-- 2. Pengumuman untuk notifikasi siswa + kontak bantuan
create table if not exists public.announcements (
 id uuid primary key default gen_random_uuid(),
 title text not null,
 body text not null default '',
 active boolean not null default true,
 created_at timestamptz not null default now()
);
alter table public.announcements enable row level security;
drop policy if exists staff_select on public.announcements;
create policy staff_select on public.announcements for select to authenticated using (public.is_staff());
drop policy if exists admin_write on public.announcements;
create policy admin_write on public.announcements for all to authenticated using (public.is_admin()) with check (public.is_admin());
revoke all on public.announcements from anon, authenticated;
grant select on public.announcements to authenticated;
grant insert,update,delete on public.announcements to authenticated;
alter table public.app_settings add column if not exists help_whatsapp text not null default '';
alter table public.app_settings add column if not exists help_note text not null default '';

-- 3. Normalisasi & validasi
create or replace function public._norm_nik(p text) returns text language plpgsql immutable as $$
declare v text:=regexp_replace(coalesce(p,''),'\s','','g');
begin
 if v !~ '^[0-9]{16}$' then raise exception 'NIK harus 16 digit angka'; end if;
 return v;
end $$;
create or replace function public._norm_phone(p text) returns text language plpgsql immutable as $$
declare v text:=regexp_replace(coalesce(p,''),'[\s\-\.\(\)]','','g');
begin
 if v like '+62%' then v:='0'||substr(v,4); elsif v like '62%' then v:='0'||substr(v,3); end if;
 if v !~ '^08[0-9]{8,12}$' then raise exception 'Nomor HP tidak valid (contoh: 081234567890)'; end if;
 return v;
end $$;
revoke all on function public._norm_nik(text),public._norm_phone(text) from public, anon, authenticated;

create or replace function public._save_private(p_student uuid,p_nik text,p_phone text) returns void
language plpgsql security definer set search_path=public as $$
declare v_nik text:=public._norm_nik(p_nik); v_phone text:=public._norm_phone(p_phone); v_hash text:=encode(digest('bpoin-nik-v1:'||v_nik,'sha256'),'hex');
begin
 if exists(select 1 from public.student_private where nik_hash=v_hash and student_id<>p_student) then raise exception 'NIK sudah dipakai akun BPOIN lain'; end if;
 insert into public.student_private(student_id,nik_hash,nik_last4,phone) values(p_student,v_hash,right(v_nik,4),v_phone)
  on conflict (student_id) do update set nik_hash=excluded.nik_hash,nik_last4=excluded.nik_last4,phone=excluded.phone;
end $$;
revoke all on function public._save_private(uuid,text,text) from public, anon, authenticated;

-- 4. Pendaftaran: NIK + No HP wajib
drop function if exists public.student_register(text,text,text,text,text);
create or replace function public.student_register(p_nis text,p_full_name text,p_class_name text,p_pin text,p_activation_code text default null,p_nik text default null,p_phone text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v public.students%rowtype; v_id uuid; v_qr uuid; v_code text;
begin
 if length(trim(coalesce(p_nis,'')))<3 then raise exception 'NIS minimal 3 karakter'; end if;
 if length(trim(coalesce(p_full_name,'')))<2 then raise exception 'Nama wajib diisi'; end if;
 if length(trim(coalesce(p_class_name,'')))<1 then raise exception 'Kelas wajib diisi'; end if;
 if length(coalesce(p_pin,''))<4 then raise exception 'PIN minimal 4 karakter'; end if;
 perform public._norm_nik(p_nik); perform public._norm_phone(p_phone);
 select * into v from public.students where nis=trim(p_nis) for update;
 if found then
  if v.app_registered then raise exception 'NIS sudah terdaftar'; end if;
  v_code:=upper(left(replace(v.qr_token::text,'-',''),8));
  if upper(trim(coalesce(p_activation_code,'')))<>v_code then raise exception 'NIS ini sudah punya kartu QR dari sekolah. Isi Kode Aktivasi yang tercetak pada kartu.'; end if;
  perform public._save_private(v.id,p_nik,p_phone);
  insert into public.student_credentials(student_id,pin_hash) values(v.id,crypt(p_pin,gen_salt('bf')))
   on conflict (student_id) do update set pin_hash=excluded.pin_hash,pin_failed=0,pin_locked_until=null;
  update public.students set app_registered=true where id=v.id;
  return jsonb_build_object('id',v.id,'qr_token',v.qr_token,'message','Kartu berhasil diaktifkan. Poin yang sudah terkumpul tetap aman.');
 end if;
 insert into public.students(nis,full_name,class_name,app_registered) values(trim(p_nis),trim(p_full_name),trim(p_class_name),true) returning id,qr_token into v_id,v_qr;
 perform public._save_private(v_id,p_nik,p_phone);
 insert into public.student_credentials(student_id,pin_hash) values(v_id,crypt(p_pin,gen_salt('bf')));
 return jsonb_build_object('id',v_id,'qr_token',v_qr,'message','Pendaftaran BPOIN berhasil. Silakan login.');
exception when unique_violation then raise exception 'NIS sudah terdaftar';
end $$;
grant execute on function public.student_register(text,text,text,text,text,text,text) to anon,authenticated;

-- Akun lama (sebelum V3) melengkapi NIK + HP dari dalam aplikasi
create or replace function public.student_complete_profile(p_session_token text,p_nik text,p_phone text) returns void
language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
 select student_id into v_id from public.student_sessions where token_hash=encode(digest(p_session_token,'sha256'),'hex') and expires_at>now();
 if v_id is null then raise exception 'Sesi siswa tidak valid atau kedaluwarsa'; end if;
 perform public._save_private(v_id,p_nik,p_phone);
end $$;
grant execute on function public.student_complete_profile(text,text,text) to anon,authenticated;

-- Admin melihat kontak (NIK hanya 4 digit akhir)
create or replace function public.admin_member_contacts() returns table(student_id uuid,phone text,nik_last4 text)
language plpgsql security definer set search_path=public as $$
begin
 if not public.is_admin() then raise exception 'Hanya Admin'; end if;
 return query select p.student_id,p.phone,p.nik_last4 from public.student_private p;
end $$;
grant execute on function public.admin_member_contacts() to authenticated;

-- 5. Data portal siswa: + pengumuman, kontak bantuan, penanda perlu melengkapi data
create or replace function public.student_portal_data(p_session_token text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_id uuid; v_student jsonb; v_history jsonb; v_sales jsonb; v_rewards jsonb; v_settings jsonb; v_spent bigint; v_ann jsonb; v_help jsonb;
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
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'body',body,'created_at',created_at) order by created_at desc),'[]'::jsonb) into v_ann from (select * from public.announcements where active order by created_at desc limit 20) a;
 select jsonb_build_object('whatsapp',help_whatsapp,'note',help_note) into v_help from public.app_settings where id=1;
 return jsonb_build_object('student',v_student,'history',v_history,'sales',v_sales,'rewards',v_rewards,'settings',v_settings,'total_spent',v_spent,'announcements',v_ann,'help',v_help,'needs_contact',not exists(select 1 from public.student_private where student_id=v_id));
end $$;
grant execute on function public.student_portal_data(text) to anon,authenticated;
