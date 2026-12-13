-- =====================================================================
-- iAkauntan :: a void puts the goods back (0936)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_void_puts_the_goods_back.sql
--
-- Voiding an invoice reversed its journal, which put the goods' cost
-- back on 1310, and left the goods off the shelf: the shelf said they
-- had gone and 1310 said they had not. A bundle's parts, costed in a
-- journal of their own, kept their cost in 5200 as well. As the owner
-- with the role `authenticated`.
--
-- Throughout, 1310 is held to what the shelf says it holds.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_vg (org uuid, sup uuid, cust uuid, wh uuid,
                             a uuid, mug uuid, tin uuid, set_ uuid, lot uuid, svc uuid);
grant select on t_vg to authenticated;

-- A posted bill of one line, its batches named if given.
create or replace function pg_temp.vg_bill(p_item uuid, p_no text, p_qty numeric, p_price numeric, p_lots jsonb default null)
returns void language plpgsql as $$
declare d t_vg; v uuid; v_line uuid;
begin
  select * into d from t_vg;
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (d.org, 'bill', p_no, pg_temp.today(), pg_temp.today(), d.sup, 'MYR', 1, 'draft') returning id into v;
  insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price, warehouse_id, tax_rate)
  values (d.org, v, 1, 'item', p_item, 'Barang', p_qty, p_price, d.wh, 0) returning id into v_line;
  if p_lots is not null then
    perform public.set_line_lots('purchase_document_lines', v_line, p_lots);
  end if;
  perform public.post_purchase_document(v);
end $$;

-- A posted invoice of one line, its batches named if given.
create or replace function pg_temp.vg_sell(p_item uuid, p_no text, p_qty numeric, p_price numeric, p_lots jsonb default null, p_on date default null)
returns uuid language plpgsql as $$
declare d t_vg; v uuid; v_line uuid;
begin
  select * into d from t_vg;
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (d.org, 'invoice', p_no, coalesce(p_on, pg_temp.today()), coalesce(p_on, pg_temp.today()), d.cust, 'MYR', 1, 'draft') returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price, warehouse_id, tax_rate)
  values (d.org, v, 1, 'item', p_item, 'Barang', p_qty, p_price, d.wh, 0) returning id into v_line;
  if p_lots is not null then
    perform public.set_line_lots('sales_document_lines', v_line, p_lots);
  end if;
  perform public.post_sales_document(v);
  return v;
end $$;

create or replace function pg_temp.vg_acct(p_org uuid, p_code text)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.code = p_code
$$;
create or replace function pg_temp.vg_shelf(p_org uuid)
returns numeric language sql as $$
  select coalesce(sum(s.value), 0) from public.stock_on_hand(p_org) s
$$;
create or replace function pg_temp.vg_on_hand(p_item uuid)
returns numeric language sql as $$
  select coalesce(sum(quantity), 0) from public.stock_movements where item_id = p_item
$$;
create or replace function pg_temp.vg_batch(p_item uuid, p_ref text)
returns numeric language sql as $$
  select coalesce(sum(b.quantity), 0) from public.v_lot_balances b
   where b.item_id = p_item and b.lot_ref = p_ref
$$;
-- The movements a void wrote for a document.
create or replace function pg_temp.vg_undone(p_doc uuid)
returns integer language sql as $$
  select count(*)::integer from public.stock_movements
   where source_id = p_doc and notes like 'Void of %'
$$;

