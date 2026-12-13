-- =====================================================================
-- iAkauntan :: money is set only against what is owed (0942)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/money_is_set_only_against_what_is_owed.sql
--
-- `record_settlement` -- the app's "record a receipt / payment" --
-- set money against any document of the company: a void invoice went
-- back to completed, a draft and a sales order went to completed, and
-- a draft bill and a purchase order the same. Asked now of every
-- writer, on `payment_allocations` itself. As the owner with the role
-- `authenticated`, through `record_settlement`, and as the database's
-- owner for a document marked deleted some other way.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_mo (org uuid, cust uuid, sup uuid, bank uuid,
  inv uuid, gone uuid, voided uuid, draft uuid, ord uuid, dn uuid,
  bill uuid, dbill uuid, po uuid, gbill uuid);
grant select on t_mo to authenticated;

create or replace function pg_temp.mo_sale(p_org uuid, p_cust uuid, p_type text, p_no text, p_status text, p_amount numeric, p_post boolean)
returns uuid language plpgsql as $$
declare v uuid;
begin
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (p_org, p_type::app.sales_doc_type, p_no, pg_temp.today(), pg_temp.today(), p_cust, 'MYR', 1, p_status::app.doc_status) returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (p_org, v, 1, 'item', 'Khidmat', 1, p_amount, 0);
  if p_post then perform public.post_sales_document(v); end if;
  return v;
end $$;

create or replace function pg_temp.mo_buy(p_org uuid, p_sup uuid, p_type text, p_no text, p_status text, p_amount numeric, p_post boolean)
returns uuid language plpgsql as $$
declare v uuid;
begin
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (p_org, p_type::app.purchase_doc_type, p_no, pg_temp.today(), pg_temp.today(), p_sup, 'MYR', 1, p_status::app.doc_status) returning id into v;
  insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (p_org, v, 1, 'item', 'Bekalan', 1, p_amount, 0);
  if p_post then perform public.post_purchase_document(v); end if;
  return v;
end $$;

-- A receipt (true) or a payment (false) of p_amount against one document.
create or replace function pg_temp.mo_settle(p_receipt boolean, p_doc uuid, p_amount numeric, p_ref text)
returns text language sql as $$
  select format('select public.record_settlement(%L, %L, %L, %s, %L, %L::jsonb, %L, null, null, %L, 0, %L, 1, null)',
                d.org, p_receipt, case when p_receipt then d.cust else d.sup end, p_amount, pg_temp.today(),
                jsonb_build_array(jsonb_build_object('document_id', p_doc, 'amount', p_amount)),
                d.bank, p_ref, 'MYR')
    from t_mo d
$$;

do $$
declare r t_mo;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Bayar Hutang Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'purchases', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'SUP', 'Pembekal', 'supplier') returning id into r.sup;
  r.bank := pg_temp.a_bank_account(r.org);

  r.inv    := pg_temp.mo_sale(r.org, r.cust, 'invoice', 'INV-1', 'draft', 1000, true);
  r.gone   := pg_temp.mo_sale(r.org, r.cust, 'invoice', 'INV-G', 'draft', 100, true);
  r.voided := pg_temp.mo_sale(r.org, r.cust, 'invoice', 'INV-V', 'draft', 1000, true);
  r.draft  := pg_temp.mo_sale(r.org, r.cust, 'invoice', 'INV-D', 'draft', 300, false);
  r.ord    := pg_temp.mo_sale(r.org, r.cust, 'sales_order', 'SO-1', 'approved', 400, false);
  r.dn     := pg_temp.mo_sale(r.org, r.cust, 'debit_note', 'DN-1', 'draft', 50, true);
  r.bill   := pg_temp.mo_buy(r.org, r.sup, 'bill', 'BIL-1', 'draft', 200, true);
  r.dbill  := pg_temp.mo_buy(r.org, r.sup, 'bill', 'BIL-D', 'draft', 200, false);
  r.po     := pg_temp.mo_buy(r.org, r.sup, 'purchase_order', 'PO-1', 'approved', 250, false);
  r.gbill  := pg_temp.mo_buy(r.org, r.sup, 'bill', 'BIL-G', 'draft', 80, true);
  insert into t_mo select r.*;

  -- Marked deleted as the database's owner: no door discards a posted
  -- invoice.
  update public.sales_documents set deleted_at = now() where id = r.gone;
  update public.purchase_documents set deleted_at = now() where id = r.gbill;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_mo;
