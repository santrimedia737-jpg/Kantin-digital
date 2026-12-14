# Panduan Kantin Digital Sekolah (versi 4)

## Isi paket
- `index.html` — aplikasi **Admin dan Kasir** (POS, produk, stok, laporan, anggota, cetak kartu QR).
- `bpoin/` — aplikasi **BPOIN** untuk siswa/guru (QR pribadi, saldo poin, hadiah, mutasi).
- `supabase.sql` → `bpoin-qr-migration.sql` → `migration-v2.sql` → `migration-v3.sql` → `migration-v4.sql` — database, dijalankan **berurutan**.
- `qr.js` (pembuat QR, disimpan lokal agar kartu bisa dicetak tanpa internet), `sw.js`, `manifest.json`, `icon.svg`, `vercel.json`.

## 1. Siapkan Supabase
1. Buat project di Supabase, buka **SQL Editor**.
2. Jalankan berurutan, masing-masing sampai sukses: `supabase.sql`, lalu `bpoin-qr-migration.sql`, lalu `migration-v2.sql`, lalu `migration-v3.sql`, lalu `migration-v4.sql`.
   Jangan menjalankan ulang `supabase.sql` dan `bpoin-qr-migration.sql` setelah migrasi (kalau terlanjur, jalankan ulang `migration-v2.sql`, `migration-v3.sql`, lalu `migration-v4.sql`).
3. **Project Settings → API**: salin Project URL dan anon/publishable key. Jangan pernah memakai `service_role` key di browser.
4. **Authentication → Users**: buat akun Admin (email + password). Salin UUID-nya, lalu jalankan:
```sql
insert into public.profiles(id, full_name, role) values ('UUID-AUTH-USER', 'Nama Admin', 'admin');
```
5. **Akun Kasir dan Kepala Gudang tidak perlu dibuat di Supabase.** Setelah Edge Function `admin-users` dipasang (Bagian 9), Admin menambahnya sendiri di web Kasir: **Master Aplikasi → Akun Pengguna**.

## 2. Konfigurasi aplikasi
Di **`index.html`** dan **`bpoin/index.html`**: ubah `IS_PREVIEW = true` menjadi `false`, isi `SUPABASE_URL` dan `SUPABASE_ANON_KEY`.
(Anon key memang publik; keamanan dijaga oleh RLS dan fungsi database.)

## 3. Hosting di Vercel (gratis)
Blogger **tidak cocok**: Blogger tidak bisa menyajikan `sw.js` dan `manifest.json` dari akar situs, sehingga aplikasi tidak bisa dipasang sebagai PWA dan service worker tidak jalan. Gunakan Vercel (atau Cloudflare Pages / Netlify).

**Cara A, dua situs terpisah (disarankan):**
1. Unggah isi folder ini ke repositori GitHub.
2. Di vercel.com: **Add New → Project** → pilih repositori. *Framework Preset*: **Other**. Kosongkan *Build Command*. *Output Directory*: biarkan kosong/`.`. Deploy. Hasilnya = aplikasi **Kasir/Admin**.
3. Buat project Vercel **kedua** dari repositori yang sama, atur **Root Directory = `bpoin`**. Hasilnya = aplikasi **BPOIN** siswa (mis. `bpoin-sekolah.vercel.app`; domain sendiri bisa ditambah di *Settings → Domains*).

**Cara B, satu situs:** deploy folder ini apa adanya. Kasir di `https://nama.vercel.app/`, siswa di `https://nama.vercel.app/bpoin/`.

**Tanpa GitHub:** Cloudflare Pages ("Upload assets") atau Netlify Drop (app.netlify.com/drop) menerima unggah folder langsung. Lakukan sekali untuk folder utama dan sekali untuk folder `bpoin`.

Setelah online, buka di Chrome Android → **Tambahkan ke layar utama**. Pemindai kamera memerlukan HTTPS (otomatis di Vercel).
Setiap kali mengubah file, deploy ulang; service worker memakai *network-first* sehingga versi terbaru langsung terpakai.

