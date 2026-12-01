-- Isolasi tenant: user perusahaan A tidak boleh membaca / menulis / menghapus data perusahaan B,
-- dan tidak boleh ada policy "allow_authenticated_*" (tanpa batas organisasi) pada tabel data.
-- Harapan: NOTICE 'OK 1' .. 'OK 5'.
-- Supabase memberi role authenticated hak tabel secara default, sehingga RLS adalah satu-satunya penghalang.
-- Stub lokal tidak melakukannya, jadi ditiru di sini.
grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
do $$
declare
  ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid();
  oa uuid; ob uuid; n int; leaked int;
begin
  insert into auth.users (id, email, raw_user_meta_data) values
    (ua, 'a@test.local', '{"full_name":"Admin A","org_name":"PT A"}'),
    (ub, 'b@test.local', '{"full_name":"Admin B","org_name":"PT B"}');
  select organization_id into oa from public.profiles where id = ua;
  select organization_id into ob from public.profiles where id = ub;
  assert oa is not null and ob is not null and oa <> ob, 'dua organisasi harus terbentuk';

  insert into public.invoices (organization_id, id, data) values (oa, 'inv-a', '{"code":"INV-A"}'), (ob, 'inv-b', '{"code":"INV-B"}');
  insert into public.products (organization_id, id, data) values (ob, 'p-b', '{"code":"P-B"}');

  -- 1) tidak ada policy permisif lama
  select count(*) into n from pg_policies where schemaname = 'public' and policyname like 'allow\_authenticated\_%';
  assert n = 0, 'masih ada policy allow_authenticated_*';
  raise notice 'OK 1';

  perform set_config('request.jwt.claim.sub', ua::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  set local role authenticated;

  -- 2) SELECT hanya baris perusahaan sendiri
  select count(*) into n from public.invoices;
  select count(*) into leaked from public.invoices where organization_id = ob;
  assert n = 1 and leaked = 0, format('A melihat %s baris, bocor %s', n, leaked);
  raise notice 'OK 2';

  -- 3) INSERT atas nama perusahaan lain ditolak
  begin
    insert into public.invoices (organization_id, id, data) values (ob, 'inv-x', '{}');
    assert false, 'INSERT lintas tenant lolos';
  exception when insufficient_privilege then null; end;
  raise notice 'OK 3';

  -- 4) UPDATE / DELETE baris perusahaan lain tidak berefek
  update public.invoices set data = '{"hacked":true}' where id = 'inv-b';
  get diagnostics n = row_count;
  assert n = 0, 'UPDATE lintas tenant berefek';
  delete from public.invoices where id = 'inv-b';
  get diagnostics n = row_count;
  assert n = 0, 'DELETE lintas tenant berefek';
  raise notice 'OK 4';

  -- 5) tabel master (products) juga terisolasi
  select count(*) into n from public.products;
  assert n = 0, 'A melihat produk perusahaan B';
  raise notice 'OK 5';
  reset role;
end $$;