do $$
declare r t_vg;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Barang Pulang Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'purchases', 'accounting', 'inventory']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.warehouses (org_id, code, name, is_default) values (r.org, 'MAIN', 'Stor', true) returning id into r.wh;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'SUP', 'Pembekal', 'supplier') returning id into r.sup;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'A', 'Barang A', 'stock', true, 'C62', 40) returning id into r.a;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'MUG', 'Mug', 'stock', true, 'C62', 12) returning id into r.mug;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price, tracking)
  values (r.org, 'TIN', 'Tin', 'stock', true, 'C62', 20, 'batch') returning id into r.tin;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'SET', 'Set hadiah', 'non_stock', false, 'C62', 60) returning id into r.set_;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price, tracking)
  values (r.org, 'LOT', 'Barang berkelompok', 'stock', true, 'C62', 15, 'batch') returning id into r.lot;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'SVC', 'Khidmat', 'service', false, 'C62', 100) returning id into r.svc;
  insert into t_vg select r.*;

  perform pg_temp.vg_bill(r.a,   'BIL-1', 10, 25);
  perform pg_temp.vg_bill(r.mug, 'BIL-2', 20, 10);
  perform pg_temp.vg_bill(r.tin, 'BIL-3', 20, 15,
    format('[{"lot_ref":"T-LAMA","quantity":10,"expiry_date":"%s"},{"lot_ref":"T-BARU","quantity":10,"expiry_date":"%s"}]',
           pg_temp.today() + 30, pg_temp.today() + 300)::jsonb);
  perform pg_temp.vg_bill(r.lot, 'BIL-4', 10, 8, '[{"lot_ref":"L-1","quantity":10}]'::jsonb);
  perform public.upsert_item_bundle(r.org, r.set_, jsonb_build_array(
    jsonb_build_object('item', r.mug, 'quantity', 1),
    jsonb_build_object('item', r.tin, 'quantity', 1)));
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_vg; v uuid; v_cn uuid; v_rev uuid;
begin
  select * into d from t_vg;
  perform pg_temp.check_eq('to begin, 1310 holds what the shelf does',
    pg_temp.vg_acct(d.org, '1310'), pg_temp.vg_shelf(d.org));

  -- -------------------------------------------------------------------
  -- An invoice of goods
  -- -------------------------------------------------------------------
  -- Sold five days ago, voided today.
  v := pg_temp.vg_sell(d.a, 'INV-1', 3, 40, null, pg_temp.today() - 5);
  perform pg_temp.check_eq('three of A sold leave seven', pg_temp.vg_on_hand(d.a), 7::numeric);
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('voided, the three are back on the shelf', pg_temp.vg_on_hand(d.a), 10::numeric);
  perform pg_temp.check_eq('and 1310 and the shelf agree',
    pg_temp.vg_acct(d.org, '1310'), pg_temp.vg_shelf(d.org));
  select r.id into v_rev from public.gl_entries r
   where r.reversed_entry_id = (select gl_entry_id from public.sales_documents where id = v);
  perform pg_temp.check_eq('the void wrote one movement for it', pg_temp.vg_undone(v), 1);
  perform pg_temp.check_true('a return of three at RM25, dated today with the reversal and tied to it, on the same line',
    (select m.movement_type = 'sales_return' and m.quantity = 3 and m.unit_cost = 25
            and m.movement_date = app.today() and m.gl_entry_id = v_rev
            and m.source_table = 'sales_documents'
            and m.source_line_id = (select id from public.sales_document_lines where document_id = v)
       from public.stock_movements m where m.source_id = v and m.notes like 'Void of %'));

  -- -------------------------------------------------------------------
  -- The cost has moved since the sale
  -- -------------------------------------------------------------------
  -- Two sold at RM25, then ten bought at RM31. They come back at what
  -- they went out at, which is what the reversal puts back on 1310.
  v := pg_temp.vg_sell(d.a, 'INV-2', 2, 40);
  perform pg_temp.vg_bill(d.a, 'BIL-5', 10, 31);
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('they come back at the RM25 they went out at',
    (select unit_cost from public.stock_movements where source_id = v and notes like 'Void of %'), 25::numeric);
  perform pg_temp.check_eq('twenty of A, RM560 on the shelf',
    (select s.value from public.stock_on_hand(d.org) s where s.item_id = d.a), 560::numeric);
  perform pg_temp.check_eq('and 1310 still agrees',
    pg_temp.vg_acct(d.org, '1310'), pg_temp.vg_shelf(d.org));

  -- -------------------------------------------------------------------
  -- A bundle: its parts, their own journal, and a batch
  -- -------------------------------------------------------------------
  v := pg_temp.vg_sell(d.set_, 'INV-3', 2, 60);
  perform pg_temp.check_eq('two sets take two mugs', pg_temp.vg_on_hand(d.mug), 18::numeric);
  perform pg_temp.check_eq('and two tins from the batch that expires first', pg_temp.vg_batch(d.tin, 'T-LAMA'), 8::numeric);
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('voided, the mugs are back', pg_temp.vg_on_hand(d.mug), 20::numeric);
  perform pg_temp.check_eq('and the tins', pg_temp.vg_on_hand(d.tin), 20::numeric);
  perform pg_temp.check_eq('to the batch they came from', pg_temp.vg_batch(d.tin, 'T-LAMA'), 10::numeric);
  perform pg_temp.check_eq('and not another', pg_temp.vg_batch(d.tin, 'T-BARU'), 10::numeric);
  perform pg_temp.check_eq('the parts come back as assembled, two movements',
    (select string_agg(distinct movement_type::text, ',') || ' ' || count(*) from public.stock_movements
      where source_id = v and notes like 'Void of %'), 'assembly_in 2');
  perform pg_temp.check_eq('the parts'' own journal is reversed with the invoice''s',
    (select count(*)::integer from public.gl_entries r
      where r.is_reversal
        and r.reversed_entry_id in (select e.id from public.gl_entries e
                                     where e.source_table = 'sales_documents' and e.source_id = v)), 2);
  perform pg_temp.check_eq('so 1310 and the shelf agree',
    pg_temp.vg_acct(d.org, '1310'), pg_temp.vg_shelf(d.org));

  -- -------------------------------------------------------------------
  -- A line whose batch was named
  -- -------------------------------------------------------------------
  v := pg_temp.vg_sell(d.lot, 'INV-4', 4, 15, '[{"lot_ref":"L-1","quantity":4}]'::jsonb);
  perform pg_temp.check_eq('four from L-1', pg_temp.vg_batch(d.lot, 'L-1'), 6::numeric);
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('voided, L-1 holds ten again', pg_temp.vg_batch(d.lot, 'L-1'), 10::numeric);

  -- -------------------------------------------------------------------
  -- A credit note voided takes out again what it put back
  -- -------------------------------------------------------------------
  v := pg_temp.vg_sell(d.a, 'INV-5', 4, 40);
  v_cn := public.credit_sales_invoice(v,
    jsonb_build_array(jsonb_build_object('line', (select id from public.sales_document_lines where document_id = v), 'quantity', 1)),
    'Satu pulang');
  perform pg_temp.check_eq('four sold and one credited leave seventeen', pg_temp.vg_on_hand(d.a), 17::numeric);
  perform public.void_sales_document(v_cn, 'Silap');
  perform pg_temp.check_eq('the note voided, the one it put back goes out again', pg_temp.vg_on_hand(d.a), 16::numeric);
  perform pg_temp.check_eq('as a delivery',
    (select movement_type::text from public.stock_movements where source_id = v_cn and notes like 'Void of %'), 'sales_delivery');
  perform pg_temp.check_eq('1310 agrees',
    pg_temp.vg_acct(d.org, '1310'), pg_temp.vg_shelf(d.org));
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('and the invoice voided after it, all twenty are back', pg_temp.vg_on_hand(d.a), 20::numeric);

  -- -------------------------------------------------------------------
  -- Dated ahead
  -- -------------------------------------------------------------------
  -- An invoice dated five days ahead is reversed on its own day, not
  -- before it (0888), and its goods come back that day too.
  v := pg_temp.vg_sell(d.a, 'INV-7', 1, 40, null, pg_temp.today() + 5);
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('an invoice dated ahead has its goods back on its own day, with its reversal',
    (select movement_date::text from public.stock_movements where source_id = v and notes like 'Void of %'),
    (pg_temp.today() + 5)::text);

  -- -------------------------------------------------------------------
  -- Only what the document moved
  -- -------------------------------------------------------------------
  v := pg_temp.vg_sell(d.svc, 'INV-6', 1, 100);
  perform public.void_sales_document(v, 'Silap');
  perform pg_temp.check_eq('an invoice of a service moved nothing and the void moves nothing',
    pg_temp.vg_undone(v), 0);
  perform pg_temp.check_refused('a second void is refused before it can put anything back twice',
    format('select public.void_sales_document(%L, %L)', v, 'Lagi'),
    'Journal % has already been reversed');
  perform pg_temp.check_eq('at the end, 1310 and the shelf agree to the sen',
    pg_temp.vg_acct(d.org, '1310'), pg_temp.vg_shelf(d.org));
  perform pg_temp.check_eq('and the cost of sales is nothing, every sale voided',
    pg_temp.vg_acct(d.org, '5200'), 0::numeric);
end $$;

rollback;
