-- Integritas finansial (patch-financial-integrity.sql). Dijalankan sebagai User biasa (bukan Admin).
-- Harapan: NOTICE 'OK 1' .. 'OK 14'.
grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;

create or replace function public._t_expect(p_sql text, p_expected text) returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'TEST_GAGAL: seharusnya ditolak (%): %', p_expected, p_sql;
exception when others then
  if sqlerrm like 'TEST_GAGAL%' then raise; end if;
  if sqlerrm not like p_expected || '%' then
    raise exception 'TEST_GAGAL: galat tidak sesuai. harapan % tetapi dapat: %', p_expected, sqlerrm;
  end if;
end $$;
grant execute on function public._t_expect(text, text) to authenticated;

do $$
declare
  ua uuid := gen_random_uuid(); uu uuid := gen_random_uuid();
  oa uuid; r jsonb; n int;
begin
  -- Perusahaan A: satu Admin dan satu User biasa (aktif).
  insert into auth.users (id, email, raw_user_meta_data) values (ua, 'fa@test.local', '{"full_name":"Admin F","org_name":"PT F"}');
  select organization_id into oa from public.profiles where id = ua;
  insert into auth.users (id, email, raw_user_meta_data) values (uu, 'fu@test.local', '{"full_name":"User F"}');
  update public.profiles set organization_id = oa, role = 'User', active = true where id = uu;

  -- Data awal (dibuat jalur Admin/superuser)
  insert into public.invoices (organization_id, id, data) values
    (oa, 'inv-1', '{"code":"INV-1","soCode":"SO-1","date":"2026-10-01","dueDate":"2026-10-30","customerId":"c1","items":[{"productId":"p1","qty":1}],"subtotal":900,"taxAmount":100,"totalAmount":1000,"cogsAmount":500,"paidAmount":0,"remainingAmount":1000,"paymentStatus":"Unpaid","status":"Issued"}');
  insert into public.receivables (organization_id, id, data) values
    (oa, 'ar-inv-1', '{"invoiceNo":"INV-1","customerId":"c1","invoiceDate":"2026-10-01","dueDate":"2026-10-30","total":1000,"amount":1000,"paid":0,"paidAmount":0,"outstanding":1000,"remainingAmount":1000,"status":"Unpaid"}');
  insert into public.purchase_invoices (organization_id, id, data) values
    (oa, 'pinv-1', '{"code":"PINV-1","poCode":"PO-1","supplierInvoiceNo":"SUP-77","date":"2026-10-01","dueDate":"2026-10-30","supplierId":"s1","items":[],"subtotal":2000,"taxAmount":0,"totalAmount":2000,"paidAmount":0,"remainingAmount":2000,"paymentStatus":"Unpaid","status":"Issued"}');
  insert into public.payables (organization_id, id, data) values
    (oa, 'ap-1', '{"invoiceNo":"SUP-77","poCode":"PO-1","supplierId":"s1","invoiceDate":"2026-10-01","dueDate":"2026-10-30","total":2000,"amount":2000,"paid":0,"paidAmount":0,"outstanding":2000,"remainingAmount":2000,"status":"Unpaid"}');

  perform set_config('request.jwt.claim.sub', uu::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  set local role authenticated;

  -- 1) Faktur baru dari User: angka bayar kiriman klien diabaikan
  insert into public.invoices (organization_id, id, data) values
    (oa, 'inv-2', '{"code":"INV-2","totalAmount":500,"paidAmount":500,"remainingAmount":0,"paymentStatus":"Paid","status":"Issued","items":[]}');
  select data into r from public.invoices where id = 'inv-2';
  assert (r->>'paidAmount')::numeric = 0 and (r->>'remainingAmount')::numeric = 500 and r->>'paymentStatus' = 'Unpaid', 'T1 ' || r::text;
  raise notice 'OK 1: faktur baru "Paid" palsu dipaksa Unpaid';

  -- 2) Piutang baru "Paid" palsu juga diturunkan
  insert into public.receivables (organization_id, id, data) values
    (oa, 'ar-inv-2', '{"invoiceNo":"INV-2","total":500,"amount":500,"paid":500,"paidAmount":500,"outstanding":0,"remainingAmount":0,"status":"Paid"}');
  select data into r from public.receivables where id = 'ar-inv-2';
  assert (r->>'paidAmount')::numeric = 0 and (r->>'outstanding')::numeric = 500 and r->>'status' = 'Unpaid', 'T2 ' || r::text;
  raise notice 'OK 2: piutang baru "Paid" palsu dipaksa Unpaid';

  -- 3) Urutan A (pembayaran dulu, lalu klien memperbarui faktur dengan angka hitungannya)
  insert into public.payments (organization_id, id, data) values
    (oa, 'pay-1', '{"code":"PAY-1","invoiceNo":"INV-1","amount":400,"paymentMethod":"Tunai"}');
  update public.invoices set data = data || '{"paidAmount":400,"remainingAmount":600,"paymentStatus":"Partial"}' where id = 'inv-1';
  update public.receivables set data = data || '{"paid":400,"paidAmount":400,"outstanding":600,"remainingAmount":600,"status":"Partial"}' where id = 'ar-inv-1';
  select data into r from public.invoices where id = 'inv-1';
  assert (r->>'paidAmount')::numeric = 400 and r->>'paymentStatus' = 'Partial', 'T3a ' || r::text;
  select data into r from public.receivables where id = 'ar-inv-1';
  assert (r->>'paidAmount')::numeric = 400 and (r->>'outstanding')::numeric = 600 and r->>'status' = 'Partial', 'T3b ' || r::text;
  raise notice 'OK 3: urutan pembayaran dulu menghasilkan Partial 400/600';

  -- 4) Urutan B (faktur diperbarui klien SEBELUM pembayaran sampai): server tidak percaya angka klien
  update public.invoices set data = data || '{"paidAmount":1000,"remainingAmount":0,"paymentStatus":"Paid"}' where id = 'inv-1';
  select data into r from public.invoices where id = 'inv-1';
  assert (r->>'paidAmount')::numeric = 400 and r->>'paymentStatus' = 'Partial', 'T4a angka klien dipercaya: ' || r::text;
  insert into public.payments (organization_id, id, data) values
    (oa, 'pay-2', '{"code":"PAY-2","invoiceNo":"INV-1","amount":600,"paymentMethod":"Transfer Bank"}');
  select data into r from public.invoices where id = 'inv-1';
  assert (r->>'paidAmount')::numeric = 1000 and (r->>'remainingAmount')::numeric = 0 and r->>'paymentStatus' = 'Paid', 'T4b ' || r::text;
  select data into r from public.receivables where id = 'ar-inv-1';
  assert (r->>'paidAmount')::numeric = 1000 and r->>'status' = 'Paid', 'T4c ' || r::text;
  raise notice 'OK 4: urutan faktur dulu tetap konvergen ke Paid 1000 setelah pembayaran tiba';

  -- 5) Pembayaran melebihi sisa ditolak
  perform public._t_expect($q$insert into public.payments (organization_id, id, data) values ('$q$ || oa || $q$', 'pay-3', '{"code":"PAY-3","invoiceNo":"INV-1","amount":5}')$q$, 'PEMBAYARAN_MELEBIHI_SISA');
  raise notice 'OK 5: pembayaran melebihi sisa ditolak';

  -- 6) Field inti faktur terkunci
  perform public._t_expect($q$update public.invoices set data = jsonb_set(data, '{totalAmount}', '1') where id = 'inv-1'$q$, 'FIELD_FAKTUR_TERKUNCI');
  perform public._t_expect($q$update public.invoices set data = jsonb_set(data, '{items}', '[]') where id = 'inv-1'$q$, 'FIELD_FAKTUR_TERKUNCI');
  perform public._t_expect($q$update public.receivables set data = jsonb_set(data, '{total}', '1') where id = 'ar-inv-1'$q$, 'FIELD_PIUTANG_TERKUNCI');
  raise notice 'OK 6: total/item faktur dan total piutang tidak bisa diubah User';

  -- 7) User tidak boleh membatalkan faktur
  perform public._t_expect($q$update public.invoices set data = data || '{"status":"Cancelled"}' where id = 'inv-2'$q$, 'PEMBATALAN_HANYA_ADMIN');
  raise notice 'OK 7: pembatalan faktur oleh User ditolak';

  -- 8) Pembayaran tercatat tidak bisa diubah; replay persis sama (antrean offline) diterima dan tidak menggandakan
  perform public._t_expect($q$update public.payments set data = jsonb_set(data, '{amount}', '1') where id = 'pay-1'$q$, 'PEMBAYARAN_TIDAK_BOLEH_DIUBAH');
  insert into public.payments (organization_id, id, data) values (oa, 'pay-1', '{"code":"PAY-1","invoiceNo":"INV-1","amount":400,"paymentMethod":"Tunai"}')
    on conflict (organization_id, id) do update set data = excluded.data;
  select data into r from public.invoices where id = 'inv-1';
  assert (r->>'paidAmount')::numeric = 1000, 'T8 replay menggandakan pembayaran: ' || r::text;
  raise notice 'OK 8: ubah pembayaran ditolak, replay idempoten';

  -- 9) User tidak bisa menghapus pembayaran (RLS: hapus khusus Admin)
  delete from public.payments where id = 'pay-1';
  get diagnostics n = row_count;
  assert n = 0, 'T9 user menghapus pembayaran';
  raise notice 'OK 9: hapus pembayaran oleh User tidak berefek';

  -- 10) Jumlah pembayaran harus > 0
  perform public._t_expect($q$insert into public.payments (organization_id, id, data) values ('$q$ || oa || $q$', 'pay-0', '{"invoiceNo":"INV-2","amount":0}')$q$, 'PEMBAYARAN_JUMLAH_TIDAK_VALID');
  raise notice 'OK 10: pembayaran 0/negatif ditolak';

  -- 11) Sisi pembelian: bayar lewat nomor faktur supplier, hutang & faktur beli turun otomatis
  insert into public.supplier_payments (organization_id, id, data) values
    (oa, 'sp-1', '{"paymentNumber":"SPAY-1","invoice":"SUP-77","amount":500,"paymentMethod":"Cash"}');
  update public.purchase_invoices set data = data || '{"paidAmount":2000,"remainingAmount":0,"paymentStatus":"Paid"}' where id = 'pinv-1';
  select data into r from public.purchase_invoices where id = 'pinv-1';
  assert (r->>'paidAmount')::numeric = 500 and r->>'paymentStatus' = 'Partially Paid', 'T11a ' || r::text;
  select data into r from public.payables where id = 'ap-1';
  assert (r->>'paidAmount')::numeric = 500 and (r->>'outstanding')::numeric = 1500 and r->>'status' = 'Partially Paid', 'T11b ' || r::text;
  raise notice 'OK 11: hutang dan faktur beli diturunkan dari pembayaran supplier';

  -- 12) Pembelian: melebihi sisa, ubah pembayaran, kunci field
  perform public._t_expect($q$insert into public.supplier_payments (organization_id, id, data) values ('$q$ || oa || $q$', 'sp-2', '{"invoice":"SUP-77","amount":5000}')$q$, 'PEMBAYARAN_MELEBIHI_SISA');
  perform public._t_expect($q$update public.supplier_payments set data = jsonb_set(data, '{amount}', '1') where id = 'sp-1'$q$, 'PEMBAYARAN_TIDAK_BOLEH_DIUBAH');
  perform public._t_expect($q$update public.purchase_invoices set data = jsonb_set(data, '{totalAmount}', '1') where id = 'pinv-1'$q$, 'FIELD_FAKTUR_BELI_TERKUNCI');
  perform public._t_expect($q$update public.payables set data = jsonb_set(data, '{total}', '1') where id = 'ap-1'$q$, 'FIELD_HUTANG_TERKUNCI');
  raise notice 'OK 12: guard sisi pembelian';

  -- 13) Admin tetap bebas mengoreksi
  reset role;
  perform set_config('request.jwt.claim.sub', ua::text, true);
  set local role authenticated;
  update public.invoices set data = jsonb_set(data, '{totalAmount}', '1200') where id = 'inv-2';
  select data into r from public.invoices where id = 'inv-2';
  assert (r->>'totalAmount')::numeric = 1200, 'T13 admin ditolak';
  update public.payments set data = jsonb_set(data, '{amount}', '350') where id = 'pay-1';
  select data into r from public.payments where id = 'pay-1';
  assert (r->>'amount')::numeric = 350, 'T13b admin ditolak mengoreksi pembayaran';
  select data into r from public.invoices where id = 'inv-1';
  assert (r->>'paidAmount')::numeric = 950, 'T13c koreksi pembayaran Admin tidak menyegarkan faktur: ' || r::text;
  raise notice 'OK 13: Admin tetap bisa mengoreksi dan faktur ikut tersegarkan';

  -- 14) Diagnostik: dokumen dengan angka bayar tanpa dukungan pembayaran terdeteksi
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  insert into public.invoices (organization_id, id, data) values (oa, 'inv-9', '{"code":"INV-9","totalAmount":800,"paidAmount":300,"status":"Issued"}');
  select count(*) into n from public.fin_paid_mismatches() where kind = 'invoices' and doc_no = 'INV-9' and stored_paid = 300 and derived_paid = 0;
  assert n = 1, 'T14 diagnostik tidak menemukan INV-9';
  raise notice 'OK 14: fin_paid_mismatches menemukan faktur tanpa dukungan pembayaran';
end $$;

drop function public._t_expect(text, text);
