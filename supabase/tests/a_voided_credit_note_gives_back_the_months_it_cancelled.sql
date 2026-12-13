-- =====================================================================
-- iAkauntan :: a voided credit note gives back the months it cancelled
-- (0938)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_voided_credit_note_gives_back_the_months_it_cancelled.sql
--
-- A credit note against an invoice earning its revenue month by month
-- cancels its share of the months to come, moving it out of deferred
-- revenue (2127) and into revenue. Voiding the note left that
-- standing: the share in revenue at once, the months still cancelled.
-- As the owner with the role `authenticated`.
--
-- How many months have ended by today -- and by today + 40, which late
-- in a month reaches INV-2's first -- moves with the date, so the
-- amounts are read from the schedule rather than written down here.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_vc (org uuid, cust uuid, inv1 uuid, line1 uuid, inv2 uuid, line2 uuid);
grant select on t_vc to authenticated;

create or replace function pg_temp.vc_code(p_org uuid, p_code text)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.code = p_code
$$;
-- What a document's months have still to release.
create or replace function pg_temp.vc_to_come(p_doc uuid)
returns numeric language sql as $$
  select coalesce(sum(amount - cancelled_amount), 0) from public.revenue_schedule_periods
   where document_id = p_doc and gl_entry_id is null
$$;

do $$
declare r t_vc; v_start date := date_trunc('month', pg_temp.today() - 70)::date;
        v_next date := (date_trunc('month', pg_temp.today()) + interval '1 month')::date;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Nota Batal Sdn Bhd');
  perform public.create_fiscal_year(r.org, (date_trunc('year', pg_temp.today()) - interval '1 year')::date);
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform public.create_fiscal_year(r.org, (date_trunc('year', pg_temp.today()) + interval '1 year')::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 400, pg_temp.today() + 400);
  insert into public.org_modules (org_id, module_code, is_enabled)
  select r.org, m, true from unnest(array['sales', 'accounting']) m
  on conflict (org_id, module_code) do update set is_enabled = true;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CUST', 'Pelanggan', 'customer') returning id into r.cust;

  -- A year of service from the start of the month seventy days ago.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-1', pg_temp.today() - 70, pg_temp.today() - 70, r.cust, 'MYR', 1, 'draft') returning id into r.inv1;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv1, 1, 'item', 'Langganan', 1, 1200, 0, v_start, (v_start + interval '12 months' - interval '1 day')::date)
  returning id into r.line1;
  perform public.post_sales_document(r.inv1);

  -- A year from next month.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency, exchange_rate, status)
  values (r.org, 'invoice', 'INV-2', pg_temp.today(), pg_temp.today(), r.cust, 'MYR', 1, 'draft') returning id into r.inv2;
  insert into public.sales_document_lines (org_id, document_id, line_no, line_type, description, quantity, unit_price, tax_rate, service_start, service_end)
  values (r.org, r.inv2, 1, 'item', 'Langganan depan', 1, 1200, 0, v_next, (v_next + interval '12 months' - interval '1 day')::date)
  returning id into r.line2;
  perform public.post_sales_document(r.inv2);

  insert into t_vc select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_vc; v_a uuid; v_b uuid; v_c uuid; v_since numeric; v_cancel uuid; v_defer uuid;