## 4. Operasional harian
1. Login Admin → tambah produk, supplier, barang masuk, hadiah, dan atur poin (menu **Poin & Hadiah**).
2. **Nilai poin** (penting, putuskan kebijakan sekolah): *Belanja Rp ... = dapat 1 poin* (default Rp1.000) dan *Nilai 1 poin saat dipakai bayar* (default **Rp100**). Poin hanya diberikan untuk bagian yang dibayar uang.
3. Kasir login, scan QR / ketik NIS, pilih barang, pilih **metode pembayaran**, tekan BAYAR.

### Metode pembayaran di Kasir
| Metode | Keterangan |
|---|---|
| Tunai | Isi "uang diterima" bila ingin kembalian otomatis. |
| QRIS | Dicatat sebagai QRIS; kasir memastikan dana masuk (verifikasi **manual**). |
| Transfer | Sama seperti QRIS (verifikasi manual). |
| Poin | Lunas dengan poin. Anggota yang sudah memakai aplikasi wajib mengetik **PIN** (terkunci 15 menit setelah 5 kali salah). |
| Campur | Pilih Tunai/QRIS/Transfer lalu isi kolom "Bayar sebagian pakai poin" (tombol Maks). |

Integrasi QRIS otomatis (konfirmasi pembayaran real-time) membutuhkan penyedia pembayaran (mis. Midtrans/Xendit) dan fungsi server; belum termasuk di versi ini.

## 5. Siswa/guru yang belum memakai aplikasi: cetak kartu QR
1. Admin buka menu **Siswa**. Tambah satu per satu (kosongkan PIN) atau **impor CSV** (`nis,nama,kelas,jenis`).
2. Filter **Belum pakai aplikasi** → **Cetak semua hasil filter** (atau centang beberapa orang → *Cetak kartu terpilih*, atau tombol **Kartu QR** per orang).
3. Cetak di kertas A4 (10 kartu/lembar), potong, laminating. Isi kolom alamat aplikasi bila ingin tercetak di kartu.
4. Kasir memindai kartu seperti QR biasa. Poin tetap terkumpul dan bisa dipakai membayar (tanpa PIN, karena kartu fisik dianggap bukti).
5. Kapan saja pemilik kartu ingin memakai aplikasi: **Daftar** di BPOIN dengan NIS yang sama + **Kode Aktivasi** yang tercetak di kartu, lalu buat PIN. Poin tidak hilang.
6. Kartu hilang: tombol **Reset QR** (QR lama langsung tidak berlaku, cetak kartu baru).
Kartu hanya dicetak oleh Admin.

## 6. Aplikasi BPOIN (siswa)
Beranda (poin, level Bronze/Silver/Gold dari total belanja, banner, menu cepat, hadiah, transaksi terakhir), Hadiah, **QR Saya** (tombol tengah), Riwayat (belanja dan poin), Profil. Data diperbarui otomatis tiap 20 detik dan saat aplikasi dibuka kembali.
Batas level ada di bagian atas skrip `bpoin/index.html` (`LEVELS`).
Mode Preview: NIS `12345`, PIN `1234`.

## 7. Keamanan
- PIN disimpan sebagai hash bcrypt di tabel terpisah yang tidak bisa dibaca kasir maupun lewat API. QR hanya berisi token acak.
- Transaksi, stok, poin, dan pengecekan PIN dilakukan atomik di fungsi PostgreSQL.
- Batasi akses dashboard Supabase dan aktifkan MFA untuk Admin.
- Uji alur kasir (stok habis, PIN salah, bayar poin, bayar campur, cetak struk) dengan data uji sebelum dipakai sungguhan.

## Catatan
- Pembayaran poin lewat QR/kartu tanpa PIN berlaku untuk anggota "kartu saja". Jika ingin PIN selalu wajib, anggota harus mengaktifkan aplikasinya dulu.
- Penukaran hadiah tetap dilakukan petugas lewat menu **Poin & Hadiah**.