begin
  select * into d from t_mo;
  perform public.void_sales_document(d.voided, 'Silap');

  -- -------------------------------------------------------------------
  -- What is owed takes money
  -- -------------------------------------------------------------------
  execute pg_temp.mo_settle(true, d.inv, 1000, 'R-1');
  perform pg_temp.check_eq('a posted invoice takes a receipt, and is paid',
    (select status::text from public.sales_documents where id = d.inv), 'completed');
  execute pg_temp.mo_settle(true, d.dn, 50, 'R-2');
  perform pg_temp.check_eq('and so does a posted debit note',
    (select status::text from public.sales_documents where id = d.dn), 'completed');
  execute pg_temp.mo_settle(false, d.bill, 200, 'P-1');
  perform pg_temp.check_eq('and a posted bill takes a payment',
    (select status::text from public.purchase_documents where id = d.bill), 'completed');

  -- -------------------------------------------------------------------
  -- What is not, does not
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('a receipt is not set against a void invoice',
    pg_temp.mo_settle(true, d.voided, 1000, 'R-3'),
    'INV-V has been voided, and is owed by nobody.%', '23514');
  perform pg_temp.check_eq('which stays void',
    (select status::text from public.sales_documents where id = d.voided), 'void');
  perform pg_temp.check_refused('nor against a draft',
    pg_temp.mo_settle(true, d.draft, 300, 'R-4'),
    'INV-D is not posted yet. Post it, then apply money to it.', '23514');
  perform pg_temp.check_eq('which stays a draft, still to be posted',
    (select status::text from public.sales_documents where id = d.draft), 'draft');
  perform pg_temp.check_refused('nor against a sales order',
    pg_temp.mo_settle(true, d.ord, 400, 'R-5'),
    'SO-1 is a sales order, and money is set against an invoice or a debit note%', '23514');
  perform pg_temp.check_refused('nor against an invoice marked deleted',
    pg_temp.mo_settle(true, d.gone, 100, 'R-6'),
    'INV-G has been deleted, and is owed by nobody.', '23514');
  perform pg_temp.check_refused('a payment is not set against a draft bill',
    pg_temp.mo_settle(false, d.dbill, 200, 'P-2'),
    'BIL-D is not posted yet. Post it, then apply money to it.', '23514');
  perform pg_temp.check_refused('nor against a purchase order',
    pg_temp.mo_settle(false, d.po, 250, 'P-3'),
    'PO-1 is a purchase order, and money is set against a bill or a debit note%', '23514');
  perform pg_temp.check_refused('nor against a bill marked deleted',
    pg_temp.mo_settle(false, d.gbill, 80, 'P-4'),
    'BIL-G has been deleted, and is owed to nobody.', '23514');
  perform pg_temp.check_eq('and none of the refused left a receipt or payment behind',
    (select count(*)::integer from public.receipts where org_id = d.org)
      + (select count(*)::integer from public.purchase_payments where org_id = d.org), 3);
end $$;

-- -------------------------------------------------------------------
-- Any writer: an allocation moved on to a void invoice
-- -------------------------------------------------------------------
reset role;
do $$
declare d t_mo;
begin
  select * into d from t_mo;
  perform pg_temp.check_refused('an allocation is not moved on to a void invoice, by whoever writes it',
    format('update public.payment_allocations set invoice_id = %L where invoice_id = %L', d.voided, d.inv),
    'INV-V has been voided, and is owed by nobody.%', '23514');
  -- One already made is not asked again when it keeps its document:
  -- INV-1 marked deleted since, its allocation still adjusts.
  update public.sales_documents set deleted_at = now() where id = d.inv;
  update public.payment_allocations set amount = 900 where invoice_id = d.inv;
  perform pg_temp.check_eq('while one that keeps its document is not asked again',
    (select amount from public.payment_allocations where invoice_id = d.inv), 900::numeric);
end $$;

rollback;
