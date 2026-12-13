-- =====================================================================
-- iAkauntan :: cost of sales is in ringgit, as bought (0935)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/cost_of_sales_is_in_ringgit_as_bought.sql
--
-- An item's `average_cost` is ringgit: a bill in dollars is turned into
-- ringgit at the bill's rate before the goods reach the shelf. A sale
-- in dollars took its cost of sales as that cost times the SALE's rate
-- as well, so 1310 gave up four and a half times what the shelf did. As
-- the owner with the role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_cr (org uuid, sup uuid, cust uuid, wh uuid, a uuid, b uuid);
grant select on t_cr to authenticated;

-- A posted bill or invoice of one stock line.
create or replace function pg_temp.cr_bill(p_item uuid, p_no text, p_cur text, p_rate numeric, p_qty numeric, p_price numeric)
returns uuid language plpgsql as $$
declare d t_cr; v uuid;
begin
  select * into d from t_cr;
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (d.org, 'bill', p_no, pg_temp.today(), pg_temp.today(), d.sup, p_cur, p_rate, 'draft') returning id into v;
  insert into public.purchase_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price, warehouse_id, tax_rate)
  values (d.org, v, 1, 'item', p_item, 'Barang', p_qty, p_price, d.wh, 0);
  perform public.post_purchase_document(v);
  return v;
end $$;
create or replace function pg_temp.cr_sell(p_item uuid, p_no text, p_cur text, p_rate numeric, p_qty numeric, p_price numeric)
returns uuid language plpgsql as $$
declare d t_cr; v uuid;
begin
  select * into d from t_cr;
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (d.org, 'invoice', p_no, pg_temp.today(), pg_temp.today(), d.cust, p_cur, p_rate, 'draft') returning id into v;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, item_id, description, quantity, unit_price, warehouse_id, tax_rate)
  values (d.org, v, 1, 'item', p_item, 'Barang', p_qty, p_price, d.wh, 0);
  perform public.post_sales_document(v);
  return v;
end $$;

-- What an account holds, in ringgit.
create or replace function pg_temp.cr_acct(p_org uuid, p_code text)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.code = p_code
$$;
-- What the shelf holds, in ringgit.
create or replace function pg_temp.cr_shelf(p_org uuid)
returns numeric language sql as $$
  select coalesce(sum(s.value), 0) from public.stock_on_hand(p_org) s
$$;

do $$
declare r t_cr;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Kos Ringgit Sdn Bhd');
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
  values (r.org, 'B', 'Barang B', 'stock', true, 'C62', 60) returning id into r.b;
  insert into t_cr select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_cr; v_inv uuid; v_cn uuid;
begin
  select * into d from t_cr;

  -- Ten of A at RM25, in ringgit; four of B at USD10, at 4.0 -- RM40.
  perform pg_temp.cr_bill(d.a, 'BIL-1', 'MYR', 1, 10, 25);
  perform pg_temp.cr_bill(d.b, 'BIL-2', 'USD', 4.0, 4, 10);
  perform pg_temp.check_eq('B is held at the ringgit it was bought for',
    (select average_cost from public.items where id = d.b), 40::numeric);
  perform pg_temp.check_eq('1310 holds what the shelf holds',
    pg_temp.cr_acct(d.org, '1310'), pg_temp.cr_shelf(d.org));

  -- -------------------------------------------------------------------
  -- Sold in dollars
  -- -------------------------------------------------------------------
  v_inv := pg_temp.cr_sell(d.a, 'INV-1', 'USD', 4.5, 3, 10);
  perform pg_temp.check_eq('three of A sold in dollars at 4.5 cost RM75, what came off the shelf',
    pg_temp.cr_acct(d.org, '5200'), 75::numeric);
  perform pg_temp.check_eq('so 1310 gave up RM75 and holds RM335',
    pg_temp.cr_acct(d.org, '1310'), 335::numeric);
  perform pg_temp.check_eq('which is what the shelf holds',
    pg_temp.cr_acct(d.org, '1310'), pg_temp.cr_shelf(d.org));
  perform pg_temp.check_eq('the revenue is still the sale at its own rate',
    -pg_temp.cr_acct(d.org, '4100'), 135::numeric);

  -- -------------------------------------------------------------------
  -- Credited in dollars
  -- -------------------------------------------------------------------
  v_cn := public.credit_sales_invoice(v_inv,
    jsonb_build_array(jsonb_build_object('line', (select id from public.sales_document_lines where document_id = v_inv), 'quantity', 1)),
    'Satu pulang');
  perform pg_temp.check_eq('the note is in dollars at the invoice''s rate',
    (select currency || ' ' || exchange_rate::numeric(10, 2) from public.sales_documents where id = v_cn), 'USD 4.50');
  perform pg_temp.check_eq('one of A back takes RM25 off the cost of sales',
    pg_temp.cr_acct(d.org, '5200'), 50::numeric);
  perform pg_temp.check_eq('and puts RM25 back on 1310, as on the shelf',
    pg_temp.cr_acct(d.org, '1310'), pg_temp.cr_shelf(d.org));

  -- -------------------------------------------------------------------
  -- Bought in dollars, sold in another currency
  -- -------------------------------------------------------------------
  perform pg_temp.cr_sell(d.b, 'INV-2', 'SGD', 3.3, 1, 20);
  perform pg_temp.check_eq('one of B, bought in dollars and sold in Singapore dollars at 3.3, cost RM40',
    pg_temp.cr_acct(d.org, '5200'), 90::numeric);
  perform pg_temp.check_eq('1310 still holds what the shelf does',
    pg_temp.cr_acct(d.org, '1310'), pg_temp.cr_shelf(d.org));

  -- -------------------------------------------------------------------
  -- Sold in ringgit, as before
  -- -------------------------------------------------------------------
  perform pg_temp.cr_sell(d.a, 'INV-3', 'MYR', 1, 2, 40);
  perform pg_temp.check_eq('two of A in ringgit cost RM50, as they always did',
    pg_temp.cr_acct(d.org, '5200'), 140::numeric);
  perform pg_temp.check_eq('and at the end 1310 and the shelf agree: RM270',
    pg_temp.cr_acct(d.org, '1310'), 270::numeric);
  perform pg_temp.check_eq('to the sen',
    pg_temp.cr_shelf(d.org), 270::numeric);
end $$;

rollback;
