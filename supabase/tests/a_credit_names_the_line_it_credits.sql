-- =====================================================================
-- iAkauntan :: a credit names the line it credits (0932)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_credit_names_the_line_it_credits.sql
--
-- What is left to credit on an invoice was counted by item and
-- description, and only from notes still `posted`. Two lines alike
-- shared one count, so crediting one refused the other; and a note
-- allocated to its invoice stopped counting, so the same line could be
-- credited again. As the owner with the role `authenticated`, and as
-- the database's owner for a note made some other way.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cl (
  org uuid, cust uuid, sup uuid, svc uuid,
  inv uuid, a uuid, b uuid, inv2 uuid, i2 uuid, inv3 uuid, i3 uuid,
  bill uuid, ba uuid, bb uuid, bill2 uuid, b2 uuid);
grant select on t_cl to authenticated;

-- One invoice or bill of the given lines, posted: each (price, qty).
create or replace function pg_temp.cl_invoice(p_org uuid, p_cust uuid, p_item uuid, p_no text, p_desc text, p_lines numeric[][])
returns uuid language plpgsql as $$
declare v uuid; i integer;
begin
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (p_org, 'invoice', p_no, pg_temp.today(), pg_temp.today(), p_cust, 'MYR', 1, 'draft') returning id into v;
  for i in 1 .. array_length(p_lines, 1) loop
    insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate)
    values (p_org, v, i, 'item', p_item, p_desc, p_lines[i][2], 'C62', p_lines[i][1], 0);
  end loop;
  perform public.post_sales_document(v);
  return v;
end $$;
create or replace function pg_temp.cl_bill(p_org uuid, p_sup uuid, p_item uuid, p_no text, p_desc text, p_lines numeric[][])
returns uuid language plpgsql as $$
declare v uuid; i integer;
begin
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (p_org, 'bill', p_no, pg_temp.today(), pg_temp.today(), p_sup, 'MYR', 1, 'draft') returning id into v;
  for i in 1 .. array_length(p_lines, 1) loop
    insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate)
    values (p_org, v, i, 'item', p_item, p_desc, p_lines[i][2], 'C62', p_lines[i][1], 0);
  end loop;
  perform public.post_purchase_document(v);
  return v;
end $$;

do $$
declare r t_cl;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Kredit Sebaris Sdn Bhd');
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

  -- Two lines alike, RM100 and RM500.
  r.inv := pg_temp.cl_invoice(r.org, r.cust, r.svc, 'INV-1', 'Khidmat', array[[100, 1], [500, 1]]);
  select id into r.a from public.sales_document_lines where document_id = r.inv and line_no = 1;
  select id into r.b from public.sales_document_lines where document_id = r.inv and line_no = 2;
  -- Two at RM100.
  r.inv2 := pg_temp.cl_invoice(r.org, r.cust, r.svc, 'INV-2', 'Khidmat', array[[100, 2]]);
  select id into r.i2 from public.sales_document_lines where document_id = r.inv2;
  -- Two at RM100, for a note made some other way.
  r.inv3 := pg_temp.cl_invoice(r.org, r.cust, r.svc, 'INV-3', 'Cetak', array[[100, 2]]);
  select id into r.i3 from public.sales_document_lines where document_id = r.inv3;

  r.bill := pg_temp.cl_bill(r.org, r.sup, r.svc, 'BIL-1', 'Khidmat', array[[100, 1], [500, 1]]);
  select id into r.ba from public.purchase_document_lines where document_id = r.bill and line_no = 1;
  select id into r.bb from public.purchase_document_lines where document_id = r.bill and line_no = 2;
  r.bill2 := pg_temp.cl_bill(r.org, r.sup, r.svc, 'BIL-2', 'Khidmat', array[[100, 2]]);
  select id into r.b2 from public.purchase_document_lines where document_id = r.bill2;

  insert into t_cl select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cl; v uuid;
