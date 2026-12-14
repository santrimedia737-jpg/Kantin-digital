-- MIGRASI BPOIN QR + REGISTRASI SISWA
-- Jalankan setelah SQL Kantin Digital awal. Aman dijalankan ulang.
create extension if not exists pgcrypto;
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
 insert into public.students(nis,full_name,class_name,pin_hash) values(trim(p_nis),trim(p_full_name),trim(p_class_name),crypt(p_pin,gen_salt('bf'))) returning id,qr_token into v_id,v_qr;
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
grant execute on function public.student_portal_data(text) to anon,authenticated;
