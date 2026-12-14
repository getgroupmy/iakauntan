-- =====================================================================
-- iAkauntan :: 0947 a revaluation is undone the next day
--
-- `revalue_foreign_balances` restated foreign receivables and payables
-- at the as-at rate and left the revaluation standing until the NEXT
-- run took it back. But a receipt or a payment books its exchange
-- difference against the rate its document was posted at
-- (`app.realised_fx_on_settlement`), so money that came in between
-- the two runs booked the same movement a second time.
--
-- Measured on 14 December 2026, locally, as the owner with the role
-- `authenticated`: an invoice of USD10,000 posted at 4.70, RM47,000;
-- revalued at 4.20 on 31 March, a loss of RM5,000, 1210 at RM42,000
-- and the aged listing still at RM47,000; the customer pays USD10,000
-- at 4.20 on 15 April through `record_settlement`. The exchange loss
-- in the P&L: RM10,000, where RM5,000 was lost. 1210: -RM5,000, for a
-- customer who owes nothing. It put itself right only when the next
-- revaluation ran -- for a company that revalues at the year end, a
-- year later.
--
-- Production on 14 December: no foreign-currency document and no
-- revaluation.
--
-- Answered "reverse it the next day", which is the usual practice:
--
--   * each revaluation is reversed on the day after its own, so every
--     other day is measured from the booked rates and a settlement's
--     own difference is the only one booked;
--   * a run less what is already in effect on its day -- a rerun for
--     the same date posts only the difference, and one at the same
--     rates posts nothing;
--   * the next day has to be in an open period, asked before anything
--     is posted (a year-end revaluation needs next year open);
--   * the aged listings carry, per contact, the revaluation in effect
--     on the as-at day, from the ledger, so they still add up to the
--     control account on the one day it stands.
--
-- The block that undoes "the standing revaluation" is kept: it can now
-- find only one posted before 0947, which has no reversal at all, and
-- it takes that back exactly as `0888` did.
--
-- All three restated from `pg_get_functiondef` with only the lines
-- marked 0947 added.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.revalue_foreign_balances(p_org_id uuid, p_as_at date DEFAULT app.today())
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_base     character(3);
  v_prior    uuid;
  v_entries  jsonb := '[]'::jsonb;
  v_gain     numeric(18, 2) := 0;
  v_loss     numeric(18, 2) := 0;
  v_entry_id uuid;
  r          record;
  v_next     uuid;  -- 0947
