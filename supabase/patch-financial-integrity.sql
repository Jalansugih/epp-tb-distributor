-- ============================================================================
-- patch-financial-integrity.sql
-- Jalankan SETELAH patch-audit-fixes.sql. Aman dijalankan berulang kali.
--
-- MASALAH: semua tabel transaksi berbentuk jsonb dan RLS hanya mengecek organisasi + user aktif.
-- Akibatnya User biasa bisa lewat API langsung mengubah faktur (total, item), menandai faktur/piutang/
-- hutang "Paid" tanpa pembayaran, atau mengubah/menimpa pembayaran yang sudah tercatat.
--
-- PERBAIKAN (hanya untuk non-Admin; Admin dan sesi tanpa JWT seperti SQL Editor/service role tetap bebas):
--  1. Pembayaran (payments, supplier_payments) bersifat append-only: baris yang sudah ada tidak boleh diubah.
--     Replay persis sama dari antrean offline (upsert idempoten) tetap diterima.
--  2. Pembayaran ke faktur yang sudah dibatalkan atau melebihi sisa tagihan ditolak.
--  3. Field inti dokumen dibekukan setelah dibuat: kode, tanggal, pihak, item, subtotal, pajak, total.
--     Non-Admin juga tidak boleh membatalkan (status Cancelled); itu jalur Admin.
--  4. Status bayar (paid / remaining / paymentStatus) pada faktur, piutang, faktur beli, dan hutang
--     DITURUNKAN SERVER dari baris pembayaran. Angka kiriman klien diabaikan. Hasilnya benar untuk
--     urutan kiriman apa pun (pembayaran dulu atau faktur dulu), karena setiap pembayaran baru juga
--     menghitung ulang dokumen terkait.
--
-- SEBELUM DIPASANG di data produksi, jalankan sebagai Admin:  select * from public.fin_paid_mismatches();
-- Baris yang tampil = dokumen yang angka bayarnya tidak didukung baris pembayaran (mis. saldo awal hasil
-- impor). Rapikan dulu (catat pembayarannya atau koreksi), kalau tidak angkanya akan direset ke total
-- pembayaran saat dokumen itu disentuh non-Admin.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Pembantu
-- ---------------------------------------------------------------------------

-- true untuk Admin perusahaan dan untuk sesi tanpa JWT (SQL Editor, migrasi, service role).
create or replace function public._fin_privileged()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select auth.uid() is null or public.is_admin();
$$;

create or replace function public._fin_num(p jsonb, k text)
returns numeric
language sql
immutable
as $$
  select coalesce(nullif(p->>k, '')::numeric, 0);
$$;

-- Nama field pertama yang berubah antara dua dokumen, atau null bila tidak ada.
create or replace function public._fin_changed_key(p_old jsonb, p_new jsonb, p_keys text[])
returns text
language sql
immutable
as $$
  select k from unnest(p_keys) as k where (p_old -> k) is distinct from (p_new -> k) limit 1;
$$;

-- Total pembayaran penjualan untuk satu nomor faktur.
create or replace function public.fin_sales_paid(p_org uuid, p_invoice_no text, p_exclude_id text default null)
returns numeric
language sql
security definer
set search_path = public
as $$
  select coalesce(sum(public._fin_num(data, 'amount')), 0)
    from public.payments
   where organization_id = p_org
     and data->>'invoiceNo' = p_invoice_no
     and coalesce(data->>'status', '') <> 'Voided'
     and (p_exclude_id is null or id <> p_exclude_id);
$$;

-- Total pembayaran supplier untuk sekumpulan nomor faktur (kode internal / nomor faktur supplier).
create or replace function public.fin_purchase_paid(p_org uuid, p_keys text[], p_exclude_id text default null)
returns numeric
language sql
security definer
set search_path = public
as $$
  select coalesce(sum(public._fin_num(data, 'amount')), 0)
    from public.supplier_payments
   where organization_id = p_org
     and (data->>'invoice' = any(p_keys) or data->>'invoiceNo' = any(p_keys))
     and coalesce(data->>'status', '') <> 'Voided'
     and (p_exclude_id is null or id <> p_exclude_id);
