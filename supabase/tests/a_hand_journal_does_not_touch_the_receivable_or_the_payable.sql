-- =====================================================================
-- iAkauntan :: a hand journal does not touch the receivable or the
-- payable (0945)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_hand_journal_does_not_touch_the_receivable_or_the_payable.sql
--
-- A manual journal, or a recurring journal's template, could post to
-- the receivable or payable control account: the ledger moved, no
-- document did, and the aged listing stopped adding up to its control
-- account. As the owner with the role `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_hj (org uuid, cust uuid, inv uuid, special uuid, rj uuid);
grant select on t_hj to authenticated;

create or replace function pg_temp.hj_acct(p_org uuid, p_code text)
returns uuid language sql as $$
  select id from public.accounts where org_id = p_org and code = p_code
$$;
create or replace function pg_temp.hj_lines(p_dr uuid, p_cr uuid)
returns jsonb language sql as $$
  select jsonb_build_array(
    jsonb_build_object('account_id', p_dr, 'debit', 300, 'credit', 0),
    jsonb_build_object('account_id', p_cr, 'debit', 0, 'credit', 300))
$$;
create or replace function pg_temp.hj_post(p_org uuid, p_lines jsonb)
returns text language sql as $$
  select format('select public.post_manual_journal(%L, %L, %L::jsonb, %L, null)',
                p_org, pg_temp.today(), p_lines, 'Pelarasan')
$$;
create or replace function pg_temp.hj_1210(p_org uuid)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.account_subtype = 'accounts_receivable'
$$;

do $$
declare r t_hj;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Jurnal Tangan Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type) values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-1', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (r.org, r.inv, 1, 'item', 'Khidmat', 1, 1000, 0);
  perform public.post_sales_document(r.inv);

  -- A receivable of the customer's own, beside 1210.
  insert into public.accounts (org_id, code, name, account_type, account_subtype, parent_id, is_group)
  values (r.org, '1215', 'Penghutang Khas', 'asset', 'accounts_receivable',
          (select parent_id from public.accounts where org_id = r.org and code = '1210'), false)
  returning id into r.special;
  update public.contacts set receivable_account_id = r.special where id = r.cust;

  insert into t_hj select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_hj; v_ar numeric;
begin
  select * into d from t_hj;
  v_ar := pg_temp.hj_1210(d.org);

  -- -------------------------------------------------------------------
  -- A manual journal
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('a manual journal does not post to the receivable',
    pg_temp.hj_post(d.org, pg_temp.hj_lines(pg_temp.hj_acct(d.org, '1210'), pg_temp.hj_acct(d.org, '4100'))),
    '1210 % is a control account: what it holds is what the invoices, bills, receipts and payments say%', '23514');
  perform pg_temp.check_refused('nor to the payable',
    pg_temp.hj_post(d.org, pg_temp.hj_lines(pg_temp.hj_acct(d.org, '6900'), pg_temp.hj_acct(d.org, '2110'))),
    '2110 % is a control account%', '23514');
  perform pg_temp.check_refused('nor to a customer''s receivable of its own',
    pg_temp.hj_post(d.org, pg_temp.hj_lines(d.special, pg_temp.hj_acct(d.org, '4100'))),
    '1215 Penghutang Khas is a control account%', '23514');
  perform pg_temp.check_eq('so the receivable is still what the invoice says',
    pg_temp.hj_1210(d.org), v_ar);
  perform pg_temp.check_eq('and the aged listing still adds up to it',
    (select coalesce(sum(outstanding), 0) from public.report_ar_aging(d.org, pg_temp.today())), v_ar);

  execute pg_temp.hj_post(d.org, pg_temp.hj_lines(pg_temp.hj_acct(d.org, '6900'), pg_temp.hj_acct(d.org, '4100')));
  perform pg_temp.check_eq('a journal between other accounts posts as before',
    (select count(*)::integer from public.gl_entries where org_id = d.org and source = 'manual'), 1);

  -- -------------------------------------------------------------------
  -- A recurring journal's template
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('a recurring template does not name the receivable',
    format($q$insert into public.recurring_journals (org_id, name, frequency, start_date, next_run_date, template, auto_post, is_active)
              values (%L, 'Bulanan', 'monthly', %L, %L, %L::jsonb, true, true)$q$,
           d.org, pg_temp.today(), pg_temp.today(),
           jsonb_build_object('lines', pg_temp.hj_lines(pg_temp.hj_acct(d.org, '1210'), pg_temp.hj_acct(d.org, '4100')))),
    '1210 % is a control account%', '23514');
  insert into public.recurring_journals (org_id, name, frequency, start_date, next_run_date, template, auto_post, is_active)
  values (d.org, 'Sewa', 'monthly', pg_temp.today() + 1, pg_temp.today() + 1,
          jsonb_build_object('lines', pg_temp.hj_lines(pg_temp.hj_acct(d.org, '6900'), pg_temp.hj_acct(d.org, '4100'))), true, true);
  perform pg_temp.check_true('one between other accounts is kept',
    exists (select 1 from public.recurring_journals where org_id = d.org and name = 'Sewa'));
  perform pg_temp.check_refused('and is not changed to name the payable afterwards',
    format($q$update public.recurring_journals set template = %L::jsonb where org_id = %L and name = 'Sewa'$q$,
           jsonb_build_object('lines', pg_temp.hj_lines(pg_temp.hj_acct(d.org, '6900'), pg_temp.hj_acct(d.org, '2110'))), d.org),
    '2110 % is a control account%', '23514');
end $$;

rollback;
