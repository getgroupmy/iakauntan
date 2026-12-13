-- =====================================================================
-- iAkauntan :: a credited invoice is not voided as well (0934)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_credited_invoice_is_not_voided_as_well.sql
--
-- A credit note takes a sale back. Voiding the invoice it credits took
-- the same sale back again: receivables and revenue each below where
-- they belong, and the note still open to be paid out. `void_sales_document`
-- refused an invoice with a note ALLOCATED to it, as a payment, and
-- nothing else. As the owner with the role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cv (
  org uuid, cust uuid, svc uuid,
  inv1 uuid, inv2 uuid, inv3 uuid, inv4 uuid, inv5 uuid, inv6 uuid, inv7 uuid,
  other uuid);
grant select on t_cv to authenticated;

create or replace function pg_temp.cv_invoice(p_org uuid, p_cust uuid, p_item uuid, p_no text, p_price numeric, p_qty numeric)
returns uuid language plpgsql as $$
declare v uuid;
begin
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (p_org, 'invoice', p_no, pg_temp.today(), pg_temp.today(), p_cust, 'MYR', 1, 'draft') returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate)
  values (p_org, v, 1, 'item', p_item, 'Khidmat', p_qty, 'C62', p_price, 0);
  perform public.post_sales_document(v);
  return v;
end $$;

-- What the invoice, its notes and every reversal of them leave on each
-- account, other than nothing: each account the sale touched comes
-- back to nil when it has been taken back once.
create or replace function pg_temp.cv_left(p_ids uuid[])
returns integer language sql as $$
  select count(*)::integer from (
    select l.account_id
      from public.gl_lines l
      join public.gl_entries e on e.id = l.entry_id
     where e.id in (select d.gl_entry_id from public.sales_documents d where d.id = any(p_ids))
        or e.reversed_entry_id in (select d.gl_entry_id from public.sales_documents d where d.id = any(p_ids))
     group by l.account_id
    having sum(l.debit - l.credit) <> 0) s
$$;

do $$
declare r t_cv;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Batal Kredit Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['accounting', 'sales']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'SVC', 'Khidmat', 'service', false, 'C62', 20) returning id into r.svc;

  r.inv1  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-1', 20, 5);
  r.inv2  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-2', 20, 5);
  r.inv3  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-3', 20, 5);
  r.inv4  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-4', 20, 5);
  r.inv5  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-5', 20, 5);
  r.inv6  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-6', 20, 5);
  r.inv7  := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-7', 20, 5);
  r.other := pg_temp.cv_invoice(r.org, r.cust, r.svc, 'INV-9', 20, 50);

  insert into t_cv select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cv; v uuid; v_no text;