begin
  select * into d from t_cl;

  -- -------------------------------------------------------------------
  -- Two lines alike are two lines
  -- -------------------------------------------------------------------
  v := public.credit_sales_invoice(d.inv, jsonb_build_array(jsonb_build_object('line', d.b, 'quantity', 1)), 'Satu');
  perform pg_temp.check_eq('the note names the line it credits',
    (select credits_line_id from public.sales_document_lines where document_id = v)::text, d.b::text);
  perform pg_temp.check_eq('with the RM500 line credited, the RM100 line alike is still all there',
    (select remaining from public.invoice_credit_remaining(d.inv) where line_id = d.a), 1::numeric);
  perform pg_temp.check_eq('and the RM500 line is not',
    (select remaining from public.invoice_credit_remaining(d.inv) where line_id = d.b), 0::numeric);
  v := public.credit_sales_invoice(d.inv, jsonb_build_array(jsonb_build_object('line', d.a, 'quantity', 1)), 'Dua');
  perform pg_temp.check_eq('so it is credited',
    (select total_amount from public.sales_documents where id = v), 100::numeric);
  -- Once posted the link does not move, even to another line of the
  -- same invoice: what is left to credit is counted from it.
  perform pg_temp.check_refused('a posted note''s line does not change the line it credits',
    format('update public.sales_document_lines set credits_line_id = %L where document_id = %L', d.b, v),
    'Line 1 of % cannot be changed: % is posted and its journal was built from this line''s credits_line_id%',
    '42501');
  perform pg_temp.check_eq('and the whole RM600 has come back',
    (select sum(total_amount) from public.sales_documents where original_invoice_id = d.inv), 600::numeric);
  perform pg_temp.check_refused('after which there is nothing left',
    format('select public.credit_sales_invoice(%L, null, %L)', d.inv, 'Lagi'),
    'There is nothing left to credit on INV-1.', '23514');

  -- -------------------------------------------------------------------
  -- A note allocated to its invoice still counts
  -- -------------------------------------------------------------------
  v := public.credit_sales_invoice(d.inv2, jsonb_build_array(jsonb_build_object('line', d.i2, 'quantity', 1)), 'Satu');
  perform public.allocate_credit_note(v, d.inv2, 100);
  perform pg_temp.check_eq('allocating the note moves it on from posted',
    (select status::text from public.sales_documents where id = v), 'completed');
  perform pg_temp.check_eq('and the one it credited is still credited',
    (select remaining from public.invoice_credit_remaining(d.inv2)), 1::numeric);
  v := public.credit_sales_invoice(d.inv2, null, 'Semua');
  perform pg_temp.check_eq('so crediting what is left credits the one left, not two',
    (select total_amount from public.sales_documents where id = v), 100::numeric);
  perform pg_temp.check_eq('and no more comes back than the invoice was',
    (select sum(total_amount) from public.sales_documents where original_invoice_id = d.inv2), 200::numeric);

  -- -------------------------------------------------------------------
  -- A bill the same
  -- -------------------------------------------------------------------
  v := public.credit_purchase_bill(d.bill, jsonb_build_array(jsonb_build_object('line', d.bb, 'quantity', 1)), 'Satu');
  perform pg_temp.check_eq('a bill''s note names the line it credits',
    (select credits_line_id from public.purchase_document_lines where document_id = v)::text, d.bb::text);
  perform pg_temp.check_eq('with its RM500 line credited, the bill''s RM500 line is spent',
    (select remaining from public.bill_credit_remaining(d.bill) where line_id = d.bb), 0::numeric);
  perform pg_temp.check_eq('and its RM100 line alike is not',
    (select remaining from public.bill_credit_remaining(d.bill) where line_id = d.ba), 1::numeric);
  v := public.credit_purchase_bill(d.bill, jsonb_build_array(jsonb_build_object('line', d.ba, 'quantity', 1)), 'Dua');
  perform pg_temp.check_eq('and its RM100 line alike is credited too',
    (select total_amount from public.purchase_documents where id = v), 100::numeric);
end $$;

reset role;