## 8. Pendaftaran BPOIN: NIK + No. HP, notifikasi, bantuan (V3)
- Pendaftaran BPOIN wajib **NIK 16 digit** dan **No. HP** (08xx / +62). NIK disimpan sebagai hash di tabel tertutup (tidak bisa dibaca lewat API); Admin hanya melihat 4 digit terakhir dan No. HP di menu **Siswa & Guru** (kolom "HP / NIK"). Satu NIK hanya untuk satu akun. Akun lama diminta melengkapi data saat membuka aplikasi.
- Di aplikasi siswa: ikon **lonceng** (notifikasi: pengumuman Admin + poin masuk/keluar, dengan penanda belum dibaca) dan tombol **Bantuan** (tanya-jawab + tombol chat WhatsApp Admin).
- Admin mengatur WhatsApp, catatan bantuan, dan mengirim pengumuman di **Pengaturan → Bantuan & notifikasi untuk aplikasi BPOIN**.
- Tampilan Kasir/Admin kini memakai sidebar gelap + dashboard bergaya contoh (omzet hari ini, stok menipis, metode bayar), dan halaman login baru. "Lupa password?" mengirim tautan reset lewat Supabase Auth (tambahkan alamat situs Anda di Authentication → URL Configuration → Site URL / Redirect URLs).

## 9. Akun staf, akses jabatan, identitas aplikasi (V4)
**Pasang Edge Function (sekali saja)** — dibutuhkan agar Admin bisa menambah/ubah/hapus akun dari web Kasir, karena membuat akun login butuh kunci rahasia yang hanya boleh ada di server.
1. Jalankan `migration-v4.sql` di SQL Editor.
2. Supabase Dashboard → **Edge Functions → Deploy a new function → Via Editor**, beri nama persis `admin-users`, tempel seluruh isi `supabase/functions/admin-users/index.ts`, lalu **Deploy**. (Lewat CLI: `supabase functions deploy admin-users`.) Biarkan opsi *Verify JWT* menyala. Kunci `SUPABASE_SERVICE_ROLE_KEY` otomatis tersedia di dalam fungsi; jangan disalin ke mana pun.
3. Login sebagai Admin pertama (yang dibuat lewat SQL di Bagian 1), buka **Master Aplikasi → Akun Pengguna → + Tambah Akun**.

**Menu Master Aplikasi (khusus Admin)**
- **Akun Pengguna**: tambah username untuk Kasir / Kepala Gudang / Admin; tombol **Edit**, **Reset password**, **Hapus**. Akun yang sudah punya riwayat transaksi tidak bisa dihapus; pilih Edit → hilangkan centang *Akun aktif* agar tidak bisa login. Admin tidak bisa menghapus/menonaktifkan/menurunkan dirinya sendiri, dan minimal 1 Admin aktif harus ada.
- **Akses Jabatan**: centang menu (Dashboard, Kasir, Produk, Pembelian, Laporan) untuk Kepala Gudang dan Kasir. Aturan ini ditegakkan juga di database (RLS), bukan hanya menyembunyikan menu. Poin & Hadiah, Siswa & Guru, dan Master Aplikasi selalu khusus Admin. Bawaan: Kasir = Kasir + Laporan; Kepala Gudang = Dashboard + Produk + Pembelian.
- **Identitas Aplikasi**: ubah nama, logo, dan **maskot**. Tampil di Kasir (bilah atas, halaman masuk, dashboard) dan di aplikasi BPOIN.
- **Pengaturan**: struk, bantuan BPOIN, pengumuman.
- Di pojok kanan atas ada menu akun: **Ganti Password** dan **Keluar**.

**Cara login staf**: isi *Username* (mis. `kasir1`) atau email lengkap. Username diubah otomatis menjadi `kasir1@kantin.local` di Supabase Auth (alamat palsu, tidak menerima email), jadi **Lupa password?** tidak berlaku untuk username; minta Admin memakai **Reset password**. Jika Supabase Anda menolak domain `.local`, ganti konstanta `AUTH_DOMAIN` di `index.html` dan `AUTH_DOMAIN` di `supabase/functions/admin-users/index.ts` dengan domain yang valid milik Anda (nilai keduanya harus sama), lalu deploy ulang fungsi.
