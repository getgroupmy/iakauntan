-- =====================================================================
-- iAkauntan :: a credit gives back what was charged (0931)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_credit_gives_back_what_was_charged.sql
--
-- Before `0931` a credit note copied a line's price and not its own
-- discount: an invoice of RM900 -- RM1,000 less 10% -- credited in full
-- gave back RM1,000. Nor its project, department or matter. And an
-- order raised into an invoice lost its matter. As the owner with the
-- role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cg (
  org uuid, cust uuid, sup uuid, svc uuid, matter uuid,
  inv uuid, inv3 uuid, bill uuid, bill3 uuid, so uuid, po uuid);
grant select on t_cg to authenticated;

do $$
declare r t_cg;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Kredit Tepat Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['accounting', 'sales', 'purchases']) m
  on conflict (org_id, module_code) do update set is_enabled = true;

  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'SUP', 'Pembekal', 'supplier') returning id into r.sup;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'SVC', 'Khidmat', 'service', false, 'C62', 100) returning id into r.svc;
  insert into public.matters (org_id, matter_no, name, client_id, fee_earner)
  values (r.org, 'M-1', 'Jual rumah', r.cust, pg_temp.test_user()) returning id into r.matter;

  -- RM1,000 less 10% on a project, a department and a matter; three at
  -- RM100 less RM10 off the line; and RM50 off the whole invoice.
  insert into public.sales_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status, discount_amount)
  values (r.org, 'invoice', 'INV-1', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft', 50)
  returning id into r.inv;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price,
     tax_rate, discount_percent, discount_amount, project_code, department_code, matter_id)
  values (r.org, r.inv, 1, 'item', r.svc, 'Nasihat', 1, 'C62', 1000, 0, 10, 0, 'P-1', 'D-1', r.matter),
         (r.org, r.inv, 2, 'item', r.svc, 'Salinan', 3, 'C62', 100, 0, 0, 10, null, null, null);
  perform public.post_sales_document(r.inv);

  -- Three at RM100 less RM10, to be credited one at a time.
  insert into public.sales_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-3', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft')
  returning id into r.inv3;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price,
     tax_rate, discount_amount)
  values (r.org, r.inv3, 1, 'item', r.svc, 'Cetak', 3, 'C62', 100, 0, 10);
  perform public.post_sales_document(r.inv3);

  -- A bill line of RM500 less RM50, on a project, and one of RM200 less 5%.
  insert into public.purchase_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'bill', 'BIL-1', pg_temp.today(), pg_temp.today(), r.sup, 'MYR', 1, 'draft')
  returning id into r.bill;
  insert into public.purchase_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price,
     tax_rate, discount_amount, project_code, department_code, matter_id)
  values (r.org, r.bill, 1, 'item', r.svc, 'Bayaran', 1, 'C62', 500, 0, 50, 'P-1', 'D-1', r.matter);
  insert into public.purchase_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price,
     tax_rate, discount_percent)
  values (r.org, r.bill, 2, 'item', r.svc, 'Pos', 1, 'C62', 200, 0, 5);
  perform public.post_purchase_document(r.bill);

  -- And three at RM100 less RM10, to be credited one at a time.
  insert into public.purchase_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'bill', 'BIL-3', pg_temp.today(), pg_temp.today(), r.sup, 'MYR', 1, 'draft')
  returning id into r.bill3;
  insert into public.purchase_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price,
     tax_rate, discount_amount)
  values (r.org, r.bill3, 1, 'item', r.svc, 'Kertas', 3, 'C62', 100, 0, 10);
  perform public.post_purchase_document(r.bill3);

  -- An order and a purchase order, each line on the matter.
  insert into public.sales_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'sales_order', 'SO-1', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft')
  returning id into r.so;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate,
     project_code, matter_id)
  values (r.org, r.so, 1, 'item', r.svc, 'Khidmat', 1, 'C62', 300, 0, 'P-2', r.matter);
  insert into public.purchase_documents
    (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'purchase_order', 'PO-1', pg_temp.today(), r.sup, 'MYR', 1, 'draft')
  returning id into r.po;
  insert into public.purchase_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate,
     matter_id)
  values (r.org, r.po, 1, 'item', r.svc, 'Bayaran', 1, 'C62', 200, 0, r.matter);
  update public.purchase_documents set status = 'posted' where id = r.po;

  insert into t_cg select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cg; v_cn uuid; v_pcn uuid; v_doc uuid; i integer;