begin
  if not app.can_post(p_org_id) then
    raise exception 'Insufficient privileges to post' using errcode = '42501';
  end if;

  v_base := app.base_currency(p_org_id);

  -- Undo the standing revaluation first, dated the same day, so this run
  -- measures from the booked rates rather than from the last estimate.
  -- 0947. Since every revaluation is undone the next day, the only one
  -- this can find is one posted before 0947, with no reversal at all.
  select e.id into v_prior
    from public.gl_entries e
   where e.org_id = p_org_id and e.source = 'fx_revaluation'
     and e.status = 'posted' and e.is_reversal = false
     and not exists (select 1 from public.gl_entries x
                      where x.reversed_entry_id = e.id and x.status = 'posted')
   order by e.entry_date desc, e.created_at desc
   limit 1;

  if v_prior is not null then
    perform public.reverse_gl_entry(v_prior, p_as_at);
  end if;

  -- Receivables, then payables, grouped by the account and contact they
  -- sit against so the subledger still agrees with the nominal after
  -- the adjustment.
  for r in
    with items as (
      select coalesce(c.receivable_account_id,
               (select id from public.accounts
                 where org_id = p_org_id and code = '1210')) as account_id,
             d.contact_id, d.currency,
             d.balance_amount as amount, coalesce(d.exchange_rate, 1) as rate
        from public.sales_documents d
        join public.contacts c on c.id = d.contact_id
       where d.org_id = p_org_id and d.currency <> v_base
         and d.balance_amount <> 0 and d.doc_date <= p_as_at
         and d.deleted_at is null and d.gl_entry_id is not null
         and d.status <> 'void'
      union all
      select coalesce(c.payable_account_id,
               (select id from public.accounts
                 where org_id = p_org_id and code = '2110')),
             d.contact_id, d.currency,
             -d.balance_amount, coalesce(d.exchange_rate, 1)
        from public.purchase_documents d
        join public.contacts c on c.id = d.contact_id
       where d.org_id = p_org_id and d.currency <> v_base
         and d.balance_amount <> 0 and d.doc_date <= p_as_at
         and d.deleted_at is null and d.gl_entry_id is not null
         and d.status <> 'void'
    )
    select i.account_id, i.contact_id, i.currency,
           round(sum(i.amount * app.exchange_rate_for(p_org_id, i.currency, p_as_at))
               - sum(i.amount * i.rate), 2) as diff
      from items i
     group by i.account_id, i.contact_id, i.currency
    having round(sum(i.amount * app.exchange_rate_for(p_org_id, i.currency, p_as_at))
              - sum(i.amount * i.rate), 2) <> 0
  loop
    -- The sign carries the meaning and does not need a second rule:
    -- amounts were signed positive for receivables and negative for
    -- payables above, so a positive difference is always more asset or
    -- less liability, which is always a gain.
    if r.diff > 0 then
      v_entries := v_entries || jsonb_build_object(
        'account_id', r.account_id,
        'description', 'Revaluation of ' || r.currency || ' balance',
        'debit', r.diff, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0,
        'contact_id', r.contact_id);
      v_gain := v_gain + r.diff;
    else
      v_entries := v_entries || jsonb_build_object(
        'account_id', r.account_id,
        'description', 'Revaluation of ' || r.currency || ' balance',
        'debit', 0, 'credit', -r.diff, 'fc_debit', 0, 'fc_credit', 0,
        'contact_id', r.contact_id);
      v_loss := v_loss + (-r.diff);
    end if;
  end loop;

  -- 0947. And less what is already in effect on this day: a run earlier
  -- today for the same date, still standing until tomorrow's reversal.
  -- Without this a rerun -- a rate corrected, say -- would count the day
  -- twice. Taken from the ledger, by account and contact, which is how
  -- the lines above are posted.
  for r in  -- 0947
    select l.account_id, l.contact_id,  -- 0947
           -sum(l.debit - l.credit) as diff  -- 0947
      from public.gl_lines l  -- 0947
      join public.gl_entries e on e.id = l.entry_id  -- 0947
     where e.org_id = p_org_id and e.source = 'fx_revaluation'  -- 0947
       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947
       and l.contact_id is not null  -- 0947
     group by l.account_id, l.contact_id  -- 0947
    having sum(l.debit - l.credit) <> 0  -- 0947
  loop  -- 0947
    v_entries := v_entries || jsonb_build_object(  -- 0947
      'account_id', r.account_id,  -- 0947
      'description', 'Less the revaluation already in effect at ' || p_as_at,  -- 0947
      'debit', greatest(r.diff, 0), 'credit', greatest(-r.diff, 0),  -- 0947
      'fc_debit', 0, 'fc_credit', 0, 'contact_id', r.contact_id);  -- 0947
    if r.diff > 0 then  -- 0947
      v_gain := v_gain + r.diff;  -- 0947
    else  -- 0947
      v_loss := v_loss - r.diff;  -- 0947
    end if;  -- 0947
  end loop;  -- 0947

  if v_gain = 0 and v_loss = 0 then
    return null;
  end if;

  -- 0947. A rerun at the same rates moves nothing: what is in effect
  -- already is what this run would put there.
  if not exists (  -- 0947
    select 1 from jsonb_array_elements(v_entries) x  -- 0947
     where x ->> 'contact_id' is not null  -- 0947
     group by x ->> 'account_id', x ->> 'contact_id'  -- 0947
    having sum((x ->> 'debit')::numeric - (x ->> 'credit')::numeric) <> 0)  -- 0947
  then  -- 0947
    return null;  -- 0947
  end if;  -- 0947

  -- 0947. Undone the next day, so the day after this one is measured
  -- from the booked rates again: a receipt books its exchange
  -- difference against the rate its invoice was posted at, and with
  -- the revaluation still standing that difference was counted twice.
  -- Asked before anything is posted, in words, rather than left to the
  -- reverser's own refusal at the end.
  v_next := app.period_for_date(p_org_id, p_as_at + 1);  -- 0947
  if v_next is null or not exists (  -- 0947
    select 1 from public.fiscal_periods fp  -- 0947
     where fp.id = v_next and fp.status = 'open')  -- 0947
  then  -- 0947
    raise exception  -- 0947
      'A revaluation at % is undone the next day, %, and no open period '  -- 0947
      'covers that day. Open it, or create the next fiscal year, and run '  -- 0947
      'the revaluation again.',  -- 0947
      to_char(p_as_at, 'DD Mon YYYY'), to_char(p_as_at + 1, 'DD Mon YYYY')  -- 0947
      using errcode = '23514';  -- 0947
  end if;  -- 0947

  -- Gains and losses are stated separately rather than netted. A year
  -- with RM 80,000 of each is not the same year as one with neither,
  -- and netting to zero would say it was.
  if v_gain <> 0 then
    v_entries := v_entries || jsonb_build_object(
      'account_id', app.fx_account(p_org_id, true),
      'description', 'Unrealised exchange gain at ' || p_as_at,
      'debit', 0, 'credit', v_gain, 'fc_debit', 0, 'fc_credit', 0);
  end if;
  if v_loss <> 0 then
    v_entries := v_entries || jsonb_build_object(
      'account_id', app.fx_account(p_org_id, false),
      'description', 'Unrealised exchange loss at ' || p_as_at,
      'debit', v_loss, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0);
  end if;

  v_entry_id := app.create_gl_entry_internal(
    p_org_id, p_as_at, 'fx_revaluation'::app.journal_source, v_entries,
    'Revaluation of foreign balances at ' || p_as_at,
    null, null, null, v_base, 1);

  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at + 1);  -- 0947

  return v_entry_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.report_ar_aging(p_org_id uuid, p_as_at date DEFAULT app.today())
 RETURNS TABLE(contact_id uuid, contact_code text, contact_name text, doc_kind text, document_id uuid, doc_no text, doc_date date, due_date date, currency character, outstanding numeric, base_outstanding numeric, days_overdue integer, aging_bucket text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
  with allocations as (
    -- Only allocations whose two ends were both in the ledger by the
    -- as-at date. `discount_amount` is carried because the settlement
    -- trigger treats it as settling the invoice; nothing in the app
    -- writes it today, and if something ever does it will need a
    -- journal of its own before it can be trusted here.
    select a.invoice_id, a.receipt_id, a.credit_note_id,
           a.amount, a.discount_amount
      from public.payment_allocations a
      join public.sales_documents inv on inv.id = a.invoice_id
       and inv.gl_entry_id is not null and inv.deleted_at is null
       and inv.status <> 'void' and inv.doc_date <= p_as_at
      left join public.receipts r on r.id = a.receipt_id
       and r.gl_entry_id is not null and r.deleted_at is null
       and r.status <> 'void'
      left join public.sales_documents cn on cn.id = a.credit_note_id
       and cn.gl_entry_id is not null and cn.deleted_at is null
       and cn.status <> 'void'
      -- 0747. Three more ways a receivable is settled, each of which
      -- credits the control account and writes an allocation: a contra
      -- against the same party's bill (0272), a deposit applied (0273)
      -- and a post-dated cheque taken in (0275). Each counts from the
      -- day its journal is dated, and not once it is undone -- a void
      -- contra and a bounced or cancelled cheque delete their
      -- allocations anyway, and an applied deposit cannot be voided.
      left join public.contra_notes k on k.id = a.contra_id
       and k.gl_entry_id is not null and k.status <> 'void'
      left join public.deposit_notes n on n.id = a.deposit_id
       and n.gl_entry_id is not null and n.status <> 'void'
      left join public.post_dated_cheques q on q.id = a.pdc_id
       and q.gl_entry_id is not null
       and q.status in ('held', 'deposited', 'cleared')
     where a.org_id = p_org_id
       and coalesce(r.receipt_date, cn.doc_date, k.contra_date,
                    case when n.id is not null then a.applied_on end,
                    q.received_on) <= p_as_at
  ),
  -- Documents that moved the receivable: invoices and debit notes add
  -- to it, credit notes and refund notes take away.
  documents as (
    select d.contact_id, d.doc_type::text as doc_kind, d.id as document_id,
           d.doc_no, d.doc_date, d.due_date, d.currency,
           coalesce(d.exchange_rate, 1) as rate,
           case when d.doc_type in ('credit_note', 'refund_note')
                then -1 else 1 end
           * (d.total_amount - case
               when d.doc_type = 'credit_note' then
                 -- A credit note keeps its own full total in
                 -- `balance_amount` however much of it has been used,
                 -- so what is left has to be worked out here.
                 coalesce((select sum(al.amount) from allocations al
                            where al.credit_note_id = d.id), 0)
               when d.doc_type in ('invoice', 'debit_note') then
                 coalesce((select sum(al.amount + al.discount_amount)
                             from allocations al
                            where al.invoice_id = d.id), 0)
               -- A refund note has no way to be allocated against
               -- anything, so it stands until it is reversed.
               else 0 end) as outstanding
      from public.sales_documents d
     where d.org_id = p_org_id
       and d.doc_type in ('invoice', 'debit_note', 'credit_note', 'refund_note')
       and d.gl_entry_id is not null
       and d.status <> 'void'
       and d.deleted_at is null
       and d.doc_date <= p_as_at
    union all
    -- Cash received and not yet applied to anything. The receipt
    -- credited the receivable on the day it was banked whether or not
    -- anybody has matched it since, so it belongs on the listing.
    select r.contact_id, 'receipt', r.id, r.receipt_no,
           r.receipt_date, null::date, r.currency,
           coalesce(r.exchange_rate, 1),
           -(r.amount - coalesce((select sum(al.amount) from allocations al
                                   where al.receipt_id = r.id), 0))
      from public.receipts r
     where r.org_id = p_org_id
       and r.gl_entry_id is not null
       and r.status <> 'void'
       and r.deleted_at is null
       and r.receipt_date <= p_as_at
    -- 0947. A foreign-exchange revaluation in effect on the as-at day.
    -- It moves the receivable, against the customer, with no document
    -- behind it -- so without this line the listing does not foot on the
    -- one day a revaluation stands, which is the month end somebody
    -- reconciles. From the ledger, so it agrees with it to the sen.
    union all  -- 0947
    select l.contact_id, 'revaluation', null::uuid, 'Revaluation',  -- 0947
           p_as_at, null::date, app.base_currency(p_org_id), 1::numeric,  -- 0947
           sum(l.debit - l.credit)  -- 0947
      from public.gl_lines l  -- 0947
      join public.gl_entries e on e.id = l.entry_id  -- 0947
      join public.accounts a on a.id = l.account_id  -- 0947
     where e.org_id = p_org_id and e.source = 'fx_revaluation'  -- 0947
       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947
       and a.account_subtype = 'accounts_receivable'  -- 0947
       and l.contact_id is not null  -- 0947
     group by l.contact_id  -- 0947
  )
  select d.contact_id, c.code, c.name,
         d.doc_kind, d.document_id, d.doc_no, d.doc_date, d.due_date,
         d.currency,
         round(d.outstanding, 2),
         round(d.outstanding * d.rate, 2),
         greatest(0, p_as_at - coalesce(d.due_date, d.doc_date))::integer,
         case
           when p_as_at <= coalesce(d.due_date, d.doc_date) then 'current'
           when p_as_at - coalesce(d.due_date, d.doc_date) <= 30 then '1_30'
           when p_as_at - coalesce(d.due_date, d.doc_date) <= 60 then '31_60'
           when p_as_at - coalesce(d.due_date, d.doc_date) <= 90 then '61_90'
           else 'over_90'
         end
    from documents d
    join public.contacts c on c.id = d.contact_id
   where round(d.outstanding, 2) <> 0
     and app.is_staff_member(p_org_id)
   order by c.name, d.doc_date, d.doc_no;
$function$;

CREATE OR REPLACE FUNCTION public.report_ap_aging(p_org_id uuid, p_as_at date DEFAULT app.today())
 RETURNS TABLE(contact_id uuid, contact_code text, contact_name text, doc_kind text, document_id uuid, doc_no text, doc_date date, due_date date, currency character, outstanding numeric, base_outstanding numeric, days_overdue integer, aging_bucket text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
  with allocations as (
    select a.bill_id, a.payment_id, a.amount, a.discount_amount
      from public.payment_allocations a
      join public.purchase_documents b on b.id = a.bill_id
       and b.gl_entry_id is not null and b.deleted_at is null
       and b.status <> 'void' and b.doc_date <= p_as_at
      left join public.purchase_payments p on p.id = a.payment_id
       and p.gl_entry_id is not null and p.deleted_at is null
       and p.status <> 'void'
      left join public.sales_documents cn on cn.id = a.credit_note_id
       and cn.gl_entry_id is not null and cn.deleted_at is null
       and cn.status <> 'void'
      left join public.withholding_certificates w on w.id = a.withholding_id
       and w.gl_entry_id is not null and w.deleted_at is null
       and w.status <> 'void'
      -- 0747. The same three as the receivables side: a contra, a
      -- deposit paid to the supplier and applied, and a post-dated
      -- cheque written out.
      left join public.contra_notes k on k.id = a.contra_id
       and k.gl_entry_id is not null and k.status <> 'void'
      left join public.deposit_notes n on n.id = a.deposit_id
       and n.gl_entry_id is not null and n.status <> 'void'
      left join public.post_dated_cheques q on q.id = a.pdc_id
       and q.gl_entry_id is not null
       and q.status in ('held', 'deposited', 'cleared')
     where a.org_id = p_org_id
       and coalesce(p.payment_date, cn.doc_date, w.cert_date, k.contra_date,
                    case when n.id is not null then a.applied_on end,
                    q.received_on) <= p_as_at
  ),
  documents as (
    select d.contact_id, d.doc_type::text as doc_kind, d.id as document_id,
           d.doc_no, d.doc_date, d.due_date, d.currency,
           coalesce(d.exchange_rate, 1) as rate,
           case when d.doc_type = 'purchase_credit_note' then -1 else 1 end
           * (d.total_amount - case
               when d.doc_type in ('bill', 'purchase_debit_note') then
                 coalesce((select sum(al.amount + al.discount_amount)
                             from allocations al where al.bill_id = d.id), 0)
               else 0 end) as outstanding
      from public.purchase_documents d
     where d.org_id = p_org_id
       and d.doc_type in ('bill', 'purchase_debit_note', 'purchase_credit_note')
       and d.gl_entry_id is not null
       and d.status <> 'void'
       and d.deleted_at is null
       and d.doc_date <= p_as_at
    union all
    select p.contact_id, 'payment', p.id, p.payment_no,
           p.payment_date, null::date, p.currency,
           coalesce(p.exchange_rate, 1),
           -(p.amount - coalesce((select sum(al.amount) from allocations al
                                   where al.payment_id = p.id), 0))
      from public.purchase_payments p
     where p.org_id = p_org_id
       and p.gl_entry_id is not null
       and p.status <> 'void'
       and p.deleted_at is null
       and p.payment_date <= p_as_at
    -- 0947. A foreign-exchange revaluation in effect on the as-at day.
    -- It moves the payable, against the supplier, with no document
    -- behind it -- so without this line the listing does not foot on the
    -- one day a revaluation stands, which is the month end somebody
    -- reconciles. From the ledger, so it agrees with it to the sen.
    union all  -- 0947
    select l.contact_id, 'revaluation', null::uuid, 'Revaluation',  -- 0947
           p_as_at, null::date, app.base_currency(p_org_id), 1::numeric,  -- 0947
           sum(l.credit - l.debit)  -- 0947
      from public.gl_lines l  -- 0947
      join public.gl_entries e on e.id = l.entry_id  -- 0947
      join public.accounts a on a.id = l.account_id  -- 0947
     where e.org_id = p_org_id and e.source = 'fx_revaluation'  -- 0947
       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947
       and a.account_subtype = 'accounts_payable'  -- 0947
       and l.contact_id is not null  -- 0947
     group by l.contact_id  -- 0947
  )
  select d.contact_id, c.code, c.name,
         d.doc_kind, d.document_id, d.doc_no, d.doc_date, d.due_date,
         d.currency,
         round(d.outstanding, 2),
         round(d.outstanding * d.rate, 2),
         greatest(0, p_as_at - coalesce(d.due_date, d.doc_date))::integer,
         case
           when p_as_at <= coalesce(d.due_date, d.doc_date) then 'current'
           when p_as_at - coalesce(d.due_date, d.doc_date) <= 30 then '1_30'
           when p_as_at - coalesce(d.due_date, d.doc_date) <= 60 then '31_60'
           when p_as_at - coalesce(d.due_date, d.doc_date) <= 90 then '61_90'
           else 'over_90'
         end
    from documents d
    join public.contacts c on c.id = d.contact_id
   where round(d.outstanding, 2) <> 0
     and app.is_staff_member(p_org_id)
   order by c.name, d.doc_date, d.doc_no;
$function$;
