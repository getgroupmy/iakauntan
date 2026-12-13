-- =====================================================================
-- iAkauntan :: a credit note cancels the months of the line it credits
-- (0939)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_credit_note_cancels_the_months_of_the_line_it_credits.sql
--
-- A note's share of an invoice's months to come was its subtotal over
-- the whole invoice's, applied to what was LEFT of each month: a second
-- note took its share of what the first had left, and a note crediting
-- goods cancelled the service beside them. As the owner with the role
-- `authenticated`, and as the database's owner for notes naming no line.
--
-- Every invoice here runs a year from next month, so no month is
-- recognised and the months' amounts are read from the schedule.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cm (org uuid, cust uuid,
  inv_a uuid, la uuid, inv_b uuid, gb uuid, sb uuid, inv_c uuid, inv_d uuid);
grant select on t_cm to authenticated;

-- Months that are not the given share of their own amount.
create or replace function pg_temp.cm_off(p_doc uuid, p_share numeric)
returns integer language sql as $$
  select count(*)::integer from public.revenue_schedule_periods
   where document_id = p_doc and cancelled_amount <> round(amount * p_share, 2)
$$;

-- A note made some other way, naming no line: one line of p_amount.
create or replace function pg_temp.cm_unlinked_note(p_org uuid, p_cust uuid, p_inv uuid, p_no text, p_amount numeric)
returns uuid language plpgsql as $$
declare v uuid;
begin
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status, original_invoice_id)
  values (p_org, 'credit_note', p_no, pg_temp.today(), pg_temp.today(), p_cust, 'MYR', 1, 'draft', p_inv) returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (p_org, v, 1, 'item', 'Kredit', 1, p_amount, 0);
  perform public.post_sales_document(v);
  return v;
end $$;

do $$
declare r t_cm;
        v_next date := (date_trunc('month', pg_temp.today()) + interval '1 month')::date;
        v_end  date := (date_trunc('month', pg_temp.today()) + interval '13 months' - interval '1 day')::date;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Kredit Bulanan Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform public.create_fiscal_year(r.org, (date_trunc('year', pg_temp.today()) + interval '1 year')::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 400);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;

  -- A: a year of service.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-A', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv_a;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv_a, 1, 'item', 'Langganan', 1, 1200, 0, v_next, v_end) returning id into r.la;
  perform public.post_sales_document(r.inv_a);

  -- B: RM1000 of goods and a year of service beside them.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-B', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv_b;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv_b, 1, 'item', 'Barang', 1, 1000, 0, null, null) returning id into r.gb;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv_b, 2, 'item', 'Langganan', 1, 1200, 0, v_next, v_end) returning id into r.sb;
  perform public.post_sales_document(r.inv_b);

  -- C and D: a year of service each.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-C', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv_c;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv_c, 1, 'item', 'Langganan', 1, 1200, 0, v_next, v_end);
  perform public.post_sales_document(r.inv_c);
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-D', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv_d;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv_d, 1, 'item', 'Langganan', 1, 1200, 0, v_next, v_end);
  perform public.post_sales_document(r.inv_d);

  -- A note on C naming no line: RM600, half of it.
  perform pg_temp.cm_unlinked_note(r.org, r.cust, r.inv_c, 'CN-C1', 600);

  insert into t_cm select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cm;
begin
  select * into d from t_cm;

  -- -------------------------------------------------------------------
  -- Two quarters of the line: half of each month
  -- -------------------------------------------------------------------
  perform public.credit_sales_invoice(d.inv_a, jsonb_build_array(jsonb_build_object('line', d.la, 'quantity', 0.25)), 'Suku');
  perform pg_temp.check_eq('a quarter credited cancels a quarter of each month', pg_temp.cm_off(d.inv_a, 0.25), 0);
  perform public.credit_sales_invoice(d.inv_a, jsonb_build_array(jsonb_build_object('line', d.la, 'quantity', 0.25)), 'Suku lagi');
  perform pg_temp.check_true('and another quarter, a quarter more of each month as it was -- half, to the sen',
    not exists (select 1 from public.revenue_schedule_periods
                 where document_id = d.inv_a and cancelled_amount <> 2 * round(amount * 0.25, 2)));
  perform pg_temp.check_true('RM600 of the year cancelled, within a sen a month',
    abs((select sum(cancelled_amount) from public.revenue_schedule_periods where document_id = d.inv_a) - 600) <= 0.06);

  -- -------------------------------------------------------------------
  -- Goods credited: the service beside them untouched
  -- -------------------------------------------------------------------
  perform public.credit_sales_invoice(d.inv_b, jsonb_build_array(jsonb_build_object('line', d.gb, 'quantity', 1)), 'Barang pulang');
  perform pg_temp.check_eq('a note crediting the goods cancels none of the service',
    (select sum(cancelled_amount) from public.revenue_schedule_periods where document_id = d.inv_b), 0::numeric);
  perform public.credit_sales_invoice(d.inv_b, jsonb_build_array(jsonb_build_object('line', d.sb, 'quantity', 0.5)), 'Separuh khidmat');
  perform pg_temp.check_eq('and half the service credited cancels half of each of its months', pg_temp.cm_off(d.inv_b, 0.5), 0);

  -- -------------------------------------------------------------------
  -- A note naming no line: its share of the whole document, as before
  -- -------------------------------------------------------------------
  perform pg_temp.check_eq('RM600 credited of C naming no line cancels half of each month', pg_temp.cm_off(d.inv_c, 0.5), 0);

  -- -------------------------------------------------------------------
  -- The whole of it
  -- -------------------------------------------------------------------
  perform public.credit_sales_invoice(d.inv_d, null, 'Semua');
  perform pg_temp.check_eq('credited whole, every month is cancelled whole', pg_temp.cm_off(d.inv_d, 1), 0);
end $$;

-- -------------------------------------------------------------------
-- Never more than is left
-- -------------------------------------------------------------------
-- Another note on C naming no line, RM900, three quarters of it, on top
-- of the half already cancelled: as the database's owner, since no door
-- credits more than is left.
reset role;
select pg_temp.cm_unlinked_note((select org from t_cm), (select cust from t_cm), (select inv_c from t_cm), 'CN-C2', 900);
set local role authenticated;

do $$
declare d t_cm;
begin
  select * into d from t_cm;
  perform pg_temp.check_eq('three quarters on top of a half cancels what is left of each month, and no more',
    pg_temp.cm_off(d.inv_c, 1), 0);
  perform pg_temp.check_eq('the second note took the half that was left',
    (select sum(c.amount) from public.revenue_schedule_cancellations c
       join public.sales_documents n on n.id = c.cancelled_by_id
      where n.doc_no = 'CN-C2' and n.org_id = d.org),
    (select sum(amount) - sum(round(amount * 0.5, 2)) from public.revenue_schedule_periods where document_id = d.inv_c));
end $$;

rollback;