begin
  select * into d from t_cg;

  perform pg_temp.check_eq('the invoice is RM1,000 less 10%, three at 100 less 10, and 50 off the whole',
    (select total_amount from public.sales_documents where id = d.inv), 1140::numeric);

  -- -------------------------------------------------------------------
  -- Credited in full, it gives back what it charged
  -- -------------------------------------------------------------------
  v_cn := public.credit_sales_invoice(d.inv, null, 'Batal');
  perform pg_temp.check_eq('a whole credit is the invoice''s own total, not its price before discount',
    (select total_amount from public.sales_documents where id = v_cn), 1140::numeric);
  perform pg_temp.check_eq('the percentage comes across with the line',
    (select discount_percent from public.sales_document_lines where document_id = v_cn and description = 'Nasihat'),
    10::numeric);
  perform pg_temp.check_eq('and the fixed discount',
    (select discount_amount from public.sales_document_lines where document_id = v_cn and description = 'Salinan'),
    10::numeric);
  perform pg_temp.check_eq('so receivables come back to nothing',
    (select sum(l.debit - l.credit) from public.gl_lines l join public.accounts a on a.id = l.account_id
      where a.org_id = d.org and a.code = '1210'
        and l.entry_id in (select gl_entry_id from public.sales_documents where id in (d.inv, v_cn))),
    0::numeric);
  perform pg_temp.check_eq('and so does the sale',
    (select sum(l.credit - l.debit) from public.gl_lines l join public.accounts a on a.id = l.account_id
      where a.org_id = d.org and a.account_type = 'revenue'
        and l.entry_id in (select gl_entry_id from public.sales_documents where id in (d.inv, v_cn))),
    0::numeric);

  -- Where it was booked.
  perform pg_temp.check_eq('the credit is on the line''s project, department and matter',
    (select project_code || '/' || department_code || '/' || (matter_id = d.matter)::text
       from public.sales_document_lines where document_id = v_cn and description = 'Nasihat'),
    'P-1/D-1/true');
  perform pg_temp.check_eq('and the matter''s ledger nets to nought',
    (select sum(l.credit - l.debit) from public.gl_lines l
      where l.matter_id = d.matter
        and l.entry_id in (select gl_entry_id from public.sales_documents where id in (d.inv, v_cn))),
    0::numeric);
  perform pg_temp.check_eq('as does project P-1',
    (select sum(l.credit - l.debit) from public.gl_lines l
      where l.project_code = 'P-1'
        and l.entry_id in (select gl_entry_id from public.sales_documents where id in (d.inv, v_cn))),
    0::numeric);

  -- -------------------------------------------------------------------
  -- In three parts, to the sen
  -- -------------------------------------------------------------------
  for i in 1..3 loop
    v_doc := public.credit_sales_invoice(d.inv3,
      jsonb_build_array(jsonb_build_object(
        'line', (select id from public.sales_document_lines where document_id = d.inv3), 'quantity', 1)),
      'Satu');
  end loop;
  perform pg_temp.check_eq('three credits of one give back the line''s RM10 exactly, not 9.99',
    (select sum(l.discount_amount) from public.sales_document_lines l
       join public.sales_documents c on c.id = l.document_id
      where c.original_invoice_id = d.inv3),
    10::numeric);
  -- Before rounding: each note's total is rounded to five sen on its
  -- own, as every document's is, so three of them total RM289.95.
  perform pg_temp.check_eq('and the invoice''s RM290 in all, before each note is rounded to five sen',
    (select sum(subtotal) from public.sales_documents where original_invoice_id = d.inv3),
    290::numeric);

  -- -------------------------------------------------------------------
  -- A bill
  -- -------------------------------------------------------------------
  v_pcn := public.credit_purchase_bill(d.bill, null, 'Batal');
  perform pg_temp.check_eq('a bill of RM500 less RM50 and RM200 less 5% is credited RM640',
    (select total_amount from public.purchase_documents where id = v_pcn), 640::numeric);
  perform pg_temp.check_eq('on its project, department and matter',
    (select project_code || '/' || department_code || '/' || (matter_id = d.matter)::text
       from public.purchase_document_lines where document_id = v_pcn and description = 'Bayaran'),
    'P-1/D-1/true');
  for i in 1..3 loop
    v_doc := public.credit_purchase_bill(d.bill3,
      jsonb_build_array(jsonb_build_object(
        'line', (select id from public.purchase_document_lines where document_id = d.bill3), 'quantity', 1)),
      'Satu');
  end loop;
  perform pg_temp.check_eq('and three credits of one of a bill line give back its RM10 exactly',
    (select sum(l.discount_amount) from public.purchase_document_lines l
       join public.purchase_documents c on c.id = l.document_id
      where c.parent_id = d.bill3 and c.doc_type = 'purchase_credit_note'),
    10::numeric);

  -- -------------------------------------------------------------------
  -- Raised from an order, the matter comes too
  -- -------------------------------------------------------------------
  v_doc := public.transfer_document(d.so, 'invoice');
  perform pg_temp.check_eq('an invoice raised from an order keeps its project and its matter',
    (select project_code || '/' || (matter_id = d.matter)::text
       from public.sales_document_lines where document_id = v_doc),
    'P-2/true');
  v_doc := public.transfer_document(d.po, 'bill');
  perform pg_temp.check_eq('and a bill raised from a purchase order keeps its matter',
    (select (matter_id = d.matter)::text from public.purchase_document_lines where document_id = v_doc),
    'true');
end $$;

reset role;
rollback;