begin
  select * into d from t_vc;
  v_defer := (select id from public.accounts where org_id = d.org and code = '2127');

  -- -------------------------------------------------------------------
  -- Half credited, a month recognised since, the note voided
  -- -------------------------------------------------------------------
  perform public.recognise_revenue(d.org, pg_temp.today());
  v_a := public.credit_sales_invoice(d.inv1,
    jsonb_build_array(jsonb_build_object('line', d.line1, 'quantity', 0.5)), 'Separuh');
  perform pg_temp.check_eq('the note writes down what it takes of each month to come',
    (select coalesce(sum(amount), 0) from public.revenue_schedule_cancellations where cancelled_by_id = v_a),
    (select coalesce(sum(cancelled_amount), 0) from public.revenue_schedule_periods where document_id = d.inv1));
  perform pg_temp.check_true('half of each month to come',
    not exists (select 1 from public.revenue_schedule_periods
                 where document_id = d.inv1 and gl_entry_id is null and cancelled_amount <> round(amount / 2, 2)));
  select id into v_cancel from public.gl_entries
   where source_table = 'revenue_schedule_periods' and source_id = v_a;

  -- A month ends with only its half to release.
  perform public.recognise_revenue(d.org, pg_temp.today() + 40);
  select coalesce(sum(c.amount), 0) into v_since
    from public.revenue_schedule_cancellations c
    join public.revenue_schedule_periods p on p.id = c.period_id
   where c.cancelled_by_id = v_a and p.gl_entry_id is not null;
  perform pg_temp.check_true('a month the note took half of has been recognised since', v_since > 0);

  perform public.void_sales_document(v_a, 'Silap');
  perform pg_temp.check_eq('voided, every month has back what the note took',
    (select coalesce(sum(cancelled_amount), 0) from public.revenue_schedule_periods where document_id = d.inv1), 0::numeric);
  perform pg_temp.check_eq('and nothing names the note',
    (select count(*)::integer from public.revenue_schedule_periods where document_id = d.inv1 and cancelled_by_id is not null), 0);
  perform pg_temp.check_eq('its rows are marked undone',
    (select count(*)::integer from public.revenue_schedule_cancellations where cancelled_by_id = v_a and undone_at is null), 0);
  perform pg_temp.check_eq('the cancellation''s journal is reversed',
    (select count(*)::integer from public.gl_entries where reversed_entry_id = v_cancel and is_reversal), 1);
  perform pg_temp.check_eq('the half of the month recognised since is released now',
    (select sum(l.credit) from public.gl_lines l join public.gl_entries e on e.id = l.entry_id
      join public.accounts a on a.id = l.account_id
      where e.source_table = 'revenue_schedule_periods' and e.source_id = v_a
        and not e.is_reversal and e.id <> v_cancel and a.code = '4100'),
    v_since);
  -- Late in a month, today + 40 reaches the end of INV-2's first month
  -- as well, so both invoices are read from the schedule.
  perform pg_temp.check_eq('so revenue is every month recognised, whole',
    -pg_temp.vc_code(d.org, '4100'),
    (select sum(amount) from public.revenue_schedule_periods where org_id = d.org and gl_entry_id is not null));
  perform pg_temp.check_eq('and 2127 every month to come, whole, INV-2''s with them',
    -pg_temp.vc_code(d.org, '2127'), pg_temp.vc_to_come(d.inv1) + pg_temp.vc_to_come(d.inv2));
  perform pg_temp.check_eq('the receivable is the invoices again',
    pg_temp.vc_code(d.org, '1210'), 2400::numeric);

  -- -------------------------------------------------------------------
  -- Two notes, one voided: the other keeps exactly its own
  -- -------------------------------------------------------------------
  v_b := public.credit_sales_invoice(d.inv2,
    jsonb_build_array(jsonb_build_object('line', d.line2, 'quantity', 0.25)), 'Suku');
  v_c := public.credit_sales_invoice(d.inv2,
    jsonb_build_array(jsonb_build_object('line', d.line2, 'quantity', 0.25)), 'Suku lagi');
  perform public.void_sales_document(v_b, 'Silap');
  perform pg_temp.check_true('voided, each month keeps exactly what the other note took',
    not exists (select 1 from public.revenue_schedule_periods p
                 where p.document_id = d.inv2
                   and p.cancelled_amount <> (select coalesce(sum(c.amount), 0)
                                                from public.revenue_schedule_cancellations c
                                               where c.period_id = p.id and c.cancelled_by_id = v_c)));
  perform pg_temp.check_true('and each month the notes could cancel is named after it',
    not exists (select 1 from public.revenue_schedule_periods
                 where document_id = d.inv2 and gl_entry_id is null
                   and cancelled_by_id is distinct from v_c));
  perform pg_temp.check_eq('2127 holds what INV-2 has still to release, and INV-1''s',
    -pg_temp.vc_code(d.org, '2127'), pg_temp.vc_to_come(d.inv2) + pg_temp.vc_to_come(d.inv1));
  perform public.void_sales_document(v_c, 'Silap');
  perform pg_temp.check_eq('the other voided too, INV-2 has every month back whole',
    (select sum(cancelled_amount) from public.revenue_schedule_periods where document_id = d.inv2), 0::numeric);
  perform pg_temp.check_eq('2127 agrees',
    -pg_temp.vc_code(d.org, '2127'), pg_temp.vc_to_come(d.inv2) + pg_temp.vc_to_come(d.inv1));

  -- -------------------------------------------------------------------
  -- The invoices voided after their notes; a year on
  -- -------------------------------------------------------------------
  perform public.void_sales_document(d.inv1, 'Silap');
  perform public.void_sales_document(d.inv2, 'Silap');
  perform pg_temp.check_eq('a void writes down the months it cancels as well, one row for each',
    (select count(*)::integer from public.revenue_schedule_cancellations where cancelled_by_id = d.inv2),
    (select count(*)::integer from public.revenue_schedule_periods where document_id = d.inv2 and gl_entry_id is null));
  perform pg_temp.check_true('and there are some', exists (
    select 1 from public.revenue_schedule_cancellations where cancelled_by_id = d.inv2));
  perform public.recognise_revenue(d.org, pg_temp.today() + 400);
  perform pg_temp.check_eq('a year on, revenue at nothing', pg_temp.vc_code(d.org, '4100'), 0::numeric);
  perform pg_temp.check_eq('2127 at nothing', pg_temp.vc_code(d.org, '2127'), 0::numeric);
  perform pg_temp.check_eq('and the receivable at nothing', pg_temp.vc_code(d.org, '1210'), 0::numeric);

  -- -------------------------------------------------------------------
  -- Read as the months are; written only by the functions
  -- -------------------------------------------------------------------
  perform pg_temp.check_true('a member reads them',
    exists (select 1 from public.revenue_schedule_cancellations where org_id = d.org));
  perform pg_temp.check_refused('and cannot write one',
    format('insert into public.revenue_schedule_cancellations (org_id, period_id, cancelled_by_id, amount)
            select org_id, id, document_id, 1 from public.revenue_schedule_periods where document_id = %L limit 1', d.inv1),
    'permission denied for table revenue_schedule_cancellations', '42501');
  perform pg_temp.check_refused('nor undo one',
    format('update public.revenue_schedule_cancellations set undone_at = null where org_id = %L', d.org),
    'permission denied for table revenue_schedule_cancellations', '42501');
end $$;

rollback;
