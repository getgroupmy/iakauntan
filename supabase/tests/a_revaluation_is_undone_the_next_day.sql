-- =====================================================================
-- iAkauntan :: a revaluation is undone the next day (0947)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_revaluation_is_undone_the_next_day.sql
--
-- A foreign-exchange revaluation stood until the next run took it back,
-- and a receipt books its exchange difference against the rate its
-- invoice was posted at -- so money that came in between booked the
-- same movement twice, and left the customer's receivable in credit.
-- Since 0947 each revaluation is reversed the day after its own; a
-- rerun posts only the difference from what already stands on its day;
-- and the aged listings carry the revaluation on that day, so they
-- still add up to the control accounts. As the owner with the role
-- `authenticated`.
--
-- Fixed dates in 2026, so the file reads the same on any day it runs.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_rv (org uuid, cust uuid, supp uuid, inv uuid,
                             bank uuid, gain uuid, loss uuid,
                             shut uuid, shut_cust uuid);
grant select on t_rv to authenticated;

-- The receivable or the payable in the ledger on a day, as the aged
-- listing has to agree with it: a debit balance for the receivable, a
-- credit balance for the payable.
create or replace function pg_temp.rv_control(p_org uuid, p_subtype text, p_on date)
returns numeric language sql as $$
  select coalesce(sum(case when p_subtype = 'accounts_receivable'
                           then l.debit - l.credit else l.credit - l.debit end), 0)
    from public.gl_lines l
    join public.gl_entries e on e.id = l.entry_id
    join public.accounts a on a.id = l.account_id
   where a.org_id = p_org and a.account_subtype::text = p_subtype
     and e.status = 'posted' and e.entry_date <= p_on
$$;
create or replace function pg_temp.rv_fx(p_org uuid, p_gain uuid, p_loss uuid)
returns numeric language sql as $$
  -- Net exchange LOSS in the P&L, every journal.
  select coalesce(sum(l.debit - l.credit), 0)
    from public.gl_lines l
    join public.gl_entries e on e.id = l.entry_id
   where e.org_id = p_org and l.account_id in (p_gain, p_loss)
$$;

do $$
declare r t_rv; v_bill uuid;
begin
  perform pg_temp.allow_many_companies();
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Tukaran Semula Sdn Bhd');
  perform public.create_fiscal_year(r.org, date '2026-01-01');
  insert into public.exchange_rates (org_id, from_currency, to_currency, rate, rate_date, source)
  values (r.org, 'USD', 'MYR', 4.70, date '2026-03-01', 'manual'),
         (r.org, 'USD', 'MYR', 4.20, date '2026-03-31', 'manual');
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'US-C', 'Pembeli Amerika', 'customer') returning id into r.cust;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'US-S', 'Pembekal Amerika', 'supplier') returning id into r.supp;

  -- USD10,000 sold at 4.70: RM47,000.
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
                                      subtotal, total_amount, balance_amount, status)
  values (r.org, 'invoice', 'INV-USD', date '2026-03-01', r.cust, 'USD', 4.70, 10000, 10000, 10000, 'draft')
  returning id into r.inv;
  insert into public.sales_document_lines (org_id, document_id, line_no, description, quantity, unit_price)
  values (r.org, r.inv, 1, 'Eksport', 1, 10000);
  perform public.post_sales_document(r.inv);

  -- USD2,000 bought at 4.70: RM9,400 owed.
  insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
                                         subtotal, total_amount, balance_amount, status)
  values (r.org, 'bill', 'BILL-USD', date '2026-03-01', r.supp, 'USD', 4.70, 2000, 2000, 2000, 'draft')
  returning id into v_bill;
  insert into public.purchase_document_lines (org_id, document_id, line_no, description, quantity, unit_price)
  values (r.org, v_bill, 1, 'Import', 1, 2000);
  perform public.post_purchase_document(v_bill);

  r.bank := pg_temp.test_bank_account(r.org, 'Maybank USD', 'current', 'USD', 0, 0, '8080');
  r.gain := app.fx_account(r.org, true);
  r.loss := app.fx_account(r.org, false);

  -- A company whose year ends on 31 December and has no next year yet.
  -- Its own fiscal year only, on purpose: nothing here opens 2027.
  r.shut := pg_temp.test_org('Hujung Tahun Sdn Bhd');
  perform public.create_fiscal_year(r.shut, date '2026-01-01');
  insert into public.exchange_rates (org_id, from_currency, to_currency, rate, rate_date, source)
  values (r.shut, 'USD', 'MYR', 4.70, date '2026-03-01', 'manual'),
         (r.shut, 'USD', 'MYR', 4.20, date '2026-03-31', 'manual'),
         (r.shut, 'USD', 'MYR', 4.20, date '2026-12-31', 'manual');
  -- And April closed: a next day that HAS a period, just not an open one.
  update public.fiscal_periods set status = 'closed'
   where org_id = r.shut and start_date = date '2026-04-01';
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.shut, 'US-C', 'Pembeli Amerika', 'customer') returning id into r.shut_cust;
  insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
                                      subtotal, total_amount, balance_amount, status)
  values (r.shut, 'invoice', 'INV-USD', date '2026-03-01', r.shut_cust, 'USD', 4.70, 10000, 10000, 10000, 'draft')
  returning id into v_bill;
  insert into public.sales_document_lines (org_id, document_id, line_no, description, quantity, unit_price)
  values (r.shut, v_bill, 1, 'Eksport', 1, 10000);
  perform public.post_sales_document(v_bill);

  insert into t_rv select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_rv; v_rev uuid; v_again uuid;
