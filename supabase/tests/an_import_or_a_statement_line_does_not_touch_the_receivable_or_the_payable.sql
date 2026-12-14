-- =====================================================================
-- iAkauntan :: an import or a statement line does not touch the
-- receivable or the payable (0946)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/an_import_or_a_statement_line_does_not_touch_the_receivable_or_the_payable.sql
--
-- 0945 kept the journal editor and a recurring template off the
-- control accounts. The journal importer still posted to whatever code
-- its file named, and a statement line could be posted straight to
-- Trade Debtors from the reconciliation screen: either way the ledger
-- moved, no document did, and the aged listing stopped adding up to its
-- control account. A bank rule only ever offers its account to that
-- same posting, so it may not name one either. As the owner with the
-- role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_is (org uuid, cust uuid, inv uuid, special uuid,
                             bank uuid, line_in uuid, line_out uuid);
grant select on t_is to authenticated;

create or replace function pg_temp.is_acct(p_org uuid, p_code text)
returns uuid language sql as $$
  select id from public.accounts where org_id = p_org and code = p_code
$$;
create or replace function pg_temp.is_row(
  p_no text, p_account text, p_debit text, p_credit text)
returns jsonb language sql as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'entry_no', p_no, 'entry_date', pg_temp.today()::text,
    'account_code', p_account, 'description', 'Jurnal lama',
    'debit', p_debit, 'credit', p_credit))
$$;
create or replace function pg_temp.is_ar(p_org uuid)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.account_subtype = 'accounts_receivable'
$$;
create or replace function pg_temp.is_aged(p_org uuid)
returns numeric language sql as $$
  select coalesce(sum(outstanding), 0)
    from public.report_ar_aging(p_org, pg_temp.today())
$$;

do $$
declare r t_is;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Import Penyata Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-1', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (r.org, r.inv, 1, 'item', 'Khidmat', 1, 1000, 0);
  perform public.post_sales_document(r.inv);

  -- A receivable of the customer's own beside 1210: the rule is the
  -- subtype, not the code.
  insert into public.accounts (org_id, code, name, account_type, account_subtype, parent_id, is_group)
  values (r.org, '1215', 'Penghutang Khas', 'asset', 'accounts_receivable',
          (select parent_id from public.accounts where org_id = r.org and code = '1210'), false)
  returning id into r.special;

  r.bank := pg_temp.test_bank_account(r.org, 'Maybank', 'current', 'MYR', 0, 0, '4321');
  perform public.import_bank_transactions(r.bank, jsonb_build_array(
    jsonb_build_object('transaction_date', pg_temp.today()::text, 'amount', 300,
                       'description', 'Pelanggan bayar', 'reference', 'IBG-IN'),
    jsonb_build_object('transaction_date', pg_temp.today()::text, 'amount', -200,
                       'description', 'Bayar pembekal', 'reference', 'IBG-OUT')));
  select id into r.line_in from public.bank_transactions where bank_account_id = r.bank and reference = 'IBG-IN';
  select id into r.line_out from public.bank_transactions where bank_account_id = r.bank and reference = 'IBG-OUT';

  insert into t_is select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_is; v_out jsonb; v_ar numeric; v_entries integer;
