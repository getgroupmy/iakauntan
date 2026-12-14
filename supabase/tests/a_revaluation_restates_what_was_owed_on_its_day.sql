-- =====================================================================
-- iAkauntan :: a revaluation restates what was owed on its day (0948)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_revaluation_restates_what_was_owed_on_its_day.sql
--
-- The revaluation read each foreign document's `balance_amount` --
-- what is owed today -- and gave every sales document an invoice's sign.
-- So a month closed late after the money came in restated nothing, a
-- credit note was restated as more money owed, and foreign cash on
-- account was never restated. Since 0948 it restates what the aged
-- listings say was owed on its day. One party per shape, so each line
-- of the journal answers one question. As the owner with the role
-- `authenticated`.
--
-- Fixed dates in 2026, so the file reads the same on any day it runs.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_ow (org uuid, late uuid, late_inv uuid, credited uuid,
                             on_account uuid, supp uuid, bank uuid, bill uuid);
grant select on t_ow to authenticated;

create or replace function pg_temp.ow_doc(
  p_org uuid, p_contact uuid, p_kind text, p_type text, p_no text,
  p_amount numeric, p_on date)
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  if p_kind = 'sales' then
    insert into public.sales_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
                                        subtotal, total_amount, balance_amount, status)
    values (p_org, p_type::app.sales_doc_type, p_no, p_on, p_contact, 'USD', 4.70,
            p_amount, p_amount, p_amount, 'draft') returning id into v_id;
    insert into public.sales_document_lines (org_id, document_id, line_no, description, quantity, unit_price)
    values (p_org, v_id, 1, 'Eksport', 1, p_amount);
    perform public.post_sales_document(v_id);
  else
    insert into public.purchase_documents (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
                                           subtotal, total_amount, balance_amount, status)
    values (p_org, p_type::app.purchase_doc_type, p_no, p_on, p_contact, 'USD', 4.70,
            p_amount, p_amount, p_amount, 'draft') returning id into v_id;
    insert into public.purchase_document_lines (org_id, document_id, line_no, description, quantity, unit_price)
    values (p_org, v_id, 1, 'Import', 1, p_amount);
    perform public.post_purchase_document(v_id);
  end if;
  return v_id;
end;
$$;

-- What the revaluation journal did to one party's control account.
create or replace function pg_temp.ow_line(p_entry uuid, p_contact uuid)
returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0) from public.gl_lines l
   where l.entry_id = p_entry and l.contact_id = p_contact
$$;

do $$
declare r t_ow; v_rcpt uuid;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Terhutang Pada Hari Sdn Bhd');
  perform public.create_fiscal_year(r.org, date '2026-01-01');
  insert into public.exchange_rates (org_id, from_currency, to_currency, rate, rate_date, source)
  values (r.org, 'USD', 'MYR', 4.70, date '2026-03-01', 'manual'),
         (r.org, 'USD', 'MYR', 4.20, date '2026-03-31', 'manual');
  r.bank := pg_temp.test_bank_account(r.org, 'Maybank USD', 'current', 'USD', 0, 0, '4848');

  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'LATE', 'Bayar April', 'customer') returning id into r.late;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CRED', 'Dikreditkan', 'customer') returning id into r.credited;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'ACCT', 'Wang Pendahuluan', 'customer') returning id into r.on_account;
  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'SUPP', 'Pembekal', 'supplier') returning id into r.supp;

  -- USD10,000 owed on 31 March and paid on 15 April.
  r.late_inv := pg_temp.ow_doc(r.org, r.late, 'sales', 'invoice', 'INV-LATE', 10000, date '2026-03-01');

  -- USD2,000 invoiced and USD2,000 credited, before the day: nothing owed.
  perform pg_temp.ow_doc(r.org, r.credited, 'sales', 'invoice', 'INV-CRED', 2000, date '2026-03-02');
  perform pg_temp.ow_doc(r.org, r.credited, 'sales', 'credit_note', 'CN-CRED', 2000, date '2026-03-10');

  -- USD1,000 received at 4.70 and applied to nothing: owed TO the customer.
  insert into public.receipts (org_id, receipt_no, receipt_date, contact_id, amount, unapplied_amount,
                               currency, exchange_rate, bank_account_id)
  values (r.org, 'RC-ACCT', date '2026-03-05', r.on_account, 1000, 1000, 'USD', 4.70, r.bank)
  returning id into v_rcpt;
  perform public.post_receipt(v_rcpt);

  -- A bill of USD3,000 less a purchase credit note of USD500: USD2,500 owed.
  r.bill := pg_temp.ow_doc(r.org, r.supp, 'purchase', 'bill', 'BILL-1', 3000, date '2026-03-01');
  perform pg_temp.ow_doc(r.org, r.supp, 'purchase', 'purchase_credit_note', 'PCN-1', 500, date '2026-03-12');

  insert into t_ow select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_ow; v_rev uuid; p record;