begin
  select * into d from t_cv;

  -- -------------------------------------------------------------------
  -- Credited in full, the note not yet set against anything
  -- -------------------------------------------------------------------
  v := public.credit_sales_invoice(d.inv1, null, 'Dibatalkan');
  select doc_no into v_no from public.sales_documents where id = v;
  perform pg_temp.check_refused('an invoice a credit note credits is not voided as well, and the note is named',
    format('select public.void_sales_document(%L, %L)', d.inv1, 'Silap'),
    format('Cannot void INV-1: credit note %s credits it, and the two would take the sale back twice.%%', v_no),
    '23514');
  perform pg_temp.check_eq('the invoice is still posted',
    (select status::text from public.sales_documents where id = d.inv1), 'posted');
  perform pg_temp.check_eq('and nothing was reversed',
    (select count(*)::integer from public.gl_entries where org_id = d.org and is_reversal), 0);
  perform pg_temp.check_eq('the note took the sale back once: nothing is left on any account',
    pg_temp.cv_left(array[d.inv1, v]), 0);

  -- Void the note, and the invoice is free to go.
  perform public.void_sales_document(v, 'Silap');
  perform public.void_sales_document(d.inv1, 'Silap');
  perform pg_temp.check_eq('with the note voided first, the invoice voids',
    (select status::text from public.sales_documents where id = d.inv1), 'void');
  perform pg_temp.check_eq('and the sale was still taken back once, not twice',
    pg_temp.cv_left(array[d.inv1, v]), 0);

  -- -------------------------------------------------------------------
  -- Credited in part
  -- -------------------------------------------------------------------
  v := public.credit_sales_invoice(d.inv2,
    jsonb_build_array(jsonb_build_object('line', (select id from public.sales_document_lines where document_id = d.inv2), 'quantity', 2)),
    'Sebahagian');
  perform pg_temp.check_eq('a part credit is RM40 of the RM100',
    (select total_amount from public.sales_documents where id = v), 40::numeric);
  perform pg_temp.check_refused('a part credit holds the void too',
    format('select public.void_sales_document(%L, %L)', d.inv2, 'Silap'),
    'Cannot void INV-2: credit note % credits it%', '23514');

  -- -------------------------------------------------------------------
  -- The note set against ANOTHER invoice: still the one it credits
  -- -------------------------------------------------------------------
  -- Allocated whole to INV-9, the note is completed and INV-3 has no
  -- money against it. It is still the sale on INV-3 the note took back.
  v := public.credit_sales_invoice(d.inv3, null, 'Ke INV-9');
  perform public.allocate_credit_note(v, d.other, 100);
  perform pg_temp.check_eq('a note set wholly against another invoice is completed',
    (select status::text from public.sales_documents where id = v), 'completed');
  perform pg_temp.check_eq('and INV-3 has nothing against it',
    (select paid_amount from public.sales_documents where id = d.inv3), 0::numeric);
  perform pg_temp.check_refused('so the void is held by the note, not by a payment',
    format('select public.void_sales_document(%L, %L)', d.inv3, 'Silap'),
    'Cannot void INV-3: credit note % credits it%', '23514');

  -- Part of it against INV-9: partial.
  v := public.credit_sales_invoice(d.inv4, null, 'Separuh ke INV-9');
  perform public.allocate_credit_note(v, d.other, 30);
  perform pg_temp.check_eq('a note set partly against another invoice is partial',
    (select status::text from public.sales_documents where id = v), 'partial');
  perform pg_temp.check_refused('and holds the void as well',
    format('select public.void_sales_document(%L, %L)', d.inv4, 'Silap'),
    'Cannot void INV-4: credit note % credits it%', '23514');

  -- -------------------------------------------------------------------
  -- Set against the invoice it credits: refused as before, as money
  -- -------------------------------------------------------------------
  v := public.credit_sales_invoice(d.inv6, null, 'Ke INV-6');
  perform public.allocate_credit_note(v, d.inv6, 100);
  perform pg_temp.check_refused('a note set against its own invoice is money against it, as it was',
    format('select public.void_sales_document(%L, %L)', d.inv6, 'Silap'),
    'Cannot void INV-6: payments have been applied');

  -- -------------------------------------------------------------------
  -- No note: voids, though the company has notes against others
  -- -------------------------------------------------------------------
  perform public.void_sales_document(d.inv5, 'Silap');
  perform pg_temp.check_eq('an invoice no note credits still voids',
    (select status::text from public.sales_documents where id = d.inv5), 'void');
  perform pg_temp.check_eq('and its sale is taken back by the void alone',
    pg_temp.cv_left(array[d.inv5]), 0);

  -- For the last section: a note on INV-7, posted.
  perform public.credit_sales_invoice(d.inv7, null, 'Dipadam');
end $$;

-- -------------------------------------------------------------------
-- A note marked deleted some other way still has its journal
-- -------------------------------------------------------------------
-- No door discards a note past draft. As the database's owner it can be
-- marked so, and its journal still stands: it took the sale back all
-- the same.
reset role;
update public.sales_documents set deleted_at = now()
 where original_invoice_id = (select inv7 from t_cv) and doc_type = 'credit_note';
set local role authenticated;

do $$
declare d t_cv;
begin
  select * into d from t_cv;
  perform pg_temp.check_true('the note on INV-7 is marked deleted, its journal standing',
    (select deleted_at is not null and gl_entry_id is not null and status = 'posted'
       from public.sales_documents where original_invoice_id = d.inv7));
  perform pg_temp.check_refused('and it still holds the void',
    format('select public.void_sales_document(%L, %L)', d.inv7, 'Silap'),
    'Cannot void INV-7: credit note % credits it%', '23514');
end $$;

rollback;
