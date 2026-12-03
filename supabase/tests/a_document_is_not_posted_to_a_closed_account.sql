-- =====================================================================
-- iAkauntan :: a document is not posted to a closed account (0929)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_document_is_not_posted_to_a_closed_account.sql
--
-- A goods received note is posted when the goods arrive and billed
-- later. Before `0929` an account its service line named could be
-- closed in between, and the bill raised from the note -- carrying the
-- line's account on, as `0923` allows -- posted into the closed
-- account. As the owner with the role `authenticated`, and as the
-- database's owner.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_dc (
  org uuid, wh uuid, sup uuid, cust uuid, svc uuid, tile uuid,
  khas uuid, jualan uuid, rent uuid, grn uuid, inv uuid, tidur uuid, bill2 uuid);
grant select on t_dc to authenticated;

do $$
declare r t_dc; v_po uuid;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Tutup Dahulu Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['accounting', 'inventory', 'purchases', 'sales']) m
  on conflict (org_id, module_code) do update set is_enabled = true;

  insert into public.accounts (org_id, code, name, account_type, account_subtype, parent_id)
  select r.org, '6289', 'Belanja Khas', 'expense', 'operating_expense', a.parent_id
    from public.accounts a where a.org_id = r.org and a.code = '6200'
  returning id into r.khas;
  insert into public.accounts (org_id, code, name, account_type, account_subtype, parent_id)
  select r.org, '4189', 'Jualan Khas', 'revenue', 'sales', a.parent_id
    from public.accounts a where a.org_id = r.org and a.code = '4100'
  returning id into r.jualan;
  select id into r.rent from public.accounts where org_id = r.org and code = '6200';
  -- And one merely switched off, as accounts were put out of use before
  -- there was a way to close one.
  insert into public.accounts (org_id, code, name, account_type, account_subtype, parent_id)
  select r.org, '6288', 'Belanja Tidur', 'expense', 'operating_expense', a.parent_id
    from public.accounts a where a.org_id = r.org and a.code = '6200'
  returning id into r.tidur;

  insert into public.warehouses (org_id, code, name, is_default)
  values (r.org, 'MAIN', 'Stor', true) returning id into r.wh;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'SUP', 'Pembekal', 'supplier') returning id into r.sup;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'PASANG', 'Pemasangan', 'service', false, 'C62', 80) returning id into r.svc;
  insert into public.items (org_id, code, name, item_type, track_inventory, uom_code, unit_price)
  values (r.org, 'TILE', 'Jubin', 'stock', true, 'C62', 20) returning id into r.tile;

  -- Ten tiles and their fitting, ordered and received; not yet billed.
  insert into public.purchase_documents
    (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'purchase_order', 'PO-1', pg_temp.today(), r.sup, 'MYR', 1, 'draft')
  returning id into v_po;
  insert into public.purchase_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, warehouse_id, account_id)
  values (r.org, v_po, 1, 'item', r.tile, 'Jubin', 10, 'C62', 10, r.wh, null),
         (r.org, v_po, 2, 'item', r.svc, 'Pasang', 1, 'C62', 80, r.wh, r.khas);
  update public.purchase_documents set status = 'posted' where id = v_po;
  r.grn := public.transfer_document(v_po, 'goods_received');
  perform public.post_goods_received(r.grn);

  -- An invoice whose line named an account before there was a rule
  -- against naming a closed one: written with `0923` off.
  insert into public.sales_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-LAMA', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft')
  returning id into r.inv;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, account_id)
  values (r.org, r.inv, 1, 'item', r.svc, 'Khidmat', 1, 'C62', 100, 0, null);
  perform public.retire_account(r.jualan);
  alter table public.sales_document_lines disable trigger a_closed_account_takes_no_new_name;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, line_type, item_id, description, quantity, uom_code, unit_price, tax_rate, account_id)
  values (r.org, r.inv, 2, 'item', r.svc, 'Khidmat khas', 1, 'C62', 50, 0, r.jualan);
  alter table public.sales_document_lines enable trigger a_closed_account_takes_no_new_name;

  -- A bill with two such lines: the one switched off first, then one on
  -- an account closed outright.
  update public.accounts set is_active = false where id = r.tidur;
  insert into public.purchase_documents
    (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'bill', 'BIL-LAMA', pg_temp.today(), pg_temp.today(), r.sup, 'MYR', 1, 'draft')
  returning id into r.bill2;
  alter table public.purchase_document_lines disable trigger a_closed_account_takes_no_new_name;
  insert into public.purchase_document_lines
    (org_id, document_id, line_no, line_type, description, quantity, uom_code, unit_price, tax_rate, account_id)
  values (r.org, r.bill2, 1, 'item', 'Lama', 1, 'C62', 30, 0, r.rent),
         (r.org, r.bill2, 2, 'item', 'Tidur', 1, 'C62', 20, 0, r.tidur),
         (r.org, r.bill2, 3, 'item', 'Tutup', 1, 'C62', 10, 0, r.jualan);
  alter table public.purchase_document_lines enable trigger a_closed_account_takes_no_new_name;

  insert into t_dc select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_dc; v_bill uuid; v_no text; v_line uuid;