begin
  select * into d from t_rv;

  v_rev := public.revalue_foreign_balances(d.org, date '2026-03-31');

  -- -------------------------------------------------------------------
  -- Undone the next day
  -- -------------------------------------------------------------------
  perform pg_temp.check_true('a revaluation is reversed on the day after its own',
    exists (select 1 from public.gl_entries x
             where x.reversed_entry_id = v_rev and x.status = 'posted'
               and x.entry_date = date '2026-04-01'));

  -- -------------------------------------------------------------------
  -- The aged listings on the day, and the day after
  -- -------------------------------------------------------------------
  perform pg_temp.check_eq('on 31 March the receivable is restated',
    pg_temp.rv_control(d.org, 'accounts_receivable', date '2026-03-31'), 42000);
  perform pg_temp.check_eq('and the aged receivables add up to it',
    (select sum(base_outstanding) from public.report_ar_aging(d.org, date '2026-03-31')), 42000);
  perform pg_temp.check_eq('through a revaluation line for the customer',
    (select base_outstanding from public.report_ar_aging(d.org, date '2026-03-31')
      where doc_kind = 'revaluation' and contact_id = d.cust), -5000);
  perform pg_temp.check_eq('and the aged payables add up to the payable',
    (select sum(base_outstanding) from public.report_ap_aging(d.org, date '2026-03-31')),
    pg_temp.rv_control(d.org, 'accounts_payable', date '2026-03-31'));
  perform pg_temp.check_eq('which is restated too, to 8,400',
    pg_temp.rv_control(d.org, 'accounts_payable', date '2026-03-31'), 8400);
  perform pg_temp.check_eq('on 1 April the listing carries no revaluation',
    (select count(*)::integer from public.report_ar_aging(d.org, date '2026-04-01')
      where doc_kind = 'revaluation'), 0);
  perform pg_temp.check_eq('and still adds up, at the booked rate',
    (select sum(base_outstanding) from public.report_ar_aging(d.org, date '2026-04-01')),
    pg_temp.rv_control(d.org, 'accounts_receivable', date '2026-04-01'));

  -- -------------------------------------------------------------------
  -- Run again for the same day
  -- -------------------------------------------------------------------
  v_again := public.revalue_foreign_balances(d.org, date '2026-03-31');
  perform pg_temp.check_true('a rerun at the same rates posts nothing', v_again is null);
  update public.exchange_rates set rate = 4.10
   where org_id = d.org and rate_date = date '2026-03-31';
  v_again := public.revalue_foreign_balances(d.org, date '2026-03-31');
  perform pg_temp.check_eq('a corrected rate posts the difference alone',
    pg_temp.rv_control(d.org, 'accounts_receivable', date '2026-03-31'), 41000);
  perform pg_temp.check_eq('and is undone the next day as well',
    pg_temp.rv_control(d.org, 'accounts_receivable', date '2026-04-01'), 47000);
  update public.exchange_rates set rate = 4.20
   where org_id = d.org and rate_date = date '2026-03-31';
  perform public.revalue_foreign_balances(d.org, date '2026-03-31');

  -- -------------------------------------------------------------------
  -- The customer pays, at the rate of the revaluation
  -- -------------------------------------------------------------------
  perform public.record_settlement(d.org, true, d.cust, 10000, date '2026-04-15',
    jsonb_build_array(jsonb_build_object('document_id', d.inv, 'amount', 10000)),
    d.bank, null, null, 'TT', 0, 'USD', 4.20, null);
  perform pg_temp.check_eq('the exchange loss is counted once',
    pg_temp.rv_fx(d.org, d.gain, d.loss)
    -- The payable's revaluation, a gain on 31 March undone on 1 April,
    -- nets to nothing in the P&L.
    , 5000);
  perform pg_temp.check_eq('and a customer who owes nothing is at nothing',
    (select coalesce(sum(l.debit - l.credit), 0) from public.gl_lines l
      join public.accounts a on a.id = l.account_id
     where a.org_id = d.org and a.account_subtype = 'accounts_receivable'
       and l.contact_id = d.cust), 0);

  -- -------------------------------------------------------------------
  -- The year end with no next year, and a next day in a closed month
  -- -------------------------------------------------------------------
  perform pg_temp.check_refused('a revaluation whose next day has no open period is refused',
    format('select public.revalue_foreign_balances(%L, %L)', d.shut, date '2026-12-31'),
    'A revaluation at 31 Dec 2026 is undone the next day, 01 Jan 2027, and no open period covers that day.%',
    '23514');
  perform pg_temp.check_refused('nor one whose next day is in a closed period',
    format('select public.revalue_foreign_balances(%L, %L)', d.shut, date '2026-03-31'),
    'A revaluation at 31 Mar 2026 is undone the next day, 01 Apr 2026, and no open period covers that day.%',
    '23514');
  perform pg_temp.check_eq('and neither posts anything',
    (select count(*)::integer from public.gl_entries
      where org_id = d.shut and source = 'fx_revaluation'), 0);
end $$;

rollback;