begin
  select * into d from t_ow;

  -- The customer pays in April, and March is revalued after that.
  perform public.record_settlement(d.org, true, d.late, 10000, date '2026-04-15',
    jsonb_build_array(jsonb_build_object('document_id', d.late_inv, 'amount', 10000)),
    d.bank, null, null, 'TT', 0, 'USD', 4.20, null);
  -- And part of the bill is paid on 20 April: the payable side has a
  -- day of its own to get wrong as well.
  perform public.record_settlement(d.org, false, d.supp, 1000, date '2026-04-20',
    jsonb_build_array(jsonb_build_object('document_id', d.bill, 'amount', 1000)),
    d.bank, null, null, 'TT', 0, 'USD', 4.20, null);

  select * into p from public.fx_revaluation_preview(d.org, date '2026-03-31') where currency = 'USD';
  v_rev := public.revalue_foreign_balances(d.org, date '2026-03-31');

  -- -------------------------------------------------------------------
  -- One line per shape
  -- -------------------------------------------------------------------
  perform pg_temp.check_eq('a month closed late restates what was owed on its day, not today',
    pg_temp.ow_line(v_rev, d.late), -5000);
  perform pg_temp.check_eq('a credit note takes off, so an invoice credited in full is not restated',
    pg_temp.ow_line(v_rev, d.credited), 0);
  perform pg_temp.check_eq('cash on account is restated, as a credit: at 4.20 less is owed back',
    pg_temp.ow_line(v_rev, d.on_account), 500);
  perform pg_temp.check_eq('and a payable less its credit note, as owed on the day: USD2,500 at 0.50 less',
    pg_temp.ow_line(v_rev, d.supp), 1250);

  -- -------------------------------------------------------------------
  -- What it adds up to
  -- -------------------------------------------------------------------
  perform pg_temp.check_eq('the aged receivables still add up to the receivable on the day',
    (select sum(base_outstanding) from public.report_ar_aging(d.org, date '2026-03-31')),
    (select coalesce(sum(l.debit - l.credit), 0) from public.gl_lines l
       join public.gl_entries e on e.id = l.entry_id
       join public.accounts a on a.id = l.account_id
      where a.org_id = d.org and a.account_subtype = 'accounts_receivable'
        and e.entry_date <= date '2026-03-31'));
  perform pg_temp.check_eq('which is what was owed, at the day''s rate',
    (select sum(base_outstanding) from public.report_ar_aging(d.org, date '2026-03-31')),
    -- 10,000 + 2,000 - 2,000 - 1,000 dollars, at 4.20.
    37800);
  perform pg_temp.check_eq('and the preview said so before it was posted',
    p.difference, -3250);
  perform pg_temp.check_eq('restating what the listing books',
    p.booked, (10000 + 2000 - 2000 - 1000 - 2500) * 4.70);
end $$;

rollback;