begin
  select * into d from t_dc;

  -- Closing is not held up by a note nobody has billed yet.
  perform pg_temp.check_eq('an account an unbilled goods received note names still closes',
    public.retire_account(d.khas), 'closed');

  v_bill := public.transfer_document(d.grn, 'bill');
  select doc_no into v_no from public.purchase_documents where id = v_bill;
  perform pg_temp.check_eq('the bill raised from the note carries the closed account on',
    (select count(*) from public.purchase_document_lines
      where document_id = v_bill and account_id = d.khas),
    1::bigint);

  perform pg_temp.check_refused('a bill is not posted while a line names a closed account',
    format('select public.post_purchase_document(%L)', v_bill),
    'Bill ' || v_no || ' is not posted while line 2 names 6289 Belanja Khas, which is closed: what it posts there would land in an account that is out of use. Code that line to an open account, then post it.',
    '23514');
  perform pg_temp.check_eq('so it is still unposted',
    (select count(*) from public.purchase_documents where id = v_bill and gl_entry_id is null and status = 'draft'),
    1::bigint);
  perform pg_temp.check_eq('and nothing landed in the closed account',
    (select count(*) from public.gl_lines where account_id = d.khas), 0::bigint);

  -- Coded to an open account, it posts, and the fitting lands there.
  select id into v_line from public.purchase_document_lines
   where document_id = v_bill and account_id = d.khas;
  update public.purchase_document_lines set account_id = d.rent where id = v_line;
  perform public.post_purchase_document(v_bill);
  perform pg_temp.check_eq('coded to an open account, the bill posts',
    (select count(*) from public.purchase_documents where id = v_bill and gl_entry_id is not null),
    1::bigint);
  perform pg_temp.check_eq('and its fitting lands in the open account',
    (select sum(l.debit - l.credit) from public.gl_lines l
       join public.purchase_documents p on p.gl_entry_id = l.entry_id
      where p.id = v_bill and l.account_id = d.rent),
    80::numeric);
  perform pg_temp.check_eq('with the closed account still empty',
    (select count(*) from public.gl_lines where account_id = d.khas), 0::bigint);

  -- The same of a sale, on its second line.
  perform pg_temp.check_refused('an invoice is not posted while a line names a closed account',
    format('select public.post_sales_document(%L)', d.inv),
    'Invoice INV-LAMA is not posted while line 2 names 4189 Jualan Khas, which is closed:%',
    '23514');
  perform pg_temp.check_refused('nor one whose line names an account only switched off, the first such line named',
    format('select public.post_purchase_document(%L)', d.bill2),
    'Bill BIL-LAMA is not posted while line 2 names 6288 Belanja Tidur, which is closed:%',
    '23514');
  perform pg_temp.check_eq('and nothing landed in it either',
    (select count(*) from public.gl_lines where account_id = d.jualan), 0::bigint);
end $$;

reset role;

-- For every writer.
do $$
declare d t_dc;
begin
  select * into d from t_dc;
  perform pg_temp.check_refused('the database''s owner does not post it there either',
    format('select public.post_sales_document(%L)', d.inv),
    'Invoice INV-LAMA is not posted while line 2 names 4189 Jualan Khas, which is closed:%',
    '23514');
  -- With the line coded to an open account, the owner posts it.
  update public.sales_document_lines set account_id = null where document_id = d.inv and line_no = 2;
  perform public.post_sales_document(d.inv);
  perform pg_temp.check_eq('coded again, it posts',
    (select count(*) from public.sales_documents where id = d.inv and gl_entry_id is not null),
    1::bigint);
end $$;

rollback;
