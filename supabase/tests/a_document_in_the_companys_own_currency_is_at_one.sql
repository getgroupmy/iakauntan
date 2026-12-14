-- =====================================================================
-- iAkauntan :: a document in the company's own currency is at one (0949)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_document_in_the_companys_own_currency_is_at_one.sql
--
-- Posting multiplies a document's figures by its exchange rate whatever
-- its currency, and nothing kept a ringgit document's rate at one: a
-- ringgit invoice of RM1,000 saved at 4.50 posted RM4,500. Since 0949
-- every table whose rows post at their own rate refuses a row in the
-- company's own currency at any rate but one. The first block is the
-- editor's own path, as the owner with the role `authenticated`; the
-- seven tables are then asked one by one, since the refusal is the
-- table's and holds for any writer.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_one (org uuid, cust uuid, supp uuid, bank uuid, acct uuid,
                              sg uuid, sg_cust uuid);
grant select on t_one to authenticated;

create or replace function pg_temp.one_refused(p_label text, p_sql text)
returns void language plpgsql as $$
begin
  perform pg_temp.check_refused(p_label, p_sql,
    'This is in MYR, the company''s own currency, so its exchange rate is 1 and not 4.5.%',
    '23514');
end;
$$;

do $$
declare r t_one;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Ringgit Satu Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'C1', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'S1', 'Pembekal', 'supplier') returning id into r.supp;
  r.bank := pg_temp.test_bank_account(r.org, 'Maybank', 'current', 'MYR', 0, 0, '1111');
  select id into r.acct from public.accounts where org_id = r.org and code = '6900';

  -- A company whose own currency is the Singapore dollar: "own" is the
  -- company's, not the ringgit's.
  perform pg_temp.allow_many_companies();
  r.sg := pg_temp.test_org('Satu Dolar Pte Ltd');
  update public.organizations set base_currency = 'SGD' where id = r.sg;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.sg, 'C1', 'Customer', 'customer') returning id into r.sg_cust;
  insert into t_one select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

-- ---------------------------------------------------------------------
-- The editor's path: an invoice saved by the owner
-- ---------------------------------------------------------------------
do $$
declare d t_one; v_doc uuid;
begin
  select * into d from t_one;
  perform pg_temp.one_refused('a ringgit invoice is not saved at 4.50',
    format($q$insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
              values (%L, 'invoice', 'INV-X', %L, %L, 'MYR', 4.50, 'draft')$q$, d.org, pg_temp.today(), d.cust));

  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (d.org, 'invoice', 'INV-1', pg_temp.today(), d.cust, 'MYR', 1, 'draft') returning id into v_doc;
  perform pg_temp.check_true('one at 1 is', v_doc is not null);
  perform pg_temp.check_refused('nor at a rate below one',
    format($q$insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
              values (%L, 'invoice', 'INV-Y', %L, %L, 'MYR', 0.25, 'draft')$q$, d.org, pg_temp.today(), d.cust),
    'This is in MYR, the company''s own currency, so its exchange rate is 1 and not 0.25.%', '23514');
  perform pg_temp.one_refused('nor changed to 4.50 afterwards',
    format('update public.sales_documents set exchange_rate = 4.50 where id = %L', v_doc));

  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (d.org, 'invoice', 'INV-2', pg_temp.today(), d.cust, 'USD', 4.50, 'draft') returning id into v_doc;
  perform pg_temp.check_true('a dollar invoice at 4.50 is saved, as before', v_doc is not null);
  perform pg_temp.one_refused('but is not switched to ringgit keeping the dollar rate',
    format($q$update public.sales_documents set currency = 'MYR' where id = %L$q$, v_doc));
end $$;

reset role;

-- ---------------------------------------------------------------------
-- And every other table that posts at its own rate
-- ---------------------------------------------------------------------
do $$
declare d t_one;
begin
  select * into d from t_one;
  perform pg_temp.check_refused('in a Singapore company, a Singapore-dollar invoice is at one too',
    format($q$insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
              values (%L, 'invoice', 'SG-X', %L, %L, 'SGD', 3.3, 'draft')$q$, d.sg, pg_temp.today(), d.sg_cust),
    'This is in SGD, the company''s own currency, so its exchange rate is 1 and not 3.3.%', '23514');
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (d.sg, 'invoice', 'SG-1', pg_temp.today(), d.sg_cust, 'MYR', 0.30, 'draft');
  perform pg_temp.check_true('while a ringgit invoice there is a foreign one, at its rate',
    exists (select 1 from public.sales_documents where org_id = d.sg and doc_no = 'SG-1'));

  perform pg_temp.one_refused('a ringgit bill',
    format($q$insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
              values (%L, 'bill', 'B-X', %L, %L, 'MYR', 4.50, 'draft')$q$, d.org, pg_temp.today(), d.supp));
  perform pg_temp.one_refused('a ringgit receipt',
    format($q$insert into public.receipts (org_id, receipt_no, receipt_date, contact_id, amount, currency, exchange_rate, bank_account_id)
              values (%L, 'R-X', %L, %L, 100, 'MYR', 4.50, %L)$q$, d.org, pg_temp.today(), d.cust, d.bank));
  perform pg_temp.one_refused('a ringgit payment',
    format($q$insert into public.purchase_payments (org_id, payment_no, payment_date, contact_id, amount, currency, exchange_rate, bank_account_id)
              values (%L, 'P-X', %L, %L, 100, 'MYR', 4.50, %L)$q$, d.org, pg_temp.today(), d.supp, d.bank));
  perform pg_temp.one_refused('a ringgit deposit',
    format($q$insert into public.deposit_notes (org_id, deposit_no, kind, contact_id, amount, currency, exchange_rate)
              values (%L, 'D-X', 'customer', %L, 100, 'MYR', 4.50)$q$, d.org, d.cust));
  perform pg_temp.one_refused('a ringgit expense',
    format($q$insert into public.expenses (org_id, expense_no, account_id, amount, currency, exchange_rate)
              values (%L, 'E-X', %L, 100, 'MYR', 4.50)$q$, d.org, d.acct));
  perform pg_temp.one_refused('a ringgit withholding certificate',
    format($q$insert into public.withholding_certificates (org_id, certificate_no, contact_id, wht_code, section, gross_amount, rate, tax_amount, due_date, currency, exchange_rate)
              values (%L, 'W-X', %L, 'X', '109', 100, 10, 10, %L, 'MYR', 4.50)$q$, d.org, d.supp, pg_temp.today()));
end $$;

rollback;
