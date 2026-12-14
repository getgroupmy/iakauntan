-- =====================================================================
-- iAkauntan :: a document's journal is undone with the document (0943)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_documents_journal_is_undone_with_the_document.sql
--
-- `reverse_gl_entry` reversed any posted journal, a document's own
-- included: an invoice's left it owed while the receivable dropped, a
-- receipt's left what it paid showing paid while the receivable owed it
-- again. As the owner with the role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_dj (org uuid, cust uuid, sup uuid, bank uuid,
  inv uuid, inv2 uuid, bill uuid, manual uuid);
grant select on t_dj to authenticated;

create or replace function pg_temp.dj_ar(p_org uuid)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.code = '1210'
$$;

do $$
declare r t_dj;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Jurnal Dokumen Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'purchases', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'SUP', 'Pembekal', 'supplier') returning id into r.sup;
  r.bank := pg_temp.a_bank_account(r.org);

  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-1', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (r.org, r.inv, 1, 'item', 'Khidmat', 1, 1000, 0);
  perform public.post_sales_document(r.inv);
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-2', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv2;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (r.org, r.inv2, 1, 'item', 'Khidmat', 1, 500, 0);
  perform public.post_sales_document(r.inv2);
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'bill', 'BIL-1', pg_temp.today(), pg_temp.today(), r.sup, 'MYR', 1, 'draft') returning id into r.bill;
  insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (r.org, r.bill, 1, 'item', 'Bekalan', 1, 300, 0);
  perform public.post_purchase_document(r.bill);

  -- A journal somebody wrote by hand.
  r.manual := public.create_gl_entry(r.org, pg_temp.today(), 'manual'::app.journal_source,
    jsonb_build_array(
      jsonb_build_object('account_id', (select id from public.accounts where org_id = r.org and code = '1210'), 'debit', 70, 'credit', 0),
      jsonb_build_object('account_id', (select id from public.accounts where org_id = r.org and code = '4100'), 'debit', 0, 'credit', 70)),
    'Pembetulan');
  insert into t_dj select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_dj; v_rcp uuid; v_pay uuid; v_cn uuid; v_ar numeric;
begin
  select * into d from t_dj;
  v_ar := pg_temp.dj_ar(d.org);

  -- -------------------------------------------------------------------
  -- A document's journal is refused, naming the document
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('an invoice''s journal is not reversed on its own',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.sales_documents where id = d.inv)),
    'Journal % was posted by INV-1, and reversing it here would leave INV-1 standing as it was. Void INV-1, or raise a credit note against it.',
    '23514');
  perform pg_temp.check_eq('so the invoice and the receivable still agree',
    pg_temp.dj_ar(d.org), v_ar);

  v_cn := public.credit_sales_invoice(d.inv2, null, 'Semua');
  perform pg_temp.check_refused('nor a credit note''s',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.sales_documents where id = v_cn)),
    'Journal % was posted by CN-%, and reversing it here would leave CN-% standing as it was.%', '23514');

  perform pg_temp.check_refused('nor a bill''s',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.purchase_documents where id = d.bill)),
    'Journal % was posted by BIL-1, and reversing it here would leave BIL-1 standing as it was. Raise a credit note against it.',
    '23514');

  v_rcp := public.record_settlement(d.org, true, d.cust, 1000, pg_temp.today(),
    jsonb_build_array(jsonb_build_object('document_id', d.inv, 'amount', 1000)), d.bank, null, null, 'R-1', 0, 'MYR', 1, null);
  perform pg_temp.check_refused('nor a receipt''s',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.receipts where id = v_rcp)),
    'Journal % was posted by receipt %, and reversing it here would leave what it paid showing paid.%', '23514');
  perform pg_temp.check_eq('so what it paid is still paid, and the receivable says so',
    (select status::text from public.sales_documents where id = d.inv) || ' ' || pg_temp.dj_ar(d.org), 'completed ' || (v_ar - 1000 - 500));

  v_pay := public.record_settlement(d.org, false, d.sup, 300, pg_temp.today(),
    jsonb_build_array(jsonb_build_object('document_id', d.bill, 'amount', 300)), d.bank, null, null, 'P-1', 0, 'MYR', 1, null);
  perform pg_temp.check_refused('nor a payment''s',
    format('select public.reverse_gl_entry(%L)', (select gl_entry_id from public.purchase_payments where id = v_pay)),
    'Journal % was posted by payment %, and reversing it here would leave what it paid showing paid.%', '23514');

  -- -------------------------------------------------------------------
  -- A journal no document posted is reversed as before
  -- -------------------------------------------------------------------
  perform public.reverse_gl_entry(d.manual);
  perform pg_temp.check_eq('a journal written by hand is reversed',
    (select count(*)::integer from public.gl_entries where reversed_entry_id = d.manual and is_reversal), 1);

  -- -------------------------------------------------------------------
  -- And a document is undone with the document
  -- -------------------------------------------------------------------
  perform public.void_sales_document(v_cn, 'Silap');
  perform public.void_sales_document(d.inv2, 'Silap');
  perform pg_temp.check_eq('voiding still reverses the document''s journal',
    (select count(*)::integer from public.gl_entries
      where is_reversal and reversed_entry_id = (select gl_entry_id from public.sales_documents where id = d.inv2)), 1);
  perform pg_temp.check_refused('and the reverser beneath is not the client''s',
    format('select app.reverse_gl_entry_internal(%L)', (select gl_entry_id from public.sales_documents where id = d.inv)),
    'permission denied for %', '42501');
end $$;

-- -------------------------------------------------------------------
-- The reverser beneath keeps its own guards
-- -------------------------------------------------------------------
-- Called only by functions that have asked already, it still asks: the
-- public one's checks would otherwise hide that it does.
reset role;
do $$
declare d t_dj; v_viewer uuid;
begin
  select * into d from t_dj;
  perform pg_temp.check_refused('a journal that does not exist is not reversed beneath either',
    format('select app.reverse_gl_entry_internal(%L)', gen_random_uuid()),
    'Journal % not found');
  v_viewer := pg_temp.another_user('pembaca@jurnal.test');
  insert into public.org_members (org_id, user_id, role, status, joined_at)
  values (d.org, v_viewer, 'viewer', 'active', now())
  on conflict (org_id, user_id) do update set role = 'viewer', status = 'active';
  perform pg_temp.sign_in_as(v_viewer);
  perform pg_temp.check_refused('nor by somebody who may not post',
    format('select app.reverse_gl_entry_internal(%L)', (select gl_entry_id from public.purchase_documents where id = d.bill)),
    'Insufficient privileges', '42501');
  perform pg_temp.sign_in_as(pg_temp.test_user());
end $$;

rollback;
