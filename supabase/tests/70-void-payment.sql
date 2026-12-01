-- Pembatalan pembayaran (void_payment). Harapan: NOTICE 'OK 1' .. 'OK 10'.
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
  oa uuid; r jsonb; n int; d numeric; c numeric; je uuid;
begin
  insert into auth.users (id, email, raw_user_meta_data) values (ua, 'va@test.local', '{"full_name":"Admin V","org_name":"PT V"}');
  select organization_id into oa from public.profiles where id = ua;
  insert into auth.users (id, email, raw_user_meta_data) values (uu, 'vu@test.local', '{"full_name":"User V"}');
  update public.profiles set organization_id = oa, role = 'User', active = true where id = uu;

  insert into public.invoices (organization_id, id, data) values
    (oa, 'inv-1', '{"code":"INV-1","soCode":"SO-1","customerId":"c1","items":[],"subtotal":1000,"taxAmount":0,"totalAmount":1000,"status":"Issued"}'),
    (oa, 'inv-2', '{"code":"INV-2","soCode":"SO-2","customerId":"c1","items":[],"subtotal":1000,"taxAmount":0,"totalAmount":1000,"status":"Issued"}');
  insert into public.receivables (organization_id, id, data) values
    (oa, 'ar-1', '{"invoiceNo":"INV-1","customerId":"c1","total":1000,"amount":1000,"status":"Unpaid"}'),
    (oa, 'ar-2', '{"invoiceNo":"INV-2","customerId":"c1","total":1000,"amount":1000,"status":"Unpaid"}');
  insert into public.purchase_invoices (organization_id, id, data) values
    (oa, 'pinv-1', '{"code":"PINV-1","poCode":"PO-1","supplierInvoiceNo":"SUP-1","supplierId":"s1","items":[],"subtotal":2000,"taxAmount":0,"totalAmount":2000,"status":"Issued"}');
  insert into public.payables (organization_id, id, data) values
    (oa, 'ap-1', '{"invoiceNo":"SUP-1","poCode":"PO-1","supplierId":"s1","total":2000,"amount":2000,"status":"Unpaid"}');

  -- Pembayaran dicatat User (jalur normal), lalu jurnalnya (dibuat superuser, menyerupai post_journal_entry)
  perform set_config('request.jwt.claim.sub', uu::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  set local role authenticated;
  insert into public.payments (organization_id, id, data) values (oa, 'pay-1', '{"code":"PAY-1","invoiceNo":"INV-1","amount":1000,"paymentMethod":"Transfer Bank"}');
  insert into public.payments (organization_id, id, data) values (oa, 'pay-2', '{"code":"PAY-2","invoiceNo":"INV-2","amount":1000,"paymentMethod":"Transfer Bank"}');
  insert into public.supplier_payments (organization_id, id, data) values (oa, 'sp-1', '{"paymentNumber":"SPAY-1","invoice":"SUP-1","amount":800,"paymentMethod":"Cash"}');
  reset role;
  insert into public.journal_entries (organization_id, voucher_no, date, description, reference_type, reference_id, reference_no)
    values (oa, 'JU-T-PAY-1', current_date, 'Pembayaran PAY-1', 'sales_payment', 'pay-1', 'PAY-1') returning id into je;
  insert into public.journal_lines (journal_entry_id, account_code, account_name, debit, credit) values
    (je, '1102', 'Bank', 1000, 0), (je, '1201', 'Piutang', 0, 1000);

  select data into r from public.invoices where organization_id = oa and id = 'inv-1';
  assert r->>'paymentStatus' = 'Paid' and (r->>'remainingAmount')::numeric = 0, 'prasyarat: INV-1 harus Paid ' || r::text;

  -- 1) User biasa tidak boleh membatalkan pembayaran
  set local role authenticated;
  perform set_config('request.jwt.claim.sub', uu::text, true);
  perform public._t_expect($q$select public.void_payment('sales', 'pay-1', 'iseng')$q$, 'PAYMENT_VOID_ADMIN_ONLY');
  raise notice 'OK 1: User biasa ditolak membatalkan pembayaran';

  -- 2) User juga tidak bisa memalsukan Voided lewat API langsung
  perform public._t_expect($q$update public.payments set data = data || '{"status":"Voided"}' where id = 'pay-1'$q$, 'PEMBAYARAN_TIDAK_BOLEH_DIUBAH');
  perform public._t_expect($q$insert into public.payments (organization_id, id, data) values ('$q$ || oa || $q$', 'pay-x', '{"invoiceNo":"INV-1","amount":5,"status":"Voided"}')$q$, 'PEMBATALAN_HANYA_ADMIN');
  raise notice 'OK 2: Voided tidak bisa dipalsukan lewat tabel';

  -- 3) Admin membatalkan: status, faktur, piutang, jurnal pembalik
  reset role;
  perform set_config('request.jwt.claim.sub', ua::text, true);
  set local role authenticated;
  perform public._t_expect($q$select public.void_payment('sales', 'pay-1', '   ')$q$, 'PAYMENT_VOID_FIELDS_INVALID');
  perform public._t_expect($q$select public.void_payment('sales', 'tidak-ada', 'x')$q$, 'PAYMENT_NOT_FOUND');
  perform public.void_payment('sales', 'pay-1', 'Salah input faktur');
  select data into r from public.payments where organization_id = oa and id = 'pay-1';
  assert r->>'status' = 'Voided' and r->>'voidReason' = 'Salah input faktur' and r->>'voidedBy' = ua::text, 'T3a ' || r::text;
  select data into r from public.invoices where organization_id = oa and id = 'inv-1';
  assert (r->>'paidAmount')::numeric = 0 and (r->>'remainingAmount')::numeric = 1000 and r->>'paymentStatus' = 'Unpaid' and r->>'status' = 'Issued', 'T3b ' || r::text;
  select data into r from public.receivables where organization_id = oa and id = 'ar-1';
  assert (r->>'paidAmount')::numeric = 0 and (r->>'outstanding')::numeric = 1000 and r->>'status' = 'Unpaid', 'T3c ' || r::text;
  select sum(l.debit) filter (where l.account_code = '1201'), sum(l.credit) filter (where l.account_code = '1102')
    into d, c from public.journal_entries e join public.journal_lines l on l.journal_entry_id = e.id
   where e.organization_id = oa and e.reference_type = 'payment_void' and e.reference_id = 'sales:pay-1';
  assert d = 1000 and c = 1000, format('T3d jurnal pembalik salah: D1201=%s K1102=%s', d, c);
  raise notice 'OK 3: pembayaran Voided, faktur/piutang terbuka lagi, jurnal pembalik terbentuk';

  -- 4) Idempoten: membatalkan lagi tidak membuat jurnal kedua
  perform public.void_payment('sales', 'pay-1', 'ulang');
  select count(*) into n from public.journal_entries where organization_id = oa and reference_type = 'payment_void' and reference_id = 'sales:pay-1';
  assert n = 1, 'T4 jurnal pembalik ganda: ' || n;
  select data into r from public.payments where organization_id = oa and id = 'pay-1';
  assert r->>'voidReason' = 'Salah input faktur', 'T4b alasan tertimpa';
  raise notice 'OK 4: idempoten';

  -- 5) Alur lengkap: faktur yang tadinya sudah dibayar kini bisa dibatalkan
  perform public.cancel_inventory_invoice('sales', 'inv-1', 'Salah input, akan diterbitkan ulang');
  select data into r from public.invoices where organization_id = oa and id = 'inv-1';
  assert r->>'status' = 'Cancelled', 'T5 ' || r::text;
  raise notice 'OK 5: setelah pembayaran dibatalkan, faktur dapat dibatalkan';

  -- 6) Faktur yang MASIH punya pembayaran aktif tetap tidak bisa dibatalkan
  perform public._t_expect($q$select public.cancel_inventory_invoice('sales', 'inv-2', 'coba')$q$, 'INVOICE_HAS_PAYMENTS');
  raise notice 'OK 6: faktur dengan pembayaran aktif tetap terlindungi';

  -- 7) Pembayaran Voided tidak dihitung: bayar ulang penuh diterima (tidak dianggap melebihi sisa)
  perform public.void_payment('sales', 'pay-2', 'Salah akun bank');
  reset role;
  perform set_config('request.jwt.claim.sub', uu::text, true);
  set local role authenticated;
  insert into public.payments (organization_id, id, data) values (oa, 'pay-3', '{"code":"PAY-3","invoiceNo":"INV-2","amount":1000,"paymentMethod":"Tunai"}');
  select data into r from public.invoices where organization_id = oa and id = 'inv-2';
  assert (r->>'paidAmount')::numeric = 1000 and r->>'paymentStatus' = 'Paid', 'T7 ' || r::text;
  raise notice 'OK 7: pembayaran ulang setelah pembatalan benar (tidak dobel hitung)';

  -- 8) Sisi pembelian
  reset role;
  perform set_config('request.jwt.claim.sub', ua::text, true);
  set local role authenticated;
  select data into r from public.payables where organization_id = oa and id = 'ap-1';
  assert (r->>'paidAmount')::numeric = 800 and r->>'status' = 'Partially Paid', 'prasyarat hutang ' || r::text;
  perform public.void_payment('purchase', 'sp-1', 'Salah nominal');
  select data into r from public.payables where organization_id = oa and id = 'ap-1';
  assert (r->>'paidAmount')::numeric = 0 and (r->>'outstanding')::numeric = 2000 and r->>'status' = 'Unpaid', 'T8a ' || r::text;
  select data into r from public.purchase_invoices where organization_id = oa and id = 'pinv-1';
  assert (r->>'paidAmount')::numeric = 0 and r->>'paymentStatus' = 'Unpaid', 'T8b ' || r::text;
  raise notice 'OK 8: pembatalan pembayaran supplier membuka lagi hutang dan faktur beli';

  -- 9) Jurnal tidak boleh diposting untuk pembayaran yang sudah Voided (mis. antrean offline terlambat)
  reset role;
  begin
    perform public.validate_auto_journal(oa, 'sales_payment', 'pay-1',
      '[{"accountCode":"1102","debit":1000,"credit":0},{"accountCode":"1201","debit":0,"credit":1000}]'::jsonb);
    raise exception 'TEST_GAGAL: jurnal pembayaran Voided lolos validasi';
  exception when others then
    if sqlerrm like 'TEST_GAGAL%' then raise; end if;
    assert sqlerrm like 'JURNAL_PEMBAYARAN_DIBATALKAN%', 'T9 galat tidak sesuai: ' || sqlerrm;
  end;
  raise notice 'OK 9: jurnal untuk pembayaran Voided ditolak';

  -- 10) Pembayaran Voided tetap tersimpan sebagai jejak audit
  reset role;
  select count(*) into n from public.payments where organization_id = oa and data->>'status' = 'Voided';
  assert n = 2, 'T10 ' || n;
  raise notice 'OK 10: baris pembayaran Voided tetap ada (jejak audit)';
end $$;

drop function public._t_expect(text, text);
