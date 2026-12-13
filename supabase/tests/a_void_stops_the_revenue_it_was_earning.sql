-- =====================================================================
-- iAkauntan :: a void stops the revenue it was earning (0937)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_void_stops_the_revenue_it_was_earning.sql
--
-- A line with a service period credits deferred revenue (2127), and a
-- schedule releases it into revenue month by month. Voiding the
-- invoice reversed its journal and left the schedule running: what had
-- been recognised stayed in revenue, 2127 went below nothing, and the
-- months to come went on releasing a void sale. As the owner with the
-- role `authenticated`.
--
-- How many months have ended by today moves with the date, so the
-- amounts are read from the schedule rather than written down here.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_vr (org uuid, cust uuid, other uuid, inv1 uuid, inv2 uuid, inv3 uuid);
grant select on t_vr to authenticated;

create or replace function pg_temp.vr_acct(p_org uuid, p_account uuid)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0) from public.gl_lines l
   where l.org_id = p_org and l.account_id = p_account
$$;
create or replace function pg_temp.vr_code(p_org uuid, p_code text)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.code = p_code
$$;

do $$
declare r t_vr; v_start date := date_trunc('month', pg_temp.today() - 70)::date;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Hasil Tertunda Sdn Bhd');
  perform public.create_fiscal_year(r.org, (date_trunc('year', pg_temp.today()) - interval '1 year')::date);
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform public.create_fiscal_year(r.org, (date_trunc('year', pg_temp.today()) + interval '1 year')::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 400, pg_temp.today() + 400);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;
  -- A second revenue account, so what is taken back goes to each.
  select a.id into r.other from public.accounts a
   where a.org_id = r.org and a.account_type = 'revenue' and a.code <> '4100' and a.is_active
     and not a.is_group and a.deleted_at is null
   order by a.code limit 1;

  -- A year of service from the start of the month seventy days ago:
  -- RM1200 to 4100 and RM600 to the other account.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-1', pg_temp.today() - 70, pg_temp.today() - 70, r.cust, 'MYR', 1, 'draft') returning id into r.inv1;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end, account_id)
  values (r.org, r.inv1, 1, 'item', 'Langganan', 1, 1200, 0, v_start, (v_start + interval '12 months' - interval '1 day')::date, null),
         (r.org, r.inv1, 2, 'item', 'Sokongan', 1, 600, 0, v_start, (v_start + interval '12 months' - interval '1 day')::date, r.other);
  perform public.post_sales_document(r.inv1);

  -- A year from next month: nothing recognised by today.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-2', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv2;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv2, 1, 'item', 'Langganan depan', 1, 1200, 0,
          (date_trunc('month', pg_temp.today()) + interval '1 month')::date,
          (date_trunc('month', pg_temp.today()) + interval '13 months' - interval '1 day')::date);
  perform public.post_sales_document(r.inv2);

  -- No service period at all.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-3', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv3;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate)
  values (r.org, r.inv3, 1, 'item', 'Khidmat', 1, 300, 0);
  perform public.post_sales_document(r.inv3);

  insert into t_vr select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_vr; v_rec numeric; v_left numeric; v_defer uuid;
