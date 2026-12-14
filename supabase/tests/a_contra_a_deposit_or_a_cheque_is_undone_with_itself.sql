-- =====================================================================
-- iAkauntan :: a contra, a deposit or a cheque is undone with itself
-- (0944)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_contra_a_deposit_or_a_cheque_is_undone_with_itself.sql
--
-- A contra's, a deposit's or a post-dated cheque's journal could be
-- reversed from the journal screen: the ledger undone, the contra, the
-- deposit or the cheque standing as it was, and what it set off still
-- set off. As the owner with the role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cd (org uuid, both_c uuid, bank uuid, item uuid,
  inv uuid, inv2 uuid, bill uuid, contra uuid, deposit uuid, pdc uuid);
grant select on t_cd to authenticated;

do $$
declare r t_cd;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Undur Sendiri Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 90);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'purchases', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'BOTH', 'Pelanggan Pembekal', 'both') returning id into r.both_c;
  insert into public.items (org_id, code, name, item_type, track_inventory, unit_price)
  values (r.org, 'KHID', 'Khidmat', 'service', false, 100) returning id into r.item;
  r.bank := pg_temp.test_bank_account(r.org, 'Semasa', 'current', 'MYR', 0, 0, '512345678906');

  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-1', pg_temp.today(), pg_temp.today(), r.both_c, 'MYR', 1, 'draft') returning id into r.inv;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price)
  values (r.org, r.inv, 1, 'item', r.item, 'Khidmat', 10, 100);
  perform public.post_sales_document(r.inv);
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-2', pg_temp.today(), pg_temp.today(), r.both_c, 'MYR', 1, 'draft') returning id into r.inv2;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price)
  values (r.org, r.inv2, 1, 'item', r.item, 'Khidmat', 5, 100);
  perform public.post_sales_document(r.inv2);
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'bill', 'BILL-1', pg_temp.today(), r.both_c, 'MYR', 1, 'draft') returning id into r.bill;
  insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price)
  values (r.org, r.bill, 1, 'item', r.item, 'Sewa', 1, 200);
  perform public.post_purchase_document(r.bill);

  r.contra := public.create_contra(r.org, pg_temp.today(),
    jsonb_build_array(jsonb_build_object('document', r.inv, 'amount', 200)),
    jsonb_build_array(jsonb_build_object('document', r.bill, 'amount', 200)), null);
  r.deposit := public.create_deposit(r.org, 'customer', r.both_c, pg_temp.today(), 300, r.bank);
  r.pdc := public.record_pdc(r.org, 'incoming', r.both_c, '123456', pg_temp.today() + 45, 500,
    jsonb_build_array(jsonb_build_object('document', r.inv2, 'amount', 500)),
    r.bank, 'CIMB', pg_temp.today(), 'Bertarikh bulan depan');
  insert into t_cd select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cd;
begin
  select * into d from t_cd;

  perform pg_temp.check_refused('a contra''s journal is not reversed on its own',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.contra_notes where id = d.contra)),
    'Journal % was posted by contra %, and reversing it here would leave what it set off showing set off. Void contra % instead.',
    '23514');
  perform pg_temp.check_eq('so INV-1 is still set off, and the ledger agrees',
    (select paid_amount from public.sales_documents where id = d.inv), 200::numeric);
  perform pg_temp.check_refused('nor a deposit''s',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.deposit_notes where id = d.deposit)),
    'Journal % was posted by deposit %, and reversing it here would leave the deposit as it was. Undo it with the deposit.',
    '23514');
  perform pg_temp.check_refused('nor a post-dated cheque''s',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.post_dated_cheques where id = d.pdc)),
    'Journal % was posted by post-dated cheque %, and reversing it here would leave the cheque as it was. Cancel cheque % instead.',
    '23514');

  -- Each undone with itself, through the reverser beneath.
  perform public.void_contra(d.contra, 'Silap');
  perform pg_temp.check_eq('voiding the contra reverses its journal',
    (select count(*)::integer from public.gl_entries
      where is_reversal and reversed_entry_id = (select gl_entry_id from public.contra_notes where id = d.contra)), 1);
  perform pg_temp.check_eq('and gives INV-1 back',
    (select paid_amount from public.sales_documents where id = d.inv), 0::numeric);
  perform public.void_deposit(d.deposit, 'Silap');
  perform pg_temp.check_eq('voiding the deposit reverses its journal',
    (select count(*)::integer from public.gl_entries
      where is_reversal and reversed_entry_id = (select gl_entry_id from public.deposit_notes where id = d.deposit)), 1);
  perform public.cancel_pdc(d.pdc, 'Minta balik');
  perform pg_temp.check_eq('cancelling the cheque reverses its journal',
    (select count(*)::integer from public.gl_entries
      where is_reversal and reversed_entry_id = (select gl_entry_id from public.post_dated_cheques where id = d.pdc)), 1);
  perform pg_temp.check_eq('and gives INV-2 back',
    (select paid_amount from public.sales_documents where id = d.inv2), 0::numeric);
end $$;

rollback;
