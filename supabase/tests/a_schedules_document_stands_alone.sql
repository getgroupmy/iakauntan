-- =====================================================================
-- iAkauntan :: a schedule's document stands alone (0933)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_schedules_document_stands_alone.sql
--
-- A schedule made from an invoice that was raised from an order kept
-- the order's line as each new invoice's source, so the order counted
-- every month the schedule ran as invoiced against it, past its own
-- quantity. As the owner with the role `authenticated`, and as the
-- database's owner for a schedule snapshotted before `0933`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_sa (org uuid, so uuid, so_line uuid, inv uuid, po uuid, po_line uuid, bill uuid);
grant select on t_sa to authenticated;

do $$
declare r t_sa; v_cust uuid; v_sup uuid; v_svc uuid;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Jadual Sendiri Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 120);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['accounting', 'sales', 'purchases']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into v_cust;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'SUP', 'Pembekal', 'supplier') returning id into v_sup;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'SUB', 'Langganan', 'service', false, 'C62', 100) returning id into v_svc;

  -- Twelve months sold; the first invoiced from the order.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'sales_order', 'SO-1', pg_temp.today(), pg_temp.today(), v_cust, 'MYR', 1, 'draft') returning id into r.so;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, project_code)
  values (r.org, r.so, 1, 'item', v_svc, 'Langganan', 12, 'C62', 100, 0, 'P-1') returning id into r.so_line;
  r.inv := public.transfer_document(r.so, 'invoice', jsonb_build_array(jsonb_build_object('line_id', r.so_line, 'quantity', 1)));
  perform public.post_sales_document(r.inv);

  -- Twelve months bought; the first billed from the purchase order.
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'purchase_order', 'PO-1', pg_temp.today(), v_sup, 'MYR', 1, 'draft') returning id into r.po;
  insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate)
  values (r.org, r.po, 1, 'item', v_svc, 'Sewa', 12, 'C62', 50, 0) returning id into r.po_line;
  update public.purchase_documents set status = 'posted' where id = r.po;
  r.bill := public.transfer_document(r.po, 'bill', jsonb_build_array(jsonb_build_object('line_id', r.po_line, 'quantity', 1)));
  perform public.post_purchase_document(r.bill);

  insert into t_sa select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_sa; v_rec uuid; v_recb uuid; v_new uuid;
begin
  select * into d from t_sa;

  perform pg_temp.check_eq('the order reads one of twelve invoiced',
    (select quantity_invoiced from public.sales_document_lines where id = d.so_line), 1::numeric);

  -- -------------------------------------------------------------------
  -- A schedule made from the invoice
  -- -------------------------------------------------------------------
  v_rec := public.create_recurring_document(d.inv, 'Bulanan', 'monthly', pg_temp.today() + 1);
  perform pg_temp.check_eq('its snapshot keeps no tie to the order''s line',
    (select count(*) from public.recurring_documents r, jsonb_array_elements(r.template -> 'lines') l
      where r.id = v_rec and (l ? 'source_line_id' or l ? 'credits_line_id' or l ? 'quantity_billed')),
    0::bigint);
  perform pg_temp.check_eq('and keeps the rest of the line, its project among it',
    (select l ->> 'project_code' from public.recurring_documents r, jsonb_array_elements(r.template -> 'lines') l
      where r.id = v_rec), 'P-1');

  perform public.run_recurring_documents_for(d.org, pg_temp.today() + 1);
  select id into v_new from public.sales_documents
   where org_id = d.org and doc_type = 'invoice' and id <> d.inv;
  perform pg_temp.check_eq('the schedule raises its invoice',
    (select total_amount from public.sales_documents where id = v_new), 100::numeric);
  perform pg_temp.check_eq('which names no line of the order as its source',
    (select count(*) from public.sales_document_lines where document_id = v_new and source_line_id is not null),
    0::bigint);
  perform pg_temp.check_eq('so the order still reads one of twelve invoiced',
    (select quantity_invoiced from public.sales_document_lines where id = d.so_line), 1::numeric);

  -- -------------------------------------------------------------------
  -- A bill the same
  -- -------------------------------------------------------------------
  v_recb := public.create_recurring_document(d.bill, 'Sewa bulanan', 'monthly', pg_temp.today() + 1);
  perform pg_temp.check_eq('a bill''s snapshot keeps no tie to the purchase order''s line either',
    (select count(*) from public.recurring_documents r, jsonb_array_elements(r.template -> 'lines') l
      where r.id = v_recb and (l ? 'source_line_id' or l ? 'forecast_line_id' or l ? 'quantity_billed')),
    0::bigint);
  perform public.run_recurring_documents_for(d.org, pg_temp.today() + 1);
  perform pg_temp.check_eq('a schedule made from a bill raises its bill',
    (select count(*) from public.purchase_documents where org_id = d.org and doc_type = 'bill'), 2::bigint);
  perform pg_temp.check_eq('which names no line of the purchase order',
    (select count(*) from public.purchase_document_lines l join public.purchase_documents p on p.id = l.document_id
      where p.org_id = d.org and p.doc_type = 'bill' and p.id <> d.bill and l.source_line_id is not null),
    0::bigint);
  perform pg_temp.check_eq('so the purchase order still reads one of twelve billed',
    (select quantity_billed from public.purchase_document_lines where id = d.po_line), 1::numeric);
end $$;

reset role;

-- ---------------------------------------------------------------------
-- A schedule snapshotted before 0933, still carrying the tie
-- ---------------------------------------------------------------------
do $$
declare d t_sa; v_rec uuid; v_next date; v_before bigint;
begin
  select * into d from t_sa;
  perform pg_temp.sign_in_as(pg_temp.test_user());
  select id, next_run_date into v_rec, v_next from public.recurring_documents
   where org_id = d.org and name = 'Bulanan';
  update public.recurring_documents
     set template = jsonb_set(template, '{lines,0,source_line_id}', to_jsonb(d.so_line::text))
   where id = v_rec;
  select count(*) into v_before from public.sales_documents where org_id = d.org and doc_type = 'invoice';
  perform public.run_recurring_documents_for(d.org, v_next);
  perform pg_temp.check_eq('a schedule snapshotted earlier still raises its invoice',
    (select count(*) from public.sales_documents where org_id = d.org and doc_type = 'invoice'), v_before + 1);
  perform pg_temp.check_eq('without the tie its template still carried',
    (select quantity_invoiced from public.sales_document_lines where id = d.so_line), 1::numeric);

  -- And a bill's, the same.
  select id, next_run_date into v_rec, v_next from public.recurring_documents
   where org_id = d.org and name = 'Sewa bulanan';
  update public.recurring_documents
     set template = jsonb_set(template, '{lines,0,source_line_id}', to_jsonb(d.po_line::text))
   where id = v_rec;
  select count(*) into v_before from public.purchase_documents where org_id = d.org and doc_type = 'bill';
  perform public.run_recurring_documents_for(d.org, v_next);
  perform pg_temp.check_eq('a bill''s schedule snapshotted earlier still raises its bill',
    (select count(*) from public.purchase_documents where org_id = d.org and doc_type = 'bill'), v_before + 1);
  perform pg_temp.check_eq('without the tie its template still carried',
    (select quantity_billed from public.purchase_document_lines where id = d.po_line), 1::numeric);
end $$;

rollback;