begin
  select * into d from t_is;
  v_ar := pg_temp.is_ar(d.org);
  v_entries := (select count(*)::integer from public.gl_entries where org_id = d.org);

  -- -------------------------------------------------------------------
  -- The journal importer
  -- -------------------------------------------------------------------
  v_out := public.import_journals(d.org, jsonb_build_array(
    pg_temp.is_row('J-1', '1210', '500', null),
    pg_temp.is_row('J-1', '4100', null, '500'),
    pg_temp.is_row('J-2', '6900', '400', null),
    pg_temp.is_row('J-2', '2110', null, '400'),
    pg_temp.is_row('J-3', '1215', '100', null),
    pg_temp.is_row('J-3', '4100', null, '100'),
    pg_temp.is_row('J-5', '6900', '75', null),
    pg_temp.is_row('J-5', '4100', null, '75')), false);
  perform pg_temp.check_true('the dry run names the receivable row as the problem',
    v_out -> 'rows' -> 0 ->> 'status' = 'error'
    and v_out -> 'rows' -> 0 ->> 'problem' like '1210 % is a control account: what it holds is what the invoices, bills, receipts and payments say%');
  perform pg_temp.check_true('and the payable row',
    v_out -> 'rows' -> 3 ->> 'status' = 'error'
    and v_out -> 'rows' -> 3 ->> 'problem' like '2110 % is a control account%');
  perform pg_temp.check_true('and a customer''s receivable of its own',
    v_out -> 'rows' -> 4 ->> 'status' = 'error'
    and v_out -> 'rows' -> 4 ->> 'problem' like '1215 Penghutang Khas is a control account%');
  -- Not the other rows of J-1: with its receivable row refused, the
  -- validator leaves that row out of J-1's totals and reports J-1 as
  -- not balancing too, which it has always done. An entry of its own
  -- in the same file is what shows the rule is about the account.
  perform pg_temp.check_true('but not an entry between other accounts in the same file',
    v_out -> 'rows' -> 6 ->> 'status' = 'ok' and v_out -> 'rows' -> 7 ->> 'status' = 'ok');
  perform pg_temp.check_refused('so the file is not imported',
    format('select public.import_journals(%L, %L::jsonb, true)', d.org, jsonb_build_array(
      pg_temp.is_row('J-1', '1210', '500', null), pg_temp.is_row('J-1', '4100', null, '500'))),
    'Nothing was imported: % of 2 rows have a problem%', '22023');

  v_out := public.import_journals(d.org, jsonb_build_array(
    pg_temp.is_row('J-4', '6900', '250', null),
    pg_temp.is_row('J-4', '4100', null, '250')), true);
  perform pg_temp.check_eq('a file between other accounts imports as before',
    (v_out ->> 'documents')::integer, 1);

  -- -------------------------------------------------------------------
  -- A statement line
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('a customer''s transfer is not posted to the receivable',
    format('select public.post_bank_transaction(%L, %L)', d.line_in, pg_temp.is_acct(d.org, '1210')),
    '1210 % is a control account: what it holds is what the invoices, bills, receipts and payments say, and a statement line%', '23514');
  perform pg_temp.check_refused('nor a payment to a supplier to the payable',
    format('select public.post_bank_transaction(%L, %L)', d.line_out, pg_temp.is_acct(d.org, '2110')),
    '2110 % is a control account%', '23514');
  perform pg_temp.check_refused('nor to a customer''s receivable of its own',
    format('select public.post_bank_transaction(%L, %L)', d.line_in, d.special),
    '1215 Penghutang Khas is a control account%', '23514');
  perform pg_temp.check_eq('so the receivable is still what the invoice says',
    pg_temp.is_ar(d.org), v_ar);
  perform pg_temp.check_eq('and the aged listing still adds up to it',
    pg_temp.is_aged(d.org), v_ar);
  perform public.post_bank_transaction(d.line_in, pg_temp.is_acct(d.org, '4100'));
  perform pg_temp.check_eq('a line to another account posts as before',
    (select count(*)::integer from public.gl_entries where org_id = d.org), v_entries + 2);

  -- -------------------------------------------------------------------
  -- A bank rule
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('a bank rule does not name the receivable',
    format($q$insert into public.bank_rules (org_id, name, description_contains, account_id)
              values (%L, 'Pelanggan', 'IBG', %L)$q$, d.org, pg_temp.is_acct(d.org, '1210')),
    'A bank rule may not post to 1210 %, a control account%', '23514');
  perform pg_temp.check_refused('nor a customer''s receivable of its own',
    format($q$insert into public.bank_rules (org_id, name, description_contains, account_id)
              values (%L, 'Pelanggan Khas', 'IBG', %L)$q$, d.org, d.special),
    'A bank rule may not post to 1215 Penghutang Khas, a control account%', '23514');
  insert into public.bank_rules (org_id, name, description_contains, account_id)
  values (d.org, 'Caj bank', 'CAJ', pg_temp.is_acct(d.org, '6900'));
  perform pg_temp.check_true('one naming another account is kept',
    exists (select 1 from public.bank_rules where org_id = d.org and name = 'Caj bank'));
  perform pg_temp.check_refused('and is not changed to name the payable afterwards',
    format($q$update public.bank_rules set account_id = %L where org_id = %L and name = 'Caj bank'$q$,
           pg_temp.is_acct(d.org, '2110'), d.org),
    'A bank rule may not post to 2110 %, a control account%', '23514');
end $$;

rollback;