begin
  select * into d from t_vr;
  v_defer := (select id from public.accounts where org_id = d.org and code = '2127');
  perform public.recognise_revenue(d.org, pg_temp.today());

  select coalesce(sum(amount), 0) into v_rec from public.revenue_schedule_periods
   where document_id = d.inv1 and gl_entry_id is not null;
  select coalesce(sum(amount), 0) into v_left from public.revenue_schedule_periods
   where document_id = d.inv1 and gl_entry_id is null;
  perform pg_temp.check_true('some months of INV-1 are recognised by today, and some are still to come',
    v_rec > 0 and v_left > 0);
  perform pg_temp.check_true('the other account has its own months',
    exists (select 1 from public.revenue_schedule_periods
             where document_id = d.inv1 and revenue_account_id = d.other and gl_entry_id is not null));

  -- -------------------------------------------------------------------
  -- Voided with months recognised
  -- -------------------------------------------------------------------
  perform public.void_sales_document(d.inv1, 'Silap');
  perform pg_temp.check_eq('what was recognised is taken back: only INV-3''s RM300, not deferred, is left in revenue',
    pg_temp.vr_code(d.org, '4100') + pg_temp.vr_acct(d.org, d.other), -300::numeric);
  perform pg_temp.check_eq('each on its own account, not one for both',
    pg_temp.vr_acct(d.org, d.other), 0::numeric);
  perform pg_temp.check_eq('and 2127 holds only what INV-2 has still to earn',
    -pg_temp.vr_acct(d.org, v_defer), 1200::numeric);
  perform pg_temp.check_eq('one journal takes it back, for what was recognised',
    (select sum(l.credit) from public.gl_lines l join public.gl_entries e on e.id = l.entry_id
      where e.source_table = 'revenue_schedule_periods' and e.source_id = d.inv1 and l.account_id = v_defer),
    v_rec);
  perform pg_temp.check_eq('dated today, with the reversal',
    (select string_agg(distinct e.entry_date::text, ',') from public.gl_entries e
      where e.source_table = 'revenue_schedule_periods' and e.source_id = d.inv1),
    pg_temp.today()::text);
  perform pg_temp.check_eq('the months to come are cancelled, by the void',
    (select count(*)::integer from public.revenue_schedule_periods
      where document_id = d.inv1 and gl_entry_id is null
        and (cancelled_amount <> amount or cancelled_by_id is distinct from d.inv1)), 0);
  perform pg_temp.check_eq('the months recognised stay recognised, none of them marked cancelled',
    (select coalesce(sum(cancelled_amount), 0) from public.revenue_schedule_periods
      where document_id = d.inv1 and gl_entry_id is not null), 0::numeric);

  -- -------------------------------------------------------------------
  -- Voided with nothing recognised yet
  -- -------------------------------------------------------------------
  perform public.void_sales_document(d.inv2, 'Silap');
  perform pg_temp.check_eq('nothing recognised, nothing to take back',
    (select count(*)::integer from public.gl_entries
      where source_table = 'revenue_schedule_periods' and source_id = d.inv2), 0);
  perform pg_temp.check_eq('and every month of it cancelled',
    (select count(*)::integer from public.revenue_schedule_periods
      where document_id = d.inv2 and cancelled_amount <> amount), 0);
  perform pg_temp.check_eq('2127 at nothing',
    pg_temp.vr_acct(d.org, v_defer), 0::numeric);

  -- -------------------------------------------------------------------
  -- No schedule at all
  -- -------------------------------------------------------------------
  perform public.void_sales_document(d.inv3, 'Silap');
  perform pg_temp.check_eq('an invoice that deferred nothing writes nothing of the kind',
    (select count(*)::integer from public.gl_entries
      where source_table = 'revenue_schedule_periods' and source_id = d.inv3), 0);

  -- -------------------------------------------------------------------
  -- A year on
  -- -------------------------------------------------------------------
  perform public.recognise_revenue(d.org, pg_temp.today() + 400);
  perform pg_temp.check_eq('recognised a year on, nothing more is released: revenue at nothing',
    pg_temp.vr_code(d.org, '4100') + pg_temp.vr_acct(d.org, d.other), 0::numeric);
  perform pg_temp.check_eq('and 2127 at nothing',
    pg_temp.vr_acct(d.org, v_defer), 0::numeric);
  perform pg_temp.check_eq('the receivable at nothing too, every invoice voided',
    pg_temp.vr_code(d.org, '1210'), 0::numeric);
  perform pg_temp.check_eq('and the deferred revenue report lists none of them',
    (select count(*)::integer from public.report_deferred_revenue(d.org, pg_temp.today() + 400)), 0);
end $$;

rollback;