-- ---------------------------------------------------------------------
-- A bill's note moved on from posted; a note made some other way; and
-- the rule on the link, for every writer
-- ---------------------------------------------------------------------
do $$
declare d t_cl; v uuid; v_note uuid; v_inv_line uuid;
begin
  select * into d from t_cl;
  perform pg_temp.sign_in_as(pg_temp.test_user());

  v := public.credit_purchase_bill(d.bill2, jsonb_build_array(jsonb_build_object('line', d.b2, 'quantity', 1)), 'Satu');
  update public.purchase_documents set status = 'completed' where id = v;
  perform pg_temp.check_eq('a bill''s note settled in full still counts',
    (select remaining from public.bill_credit_remaining(d.bill2)), 1::numeric);

  -- A note naming no line of its own, as one made by hand or from a
  -- supplier's e-invoice: matched by its item and description, as before.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency,
                                      exchange_rate, status, original_invoice_id, parent_id)
  values (d.org, 'credit_note', 'CN-TANGAN', pg_temp.today(), pg_temp.today(), d.cust, 'MYR', 1, 'draft', d.inv3, d.inv3)
  returning id into v_note;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate)
  values (d.org, v_note, 1, 'item', d.svc, 'Cetak', 1, 'C62', 100, 0);
  perform public.post_sales_document(v_note);
  perform pg_temp.check_eq('a note naming no line is counted by its item and description',
    (select remaining from public.invoice_credit_remaining(d.inv3)), 1::numeric);

  -- The link names only a line of what the note credits.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency,
                                      exchange_rate, status, original_invoice_id, parent_id)
  values (d.org, 'credit_note', 'CN-SALAH', pg_temp.today(), pg_temp.today(), d.cust, 'MYR', 1, 'draft', d.inv3, d.inv3)
  returning id into v_note;
  perform pg_temp.check_refused('a credit note''s line may not name a line of another invoice',
    format('insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, credits_line_id) '
           'values (%L, %L, 1, %L, %L, %L, 1, %L, 100, 0, %L)', d.org, v_note, 'item', d.svc, 'Cetak', 'C62', d.i2),
    'A line of CN-SALAH may name only a line of the invoice it credits (INV-3), and this one named a line of INV-2. What is left to credit on an invoice or a bill is counted from these links.',
    '23514');
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, credits_line_id)
  values (d.org, v_note, 1, 'item', d.svc, 'Cetak', 1, 'C62', 100, 0, d.i3);
  perform pg_temp.check_eq('and may name one of its own invoice',
    (select count(*) from public.sales_document_lines where document_id = v_note and credits_line_id = d.i3), 1::bigint);
  perform pg_temp.check_refused('an invoice''s line names no line to credit',
    format('update public.sales_document_lines set credits_line_id = %L where id = %L', d.i2, d.i3),
    'A line of INV-3 may name only a line of the invoice it credits -- and it credits none, and this one named a line of INV-2.%',
    '23514');
  -- Nor a note of another kind tied to the invoice: only a credit
  -- note's lines are counted as credit.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency,
                                      exchange_rate, status, original_invoice_id, parent_id)
  values (d.org, 'debit_note', 'DN-1', pg_temp.today(), pg_temp.today(), d.cust, 'MYR', 1, 'draft', d.inv3, d.inv3)
  returning id into v_note;
  perform pg_temp.check_refused('a debit note tied to the invoice names no line to credit',
    format('insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, credits_line_id) '
           'values (%L, %L, 1, %L, %L, %L, 1, %L, 100, 0, %L)', d.org, v_note, 'item', d.svc, 'Cetak', 'C62', d.i3),
    'A line of DN-1 may name only a line of the invoice it credits -- and it credits none, and this one named a line of INV-3.%',
    '23514');
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency,
                                         exchange_rate, status, original_bill_id, parent_id)
  values (d.org, 'purchase_debit_note', 'PDN-1', pg_temp.today(), pg_temp.today(), d.sup, 'MYR', 1, 'draft', d.bill2, d.bill2)
  returning id into v_note;
  perform pg_temp.check_refused('nor a purchase debit note tied to the bill',
    format('insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, credits_line_id) '
           'values (%L, %L, 1, %L, %L, %L, 1, %L, 100, 0, %L)', d.org, v_note, 'item', d.svc, 'Khidmat', 'C62', d.b2),
    'A line of PDN-1 may name only a line of the bill it credits -- and it credits none, and this one named a line of BIL-2.%',
    '23514');
  perform pg_temp.check_refused('a bill''s line names none either',
    format('update public.purchase_document_lines set credits_line_id = %L where id = %L', d.ba, d.b2),
    'A line of BIL-2 may name only a line of the bill it credits -- and it credits none, and this one named a line of BIL-1.%',
    '23514');
end $$;

rollback;
