-- =====================================================================
-- iAkauntan :: a sale paid for is still a sale (0940)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_sale_paid_for_is_still_a_sale.sql
--
-- `report_sales_by_person` counted a document only while its status was
-- exactly 'posted'. Paid, an invoice moves to 'partial' or 'completed',
-- and a credit note set against an invoice the same: each dropped out
-- of its salesperson's sales and commission. As the owner with the
-- role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_sb (org uuid, cust uuid, bank uuid, ali uuid, siti uuid,
                             inv1 uuid, inv2 uuid, inv3 uuid, inv4 uuid, inv5 uuid);
grant select on t_sb to authenticated;

create or replace function pg_temp.sb_invoice(p_org uuid, p_cust uuid, p_sp uuid, p_no text, p_amount numeric, p_post boolean default true, p_qty numeric default 1)
returns uuid language plpgsql as $$
declare v uuid;
begin
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status, salesperson_id)
  values (p_org, 'invoice', p_no, pg_temp.today(), pg_temp.today(), p_cust, 'MYR', 1, 'draft', p_sp) returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (p_org, v, 1, 'item', 'Khidmat', p_qty, p_amount / p_qty, 0);
  if p_post then perform public.post_sales_document(v); end if;
  return v;
end $$;

create or replace function pg_temp.sb_receive(p_inv uuid, p_no text, p_amount numeric)
returns void language plpgsql as $$
declare d t_sb; v uuid;
begin
  select * into d from t_sb;
  insert into public.receipts (org_id, receipt_no, receipt_date, contact_id, amount, unapplied_amount, currency, exchange_rate, bank_account_id)
  values (d.org, p_no, pg_temp.today(), d.cust, p_amount, p_amount, 'MYR', 1, d.bank) returning id into v;
  insert into public.payment_allocations (org_id, receipt_id, invoice_id, amount) values (d.org, v, p_inv, p_amount);
  perform public.post_receipt(v);
end $$;

do $$
declare r t_sb;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Jualan Dibayar Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  r.bank := pg_temp.a_bank_account(r.org);
  insert into public.salespeople (org_id, code, name, commission_rate) values (r.org, 'ALI', 'Ali', 10) returning id into r.ali;
  insert into public.salespeople (org_id, code, name, commission_rate) values (r.org, 'SITI', 'Siti', 5) returning id into r.siti;

  r.inv1 := pg_temp.sb_invoice(r.org, r.cust, r.ali, 'INV-1', 1000);
  r.inv2 := pg_temp.sb_invoice(r.org, r.cust, r.ali, 'INV-2', 500);
  r.inv3 := pg_temp.sb_invoice(r.org, r.cust, r.siti, 'INV-3', 300, true, 3);
  r.inv4 := pg_temp.sb_invoice(r.org, r.cust, r.ali, 'INV-4', 200);
  r.inv5 := pg_temp.sb_invoice(r.org, r.cust, r.ali, 'INV-5', 700, false);
  insert into t_sb select r.*;

  -- INV-1 paid in full, INV-2 in part.
  perform pg_temp.sb_receive(r.inv1, 'RCP-1', 1000);
  perform pg_temp.sb_receive(r.inv2, 'RCP-2', 100);
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_sb; v uuid;
begin
  select * into d from t_sb;

  -- A note crediting RM100 of INV-3, set against it; INV-4 voided.
  v := public.credit_sales_invoice(d.inv3,
    jsonb_build_array(jsonb_build_object('line', (select id from public.sales_document_lines where document_id = d.inv3), 'quantity', 1)),
    'Sebahagian');
  perform public.allocate_credit_note(v, d.inv3, (select total_amount from public.sales_documents where id = v));
  perform public.void_sales_document(d.inv4, 'Silap');

  perform pg_temp.check_eq('the invoices are paid, in part and in full, and the note set against its invoice',
    (select string_agg(doc_no || ' ' || status, ', ' order by doc_no) from public.sales_documents where org_id = d.org),
    (select string_agg(x, ', ' order by x) from unnest(array[
       'INV-1 completed', 'INV-2 partial', 'INV-3 partial', 'INV-4 void', 'INV-5 draft',
       (select doc_no from public.sales_documents where id = v) || ' completed']) x));

  perform pg_temp.check_eq('Ali''s paid and part-paid invoices are his sales: RM1500',
    (select invoiced from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'ALI'), 1500::numeric);
  perform pg_temp.check_eq('and his commission is on them: RM150',
    (select commission from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'ALI'), 150::numeric);
  perform pg_temp.check_eq('two documents, not the void nor the draft',
    (select documents from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'ALI'), 2);
  perform pg_temp.check_eq('Siti''s part-credited invoice is hers: RM300',
    (select invoiced from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'SITI'), 300::numeric);
  perform pg_temp.check_eq('the note, set against its invoice, is still credited',
    (select sum(credited) from public.report_sales_by_person(d.org, pg_temp.today() - 1)), 100::numeric);
  perform pg_temp.check_eq('and the report foots to the revenue on the ledger',
    (select sum(net_sales) from public.report_sales_by_person(d.org, pg_temp.today() - 1)),
    (select sum(l.credit - l.debit) from public.gl_lines l join public.accounts a on a.id = l.account_id
      where a.org_id = d.org and a.code = '4100'));
end $$;

rollback;