$$;

-- ---------------------------------------------------------------------------
-- Penurunan status bayar (satu sumber kebenaran, dipakai trigger dan penyegaran)
-- ---------------------------------------------------------------------------

create or replace function public.fin_patch_sales_invoice(p_org uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total numeric := public._fin_num(p_data, 'totalAmount');
  v_paid  numeric := public.fin_sales_paid(p_org, p_data->>'code');
  v_rem   numeric := greatest(0, v_total - v_paid);
begin
  return p_data || jsonb_build_object(
    'paidAmount', v_paid,
    'remainingAmount', v_rem,
    'paymentStatus', case when v_paid <= 0 then 'Unpaid' when v_rem <= 0 then 'Paid' else 'Partial' end
  ) || case when p_data->>'status' = 'Paid' and v_rem > 0 then '{"status":"Issued"}'::jsonb else '{}'::jsonb end;
end;
$$;

create or replace function public.fin_patch_receivable(p_org uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total  numeric := public._fin_num(p_data, 'total');
  v_paid   numeric := public.fin_sales_paid(p_org, p_data->>'invoiceNo');
  v_rem    numeric := greatest(0, v_total - v_paid);
  v_status text    := coalesce(p_data->>'status', 'Unpaid');
begin
  v_status := case
    when v_paid <= 0 then case when v_status in ('Paid', 'Partial') then 'Unpaid' else v_status end
    when v_rem <= 0 then 'Paid'
    else 'Partial'
  end;
  return p_data || jsonb_build_object(
    'paid', v_paid, 'paidAmount', v_paid,
    'outstanding', v_rem, 'remainingAmount', v_rem,
    'status', v_status
  );
end;
$$;

create or replace function public.fin_patch_purchase_invoice(p_org uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total numeric := public._fin_num(p_data, 'totalAmount');
  v_paid  numeric := public.fin_purchase_paid(
                       p_org, array[p_data->>'code', coalesce(nullif(p_data->>'supplierInvoiceNo', ''), p_data->>'code')]);
  v_rem   numeric := greatest(0, v_total - v_paid);
  v_ps    text    := coalesce(p_data->>'paymentStatus', 'Unpaid');
begin
  v_ps := case
    when v_paid <= 0 then case when v_ps in ('Paid', 'Partially Paid') then 'Unpaid' else v_ps end
    when v_rem <= 0 then 'Paid'
    else 'Partially Paid'
  end;
  return p_data || jsonb_build_object('paidAmount', v_paid, 'remainingAmount', v_rem, 'paymentStatus', v_ps)
    || case when p_data->>'status' = 'Paid' and v_rem > 0 then '{"status":"Issued"}'::jsonb else '{}'::jsonb end;
end;
$$;

create or replace function public.fin_patch_payable(p_org uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total  numeric := public._fin_num(p_data, 'total');
  v_paid   numeric := public.fin_purchase_paid(p_org, array[p_data->>'invoiceNo']);
  v_rem    numeric := greatest(0, v_total - v_paid);
  v_status text    := coalesce(p_data->>'status', 'Unpaid');
begin
  v_status := case
    when v_paid <= 0 then case when v_status in ('Paid', 'Partially Paid') then 'Unpaid' else v_status end
    when v_rem <= 0 then 'Paid'
    else 'Partially Paid'
  end;
  return p_data || jsonb_build_object(
    'paid', v_paid, 'paidAmount', v_paid,
    'outstanding', v_rem, 'remainingAmount', v_rem,
    'status', v_status
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Trigger dokumen: faktur, piutang, faktur beli, hutang (hanya non-Admin)
-- ---------------------------------------------------------------------------

create or replace function public.trg_fin_sales_invoice()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_key text;
begin
  if public._fin_privileged() then return new; end if;

  if tg_op = 'UPDATE' then
    if coalesce(old.data->>'status', '') = 'Cancelled' then
      if new.data is distinct from old.data then
        raise exception 'DOKUMEN_DIBATALKAN_TIDAK_BOLEH_DIUBAH: faktur % sudah dibatalkan', old.data->>'code' using errcode = '42501';
      end if;
      return new;
    end if;
    v_key := public._fin_changed_key(old.data, new.data,
      array['code','soCode','date','dueDate','customerId','items','subtotal','taxAmount','totalAmount','cogsAmount']);
    if v_key is not null then
      raise exception 'FIELD_FAKTUR_TERKUNCI: % tidak boleh diubah setelah faktur terbit (hanya Admin)', v_key using errcode = '42501';
    end if;
  end if;

  if coalesce(new.data->>'status', '') = 'Cancelled' and (tg_op = 'INSERT' or coalesce(old.data->>'status', '') <> 'Cancelled') then
    raise exception 'PEMBATALAN_HANYA_ADMIN: faktur hanya dapat dibatalkan oleh Admin' using errcode = '42501';
  end if;

  new.data := public.fin_patch_sales_invoice(new.organization_id, new.data);
  return new;
end;
$$;

create or replace function public.trg_fin_receivable()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_key text;
begin
  if public._fin_privileged() then return new; end if;

  if tg_op = 'UPDATE' then
    if coalesce(old.data->>'status', '') = 'Cancelled' then
      if new.data is distinct from old.data then
        raise exception 'DOKUMEN_DIBATALKAN_TIDAK_BOLEH_DIUBAH: piutang % sudah ditutup', old.data->>'invoiceNo' using errcode = '42501';
      end if;
      return new;
    end if;
    v_key := public._fin_changed_key(old.data, new.data,
      array['invoiceNo','total','amount','customerId','invoiceDate','dueDate']);
    if v_key is not null then
      raise exception 'FIELD_PIUTANG_TERKUNCI: % tidak boleh diubah (hanya Admin)', v_key using errcode = '42501';
    end if;
  end if;

  if coalesce(new.data->>'status', '') = 'Cancelled' and (tg_op = 'INSERT' or coalesce(old.data->>'status', '') <> 'Cancelled') then
    raise exception 'PEMBATALAN_HANYA_ADMIN: piutang hanya dapat ditutup oleh Admin' using errcode = '42501';
  end if;

  new.data := public.fin_patch_receivable(new.organization_id, new.data);
  return new;
end;
$$;

create or replace function public.trg_fin_purchase_invoice()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_key text;
begin
  if public._fin_privileged() then return new; end if;

  if tg_op = 'UPDATE' then
    if coalesce(old.data->>'status', '') = 'Cancelled' then
      if new.data is distinct from old.data then
        raise exception 'DOKUMEN_DIBATALKAN_TIDAK_BOLEH_DIUBAH: faktur beli % sudah dibatalkan', old.data->>'code' using errcode = '42501';
      end if;
      return new;
    end if;
    v_key := public._fin_changed_key(old.data, new.data,
      array['code','poCode','supplierInvoiceNo','date','dueDate','supplierId','items','subtotal','taxAmount','totalAmount']);
    if v_key is not null then
      raise exception 'FIELD_FAKTUR_BELI_TERKUNCI: % tidak boleh diubah setelah faktur terbit (hanya Admin)', v_key using errcode = '42501';
    end if;
  end if;

  if coalesce(new.data->>'status', '') = 'Cancelled' and (tg_op = 'INSERT' or coalesce(old.data->>'status', '') <> 'Cancelled') then
    raise exception 'PEMBATALAN_HANYA_ADMIN: faktur beli hanya dapat dibatalkan oleh Admin' using errcode = '42501';
  end if;

  new.data := public.fin_patch_purchase_invoice(new.organization_id, new.data);
  return new;
end;
$$;

create or replace function public.trg_fin_payable()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_key text;
begin
  if public._fin_privileged() then return new; end if;

  if tg_op = 'UPDATE' then
    if coalesce(old.data->>'status', '') = 'Cancelled' then
      if new.data is distinct from old.data then
        raise exception 'DOKUMEN_DIBATALKAN_TIDAK_BOLEH_DIUBAH: hutang % sudah ditutup', old.data->>'invoiceNo' using errcode = '42501';
      end if;
      return new;
    end if;
    v_key := public._fin_changed_key(old.data, new.data,
      array['invoiceNo','poCode','total','amount','supplierId','invoiceDate','dueDate']);
    if v_key is not null then
      raise exception 'FIELD_HUTANG_TERKUNCI: % tidak boleh diubah (hanya Admin)', v_key using errcode = '42501';
    end if;
  end if;

  if coalesce(new.data->>'status', '') = 'Cancelled' and (tg_op = 'INSERT' or coalesce(old.data->>'status', '') <> 'Cancelled') then
    raise exception 'PEMBATALAN_HANYA_ADMIN: hutang hanya dapat ditutup oleh Admin' using errcode = '42501';
  end if;

  new.data := public.fin_patch_payable(new.organization_id, new.data);
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Trigger pembayaran: append-only + validasi (non-Admin), lalu penyegaran dokumen terkait (semua peran)
-- ---------------------------------------------------------------------------

create or replace function public.trg_fin_sales_payment_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_amount numeric := public._fin_num(new.data, 'amount');
  v_inv    record;
  v_others numeric;
begin
  if public._fin_privileged() then return new; end if;

  if tg_op = 'UPDATE' then
    -- Upsert ulang yang persis sama (replay antrean offline) diterima; selain itu ditolak.
    if new.data is distinct from old.data or new.organization_id is distinct from old.organization_id then
      raise exception 'PEMBAYARAN_TIDAK_BOLEH_DIUBAH: pembayaran yang sudah tercatat hanya bisa dikoreksi Admin' using errcode = '42501';
    end if;
    return new;
  end if;

  if coalesce(new.data->>'status', '') = 'Voided' then
    raise exception 'PEMBATALAN_HANYA_ADMIN: pembayaran hanya dapat dibatalkan oleh Admin' using errcode = '42501';
  end if;
  if v_amount <= 0 then
    raise exception 'PEMBAYARAN_JUMLAH_TIDAK_VALID: jumlah harus lebih besar dari 0' using errcode = '23514';
  end if;

  select data into v_inv from public.invoices
   where organization_id = new.organization_id and data->>'code' = new.data->>'invoiceNo'
   limit 1;
  if found then
    if coalesce(v_inv.data->>'status', '') = 'Cancelled' then
      raise exception 'FAKTUR_DIBATALKAN: faktur % tidak dapat menerima pembayaran', new.data->>'invoiceNo' using errcode = '23514';
    end if;
    v_others := public.fin_sales_paid(new.organization_id, new.data->>'invoiceNo', new.id);
    if v_others + v_amount > public._fin_num(v_inv.data, 'totalAmount') + 1 then
      raise exception 'PEMBAYARAN_MELEBIHI_SISA: pembayaran melebihi sisa tagihan faktur %', new.data->>'invoiceNo' using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;

create or replace function public.trg_fin_purchase_payment_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_amount numeric := public._fin_num(new.data, 'amount');
  v_ap     record;
  v_others numeric;
  v_keys   text[] := array[new.data->>'invoice', new.data->>'invoiceNo'];
begin
  if public._fin_privileged() then return new; end if;

  if tg_op = 'UPDATE' then
    if new.data is distinct from old.data or new.organization_id is distinct from old.organization_id then
      raise exception 'PEMBAYARAN_TIDAK_BOLEH_DIUBAH: pembayaran yang sudah tercatat hanya bisa dikoreksi Admin' using errcode = '42501';
    end if;
    return new;
  end if;

  if coalesce(new.data->>'status', '') = 'Voided' then
    raise exception 'PEMBATALAN_HANYA_ADMIN: pembayaran hanya dapat dibatalkan oleh Admin' using errcode = '42501';
  end if;
  if v_amount <= 0 then
    raise exception 'PEMBAYARAN_JUMLAH_TIDAK_VALID: jumlah harus lebih besar dari 0' using errcode = '23514';
  end if;

  select data into v_ap from public.payables
   where organization_id = new.organization_id and data->>'invoiceNo' = any(v_keys)
   limit 1;
  if found then
    if coalesce(v_ap.data->>'status', '') = 'Cancelled' then
      raise exception 'FAKTUR_DIBATALKAN: faktur % tidak dapat menerima pembayaran', v_ap.data->>'invoiceNo' using errcode = '23514';
    end if;
    v_others := public.fin_purchase_paid(new.organization_id, array[v_ap.data->>'invoiceNo'], new.id);
    if v_others + v_amount > public._fin_num(v_ap.data, 'total') + 1 then
      raise exception 'PEMBAYARAN_MELEBIHI_SISA: pembayaran melebihi sisa hutang faktur %', v_ap.data->>'invoiceNo' using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;

-- Hitung ulang faktur + piutang untuk satu nomor faktur penjualan. Dokumen yang dibatalkan dilewati.
create or replace function public.fin_refresh_sales(p_org uuid, p_invoice_no text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_invoice_no is null then return; end if;
  update public.invoices i
     set data = public.fin_patch_sales_invoice(i.organization_id, i.data)
   where i.organization_id = p_org and i.data->>'code' = p_invoice_no
     and coalesce(i.data->>'status', '') <> 'Cancelled';
  update public.receivables r
     set data = public.fin_patch_receivable(r.organization_id, r.data)
   where r.organization_id = p_org and r.data->>'invoiceNo' = p_invoice_no
     and coalesce(r.data->>'status', '') <> 'Cancelled';
end;
$$;

create or replace function public.fin_refresh_purchase(p_org uuid, p_keys text[])
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.purchase_invoices i
     set data = public.fin_patch_purchase_invoice(i.organization_id, i.data)
   where i.organization_id = p_org
     and (i.data->>'code' = any(p_keys) or i.data->>'supplierInvoiceNo' = any(p_keys))
     and coalesce(i.data->>'status', '') <> 'Cancelled';
  update public.payables a
     set data = public.fin_patch_payable(a.organization_id, a.data)
   where a.organization_id = p_org and a.data->>'invoiceNo' = any(p_keys)
     and coalesce(a.data->>'status', '') <> 'Cancelled';
end;
$$;

create or replace function public.trg_fin_sales_payment_after()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'DELETE' then
    perform public.fin_refresh_sales(old.organization_id, old.data->>'invoiceNo');
    return old;
  end if;
  perform public.fin_refresh_sales(new.organization_id, new.data->>'invoiceNo');
  if tg_op = 'UPDATE' and (old.data->>'invoiceNo') is distinct from (new.data->>'invoiceNo') then
    perform public.fin_refresh_sales(old.organization_id, old.data->>'invoiceNo');
  end if;
  return new;
end;
$$;

create or replace function public.trg_fin_purchase_payment_after()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'DELETE' then
    perform public.fin_refresh_purchase(old.organization_id, array[old.data->>'invoice', old.data->>'invoiceNo']);
    return old;
  end if;
  perform public.fin_refresh_purchase(new.organization_id, array[new.data->>'invoice', new.data->>'invoiceNo']);
  if tg_op = 'UPDATE' then
    perform public.fin_refresh_purchase(old.organization_id, array[old.data->>'invoice', old.data->>'invoiceNo']);
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pasang trigger
-- ---------------------------------------------------------------------------

drop trigger if exists trg_fin_sales_invoice on public.invoices;
create trigger trg_fin_sales_invoice before insert or update on public.invoices
  for each row execute function public.trg_fin_sales_invoice();

drop trigger if exists trg_fin_receivable on public.receivables;
create trigger trg_fin_receivable before insert or update on public.receivables
  for each row execute function public.trg_fin_receivable();

drop trigger if exists trg_fin_purchase_invoice on public.purchase_invoices;
create trigger trg_fin_purchase_invoice before insert or update on public.purchase_invoices
  for each row execute function public.trg_fin_purchase_invoice();

drop trigger if exists trg_fin_payable on public.payables;
create trigger trg_fin_payable before insert or update on public.payables
  for each row execute function public.trg_fin_payable();

drop trigger if exists trg_fin_sales_payment_guard on public.payments;
create trigger trg_fin_sales_payment_guard before insert or update on public.payments
  for each row execute function public.trg_fin_sales_payment_guard();

drop trigger if exists trg_fin_sales_payment_after on public.payments;
create trigger trg_fin_sales_payment_after after insert or update or delete on public.payments
  for each row execute function public.trg_fin_sales_payment_after();

drop trigger if exists trg_fin_purchase_payment_guard on public.supplier_payments;
create trigger trg_fin_purchase_payment_guard before insert or update on public.supplier_payments
  for each row execute function public.trg_fin_purchase_payment_guard();

drop trigger if exists trg_fin_purchase_payment_after on public.supplier_payments;
create trigger trg_fin_purchase_payment_after after insert or update or delete on public.supplier_payments
  for each row execute function public.trg_fin_purchase_payment_after();

-- ---------------------------------------------------------------------------
-- Diagnostik (Admin): dokumen yang angka bayarnya tidak sama dengan total baris pembayaran
-- ---------------------------------------------------------------------------

create or replace function public.fin_paid_mismatches()
returns table (kind text, doc_no text, stored_paid numeric, derived_paid numeric)
language plpgsql
security definer
set search_path = public
as $$
declare v_org uuid := public.current_org_id();
begin
  if not public._fin_privileged() then raise exception 'ADMIN_ONLY'; end if;
  return query
  select 'invoices'::text, i.data->>'code', public._fin_num(i.data, 'paidAmount'), public.fin_sales_paid(i.organization_id, i.data->>'code')
    from public.invoices i
   where (v_org is null or i.organization_id = v_org) and coalesce(i.data->>'status', '') <> 'Cancelled'
     and public._fin_num(i.data, 'paidAmount') <> public.fin_sales_paid(i.organization_id, i.data->>'code')
  union all
  select 'receivables', r.data->>'invoiceNo', public._fin_num(r.data, 'paidAmount'), public.fin_sales_paid(r.organization_id, r.data->>'invoiceNo')
    from public.receivables r
   where (v_org is null or r.organization_id = v_org) and coalesce(r.data->>'status', '') <> 'Cancelled'
     and public._fin_num(r.data, 'paidAmount') <> public.fin_sales_paid(r.organization_id, r.data->>'invoiceNo')
  union all
  select 'purchase_invoices', p.data->>'code', public._fin_num(p.data, 'paidAmount'),
         public.fin_purchase_paid(p.organization_id, array[p.data->>'code', coalesce(nullif(p.data->>'supplierInvoiceNo', ''), p.data->>'code')])
    from public.purchase_invoices p
   where (v_org is null or p.organization_id = v_org) and coalesce(p.data->>'status', '') <> 'Cancelled'
     and public._fin_num(p.data, 'paidAmount') <>
         public.fin_purchase_paid(p.organization_id, array[p.data->>'code', coalesce(nullif(p.data->>'supplierInvoiceNo', ''), p.data->>'code')])
  union all
  select 'payables', a.data->>'invoiceNo', public._fin_num(a.data, 'paidAmount'), public.fin_purchase_paid(a.organization_id, array[a.data->>'invoiceNo'])
    from public.payables a
   where (v_org is null or a.organization_id = v_org) and coalesce(a.data->>'status', '') <> 'Cancelled'
     and public._fin_num(a.data, 'paidAmount') <> public.fin_purchase_paid(a.organization_id, array[a.data->>'invoiceNo'])
  order by 1, 2;
end;
$$;

-- Fungsi internal: tidak untuk dipanggil langsung dari klien. Hanya diagnostik Admin yang dibuka.
revoke all on function public._fin_privileged() from public, anon;
revoke all on function public.fin_sales_paid(uuid, text, text) from public, anon, authenticated;
revoke all on function public.fin_purchase_paid(uuid, text[], text) from public, anon, authenticated;
revoke all on function public.fin_patch_sales_invoice(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.fin_patch_receivable(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.fin_patch_purchase_invoice(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.fin_patch_payable(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.fin_refresh_sales(uuid, text) from public, anon, authenticated;
revoke all on function public.fin_refresh_purchase(uuid, text[]) from public, anon, authenticated;
revoke all on function public.fin_paid_mismatches() from public, anon;
grant execute on function public.fin_paid_mismatches() to authenticated;

-- ---------------------------------------------------------------------------
-- Pembatalan pembayaran (khusus Admin)
-- Baris pembayaran TIDAK dihapus: ditandai status 'Voided' + alasan + waktu + siapa, sehingga jejak audit
-- utuh. Jurnal pembayaran dibalik dengan jurnal pembalik. Pembayaran Voided tidak lagi dihitung, jadi
-- faktur/piutang/hutang otomatis kembali terbuka (trigger penyegaran di atas). Setelah itu faktur yang
-- salah dapat dibatalkan lalu diterbitkan ulang. Idempoten: membatalkan yang sudah Voided tidak berefek.
-- ---------------------------------------------------------------------------
create or replace function public.void_payment(p_kind text, p_payment_id text, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid;
  v_doc jsonb;
  v_ref_type text;
  v_voucher text;
  v_entry_id uuid;
  v_new_entry uuid;
  v_line record;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if not public.is_active_user() then raise exception 'USER_NOT_ACTIVE'; end if;
  if not public.is_admin() then raise exception 'PAYMENT_VOID_ADMIN_ONLY'; end if;
  v_org := public.current_org_id();
  if v_org is null then raise exception 'ORGANIZATION_REQUIRED'; end if;
  if nullif(trim(coalesce(p_payment_id, '')), '') is null
     or nullif(trim(coalesce(p_reason, '')), '') is null
     or char_length(p_reason) > 500 then
    raise exception 'PAYMENT_VOID_FIELDS_INVALID';
  end if;

  if p_kind = 'sales' then
    v_ref_type := 'sales_payment';
    select data into v_doc from public.payments where organization_id = v_org and id = p_payment_id for update;
  elsif p_kind = 'purchase' then
    v_ref_type := 'supplier_payment';
    select data into v_doc from public.supplier_payments where organization_id = v_org and id = p_payment_id for update;
  else
    raise exception 'PAYMENT_KIND_INVALID';
  end if;
  if v_doc is null then raise exception 'PAYMENT_NOT_FOUND'; end if;
  if v_doc->>'status' = 'Voided' then return; end if;

  -- Jurnal pembalik (hanya bila jurnal pembayaran sudah ada; sekali saja)
  select id into v_entry_id from public.journal_entries
   where organization_id = v_org and reference_type = v_ref_type and reference_id = p_payment_id;
  if v_entry_id is not null and not exists (
    select 1 from public.journal_entries
     where organization_id = v_org and reference_type = 'payment_void' and reference_id = p_kind || ':' || p_payment_id
  ) then
    v_voucher := 'JU-VOID-' || upper(p_kind) || '-' || p_payment_id;
    insert into public.journal_entries
      (organization_id, voucher_no, date, description, reference_type, reference_id, reference_no, created_by)
    values (v_org, v_voucher, current_date,
      'Pembatalan pembayaran ' || coalesce(v_doc->>'code', v_doc->>'paymentNumber', p_payment_id) || ': ' || trim(p_reason),
      'payment_void', p_kind || ':' || p_payment_id,
      coalesce(v_doc->>'code', v_doc->>'paymentNumber', p_payment_id), auth.uid())
    returning id into v_new_entry;
    for v_line in
      select account_code, account_name, debit, credit from public.journal_lines where journal_entry_id = v_entry_id
    loop
      insert into public.journal_lines (journal_entry_id, account_code, account_name, debit, credit)
      values (v_new_entry, v_line.account_code, v_line.account_name, v_line.credit, v_line.debit);
    end loop;
  end if;

  v_doc := v_doc || jsonb_build_object(
    'status', 'Voided',
    'voidReason', trim(p_reason),
    'voidedAt', to_jsonb(now()),
    'voidedBy', to_jsonb(auth.uid())
  );
  -- Trigger AFTER pada tabel pembayaran menghitung ulang faktur + piutang/hutang di transaksi yang sama.
  if p_kind = 'sales' then
    update public.payments set data = v_doc where organization_id = v_org and id = p_payment_id;
  else
    update public.supplier_payments set data = v_doc where organization_id = v_org and id = p_payment_id;
  end if;
end;
$$;
revoke all on function public.void_payment(text, text, text) from public, anon;
grant execute on function public.void_payment(text, text, text) to authenticated;
