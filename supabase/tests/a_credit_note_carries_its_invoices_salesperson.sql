-- =====================================================================
-- iAkauntan :: a credit note carries its invoice's salesperson (0941)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_credit_note_carries_its_invoices_salesperson.sql
--
-- `credit_sales_invoice` raised a note naming no salesperson, so in
-- sales by person a return landed in "Not attributed" and the
-- salesperson kept the commission on what was given back. As the owner
-- with the role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cs (org uuid, cust uuid, ali uuid, siti uuid, inv1 uuid, inv2 uuid, inv3 uuid);
grant select on t_cs to authenticated;

create or replace function pg_temp.cs_invoice(p_org uuid, p_cust uuid, p_sp uuid, p_no text, p_qty numeric, p_price numeric)
returns uuid language plpgsql as $$
declare v uuid;
begin
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status, salesperson_id)
  values (p_org, 'invoice', p_no, pg_temp.today(), pg_temp.today(), p_cust, 'MYR', 1, 'draft', p_sp) returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (p_org, v, 1, 'item', 'Khidmat', p_qty, p_price, 0);
  perform public.post_sales_document(v);
  return v;
end $$;

create or replace function pg_temp.cs_line(p_doc uuid)
returns uuid language sql as $$
  select id from public.sales_document_lines where document_id = p_doc order by line_no limit 1
$$;

do $$
declare r t_cs;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Komisen Pulang Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.salespeople (org_id, code, name, commission_rate) values (r.org, 'ALI', 'Ali', 10) returning id into r.ali;
  insert into public.salespeople (org_id, code, name, commission_rate) values (r.org, 'SITI', 'Siti', 5) returning id into r.siti;

  r.inv1 := pg_temp.cs_invoice(r.org, r.cust, r.siti, 'INV-1', 3, 100);
  r.inv2 := pg_temp.cs_invoice(r.org, r.cust, r.ali, 'INV-2', 1, 1000);
  r.inv3 := pg_temp.cs_invoice(r.org, r.cust, null, 'INV-3', 4, 50);
  insert into t_cs select r.*;

  -- Ali has left since he made his sale.
  update public.salespeople set is_active = false where id = r.ali;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cs; v uuid;
begin
  select * into d from t_cs;

  v := public.credit_sales_invoice(d.inv1, jsonb_build_array(jsonb_build_object('line', pg_temp.cs_line(d.inv1), 'quantity', 1)), 'Satu pulang');
  perform pg_temp.check_eq('the note names the salesperson who made the sale',
    (select salesperson_id from public.sales_documents where id = v)::text, d.siti::text);
  perform pg_temp.check_eq('so the return comes off her sales: RM200 net',
    (select net_sales from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'SITI'), 200::numeric);
  perform pg_temp.check_eq('and off her commission: RM10, not RM15',
    (select commission from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'SITI'), 10::numeric);

  v := public.credit_sales_invoice(d.inv2, null, 'Semua');
  perform pg_temp.check_eq('a salesperson since made inactive is still the one who made the sale',
    (select salesperson_id from public.sales_documents where id = v)::text, d.ali::text);
  perform pg_temp.check_eq('and his sale, given back whole, nets to nothing',
    (select net_sales from public.report_sales_by_person(d.org, pg_temp.today() - 1) where code = 'ALI'), 0::numeric);

  v := public.credit_sales_invoice(d.inv3, jsonb_build_array(jsonb_build_object('line', pg_temp.cs_line(d.inv3), 'quantity', 1)), 'Satu pulang');
  perform pg_temp.check_true('a sale nobody made has a note nobody made',
    (select salesperson_id is null from public.sales_documents where id = v));
  perform pg_temp.check_eq('and only that is left unattributed: RM200 sold, RM50 back',
    (select invoiced || ' ' || credited from public.report_sales_by_person(d.org, pg_temp.today() - 1) where name = 'Not attributed'),
    '200.0000000000 50.0000000000');
  perform pg_temp.check_eq('and the report foots to the revenue on the ledger',
    (select sum(net_sales) from public.report_sales_by_person(d.org, pg_temp.today() - 1)),
    (select sum(l.credit - l.debit) from public.gl_lines l join public.accounts a on a.id = l.account_id
      where a.org_id = d.org and a.code = '4100'));
end $$;

rollback;
