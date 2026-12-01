# Catatan perbaikan audit (putaran 3)

Diverifikasi: `tsc --noEmit` lolos, 175 test (vitest) lulus, `vite build` berhasil, semua test SQL (10, 11, 20, 30, 40, 50, 60, 70) lulus di PostgreSQL 16.

## #2 Gagal load data tampil seperti "tidak ada data"
- `fetchTable` (`src/lib/db.ts`) tidak lagi mengembalikan `[]` untuk galat server (RLS, 5xx). Ia melempar galat; hanya galat jaringan yang jatuh ke cache offline.
  Efek samping baik: rollback stok `onStockSaveRejected` tidak lagi bisa mengosongkan daftar produk saat server menolak.
- `AppContext` punya `loadError` dan `retryLoadData`. Banner merah `LoadErrorBanner` + tombol "Coba lagi" tampil; status bar menulis "Gagal memuat data" (dulu tetap "Supabase Connected").
- Koreksi laporan awal: `mockData.ts` isinya array kosong semua, jadi data demo TIDAK pernah tampil saat gagal; masalahnya layar kosong tanpa tanda galat.
- Test: `db.fetchTable.test.ts` (galat dilempar), `LoadErrorBanner.test.tsx`.

## #4 Policy lintas-tenant
- `schema.sql` tidak lagi membuat `allow_authenticated_*` (hanya cek `auth.role()`, tanpa batas organisasi). RLS aktif tanpa policy = tolak semua, sampai blok `active_*` membuat policy per organisasi. Terbukti: sebelum perbaikan, skrip yang berhenti setelah blok pertama meninggalkan policy bocor.
- `patch-audit-fixes.sql` ditutup dengan pengaman: membuang sisa policy itu dan menggagalkan patch bila ada policy tabel data tanpa `organization_id`.
- Urutan patch yang benar (bersih tanpa error): `schema, patch-security-integrity, patch-super-admin, patch-subscription, patch-profil, patch-audit-fixes, patch-financial-integrity`. `patch-plans-promos` sudah dilebur; catatan "error urutan bisa diabaikan" dihapus.
- Test baru: `tests/50-tenant-isolation.sql`.

## #3 Tabel transaksi bisa ditulis bebas oleh User biasa  (`patch-financial-integrity.sql`, OPT-IN)
Berlaku hanya untuk non-Admin. Admin dan sesi tanpa JWT (SQL Editor / service role) tetap bebas.
- Pembayaran (`payments`, `supplier_payments`) append-only; replay identik dari antrean offline tetap diterima.
- Pembayaran ke faktur dibatalkan atau melebihi sisa ditolak.
- Field inti faktur, piutang, faktur beli, hutang dibekukan (kode, tanggal, pihak, item, subtotal, pajak, total). Non-Admin tidak bisa membatalkan.
- `paidAmount / remainingAmount / paymentStatus` (dan padanannya di piutang/hutang) DITURUNKAN SERVER dari baris pembayaran; angka klien diabaikan. Konvergen untuk urutan kiriman apa pun, karena klien mengirim pembayaran dan faktur bersamaan (tidak berurutan).
- Diagnostik `select * from fin_paid_mismatches();` (Admin).
- Test baru: `tests/60-financial-integrity.sql` (14 skenario; test yang sama GAGAL tanpa patch).

### WAJIB sebelum dipasang di produksi
1. Jalankan `select * from fin_paid_mismatches();` sebagai Admin. Baris yang muncul = dokumen yang angka bayarnya tidak didukung baris pembayaran (mis. saldo awal hasil impor). Rapikan dulu, kalau tidak angkanya direset ke total pembayaran saat disentuh non-Admin.
2. Coba di staging dengan akun User biasa: catat faktur, bayar sebagian, bayar lunas, bayar offline lalu online.
3. Belum diuji end-to-end dengan Supabase sungguhan dan klien asli; yang teruji adalah trigger di PostgreSQL 16 dengan stub Supabase.

## #3b Salah input faktur: batalkan pembayaran (khusus Admin)
Alur untuk faktur yang sudah dibayar: **Batalkan pembayaran -> Batalkan faktur -> Terbitkan faktur baru.**
- Server: `void_payment(kind, id, alasan)` di `patch-financial-integrity.sql`. Admin-only, alasan wajib, atomik, idempoten.
  Baris pembayaran TIDAK dihapus: status `Voided` + alasan + waktu + siapa (jejak audit). Jurnal pembayaran dibalik dengan jurnal pembalik
  (`reference_type = 'payment_void'`). Faktur dan piutang/hutang dihitung ulang server; pembayaran Voided tidak lagi dihitung.
- `cancel_inventory_invoice` dan `validate_auto_journal` (di `patch-audit-fixes.sql`) kini mengabaikan pembayaran Voided; jurnal untuk pembayaran Voided ditolak.
  **Jalankan ulang `patch-audit-fixes.sql` lalu `patch-financial-integrity.sql`** (keduanya idempoten).
- Klien: tombol "Batalkan" (Admin) pada tab Pelunasan (Penjualan) dan Pembayaran (Pembelian); baris Voided dicoret dengan lencana "Dibatalkan" (alasan di tooltip).
  Setelah server membalas, faktur/piutang/hutang dimuat ulang dari server (bukan hitungan klien).
- Batasan: butuh koneksi (tidak masuk antrean offline) dan butuh Supabase (tanpa database akan menolak). Nota kredit belum ada.
- Test: `tests/70-void-payment.sql` (10 skenario) dan `AppContext.voidPayment.test.tsx` (6 skenario).

## Belum dikerjakan
Reset data atomik, kode undangan/rate limit, `strict` di tsconfig, security headers/CSP, font self-host, pemecahan bundle dan `AppContext`, `.env.example` / `seed.ts` / `.gitignore` (tidak ada di zip).
