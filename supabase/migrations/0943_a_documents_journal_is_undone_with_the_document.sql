-- =====================================================================
-- iAkauntan :: 0943 a document's journal is undone with the document
--
-- `reverse_gl_entry` -- "reverse this journal", which the journal
-- screen calls -- reversed any posted journal, a document's own
-- included. The ledger moved; the document did not.
--
-- Measured on 14 December 2026, locally, as the owner with the role
-- `authenticated`: an invoice's journal reversed directly left the
-- invoice posted and RM1000 owed while the receivable dropped by
-- RM1000; a receipt's journal reversed directly left the invoice it
-- paid completed and paid while the receivable owed its RM500 again.
-- Either way the aged listing stops footing to the control account.
--
-- Production on 14 December: its one reversal is a bank
-- transaction's; no document's journal has been reversed.
--
-- Answered "refuse a document's journal". `app.reverse_gl_entry_internal`
-- is `reverse_gl_entry` as it was, renamed and closed to the client;
-- `public.reverse_gl_entry` refuses a journal an invoice, bill, credit
-- or debit note (`sales_documents`, `purchase_documents`), receipt or
-- payment posted, naming it and how to undo it, and hands the rest to
-- the internal one. `void_sales_document` is restated from
-- `pg_get_functiondef` with only the lines marked 0943 changed, to
-- reverse through the internal one. The other six that reverse on
-- purpose -- contra, deposit, post-dated cheque, bank transfer, bank
-- line, revaluation -- reverse journals no such document posted, and
-- keep calling the public one unchanged.
-- =====================================================================

CREATE OR REPLACE FUNCTION app.reverse_gl_entry_internal(p_entry_id uuid, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_entry public.gl_entries;
  v_new_id uuid;
  v_period_id uuid;
  v_status text;
  v_on date := coalesce(p_date, app.today());
begin
  select * into v_entry from public.gl_entries where id = p_entry_id;
  if not found then raise exception 'Journal % not found', p_entry_id; end if;
  if not app.can_post(v_entry.org_id) then
    raise exception 'Insufficient privileges' using errcode = '42501';
  end if;
  if v_entry.status <> 'posted' then
    raise exception 'Only posted journals can be reversed' using errcode = '22023';
  end if;

  -- Reversing twice would contra the contra and put the entry back,
  -- which is the shape of the bug this migration exists to fix.
  if exists (select 1 from public.gl_entries r
              where r.reversed_entry_id = p_entry_id and r.status = 'posted') then
    raise exception 'Journal % has already been reversed', v_entry.entry_no
      using errcode = '22023';
  end if;

  -- 0888: a reversal undoes a journal, and cannot come before it. Dated
  -- earlier, the period between carries the undoing without the thing
  -- undone -- negative revenue in one month, the sale in the next.
  -- A foreign-exchange revaluation is the one exception: it is not
  -- undone but re-measured, and a run for an earlier month takes the
  -- standing one back on that month's day (`fx_shapes.sql`, "a rerun
  -- out of order").
  if v_on < v_entry.entry_date and v_entry.source <> 'fx_revaluation' then
    raise exception
      'Journal % is dated %, and a reversal cannot come before what it '
      'undoes. Date it on or after that day.', v_entry.entry_no,
      to_char(v_entry.entry_date, 'DD Mon YYYY') using errcode = '23514';
  end if;

  v_period_id := app.period_for_date(v_entry.org_id, v_on);
  if v_period_id is null then
    raise exception
      'No fiscal period covers %. Create the fiscal year before posting to it.',
      v_on using errcode = '23514';
  end if;
  select status into v_status from public.fiscal_periods where id = v_period_id;
  if v_status <> 'open' then
    raise exception 'Fiscal period for % is %', v_on, v_status using errcode = '23514';
  end if;

  insert into public.gl_entries (
    org_id, entry_no, entry_date, fiscal_period_id, source, source_table, source_id,
    description, reference, currency, exchange_rate, status, is_reversal,
    reversed_entry_id, posted_at, posted_by, created_by
  ) values (
    v_entry.org_id, app.next_document_number_internal(v_entry.org_id, 'journal'),
    v_on, v_period_id, v_entry.source,
    v_entry.source_table, v_entry.source_id,
    'Reversal of ' || v_entry.entry_no, v_entry.reference,
    v_entry.currency, v_entry.exchange_rate, 'posted', true, v_entry.id,
    now(), auth.uid(), auth.uid()
  ) returning id into v_new_id;

  insert into public.gl_lines (
    org_id, entry_id, line_no, account_id, description, debit, credit,
    currency, exchange_rate, contact_id, item_id, tax_code_id,
    -- 0930: and the rest of what the line says, so the pair nets in
    -- every one of them and not only in ringgit.
    fc_debit, fc_credit, tax_amount,
    project_code, department_code, matter_id)
  select org_id, v_new_id, line_no, account_id,
         'Reversal: ' || coalesce(description, ''),
         credit, debit, currency, exchange_rate, contact_id, item_id, tax_code_id,
         fc_credit, fc_debit, tax_amount,                 -- 0930
         project_code, department_code, matter_id         -- 0930
    from public.gl_lines where entry_id = p_entry_id;

  -- The original stays posted. The pair nets to zero, and both halves
  -- are on the page where an auditor can see what happened.
  return v_new_id;
end; $function$;


revoke all on function app.reverse_gl_entry_internal(uuid, date)
  from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.reverse_gl_entry(p_entry_id uuid, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_entry public.gl_entries;
  v_no    text;
begin
  select * into v_entry from public.gl_entries where id = p_entry_id;
  if not found then raise exception 'Journal % not found', p_entry_id; end if;
  if not app.can_post(v_entry.org_id) then
    raise exception 'Insufficient privileges' using errcode = '42501';
  end if;

  -- 0943. Not a journal a document posted. Reversed here, the ledger
  -- moves and the document does not: an invoice still owed that the
  -- receivable no longer holds, an invoice still paid that the
  -- receivable owes again. A document is undone with the document.
  if v_entry.source_table = 'sales_documents' then
    select d.doc_no into v_no from public.sales_documents d
     where d.id = v_entry.source_id and d.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by %, and reversing it here would leave % '
      'standing as it was. Void %, or raise a credit note against it.',
      v_entry.entry_no, coalesce(v_no, 'a sales document'),
      coalesce(v_no, 'it'), coalesce(v_no, 'it')
      using errcode = '23514';
  elsif v_entry.source_table = 'purchase_documents' then
    select d.doc_no into v_no from public.purchase_documents d
     where d.id = v_entry.source_id and d.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by %, and reversing it here would leave % '
      'standing as it was. Raise a credit note against it.',
      v_entry.entry_no, coalesce(v_no, 'a purchase document'),
      coalesce(v_no, 'it')
      using errcode = '23514';
  elsif v_entry.source_table = 'receipts' then
    select r.receipt_no into v_no from public.receipts r
     where r.id = v_entry.source_id and r.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by receipt %, and reversing it here would '
      'leave what it paid showing paid. Record the money going back '
      'instead.', v_entry.entry_no, coalesce(v_no, '?')
      using errcode = '23514';
  elsif v_entry.source_table = 'purchase_payments' then
    select p.payment_no into v_no from public.purchase_payments p
     where p.id = v_entry.source_id and p.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by payment %, and reversing it here would '
      'leave what it paid showing paid. Record the money coming back '
      'instead.', v_entry.entry_no, coalesce(v_no, '?')
      using errcode = '23514';
  end if;

  return app.reverse_gl_entry_internal(p_entry_id, p_date);
end;
$function$;

CREATE OR REPLACE FUNCTION public.void_sales_document(p_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_doc public.sales_documents;
  v_note text;   -- 0934
  v_e    record; -- 0936
  v_on   date;   -- 0937
  v_taken jsonb; -- 0937
  v_back numeric(18, 2); -- 0937
begin
  select * into v_doc from public.sales_documents where id = p_id;
  if not found then raise exception 'Document % not found', p_id; end if;
  if not app.can_post(v_doc.org_id) then
    raise exception 'Insufficient privileges' using errcode = '42501';
  end if;
  if v_doc.paid_amount > 0 then
    raise exception 'Cannot void %: payments have been applied', v_doc.doc_no;
  end if;
  -- 0934. Nor while a credit note credits it. The note has already
  -- taken the sale back; voiding the invoice takes it back again, and
  -- an allocated note counts above as a payment while one not yet
  -- allocated did not. Whatever its `deleted_at`: no door discards a
  -- note past draft, and one marked so some other way still has its
  -- journal standing.
  select c.doc_no into v_note
    from public.sales_documents c
   where c.original_invoice_id = v_doc.id
     and c.doc_type = 'credit_note'
     and c.status in ('posted', 'partial', 'completed')
   order by c.doc_no
   limit 1;
  if v_note is not null then
    raise exception
      'Cannot void %: credit note % credits it, and the two would take '
      'the sale back twice. Void the credit note first, or leave the '
      'invoice credited, which already undoes it.', v_doc.doc_no, v_note
      using errcode = '23514';
  end if;
  -- 0803. And asked of the e-Invoices themselves, as 0770 asks for one
  -- LHDN has not yet answered: the column above is a copy, and a copy
  -- is only as good as whoever last wrote it.
  if v_doc.einvoice_status = 'valid'
     or exists (select 1 from public.einvoice_documents e
                 where e.org_id = v_doc.org_id
                   and e.source_table = 'sales_documents'
                   and e.source_id = v_doc.id
                   and e.status = 'valid') then
    raise exception 'Cannot void %: cancel the e-Invoice with LHDN first', v_doc.doc_no;
  end if;
  -- 0770. Read from the e-Invoices themselves. One LHDN has and has not
  -- yet answered may come back valid, which is a cancellation of its
  -- own; voiding under it would leave LHDN holding a sale we do not.
  if exists (select 1 from public.einvoice_documents e
              where e.org_id = v_doc.org_id
                and e.source_table = 'sales_documents'
                and e.source_id = v_doc.id
                and e.status = 'submitted') then
    raise exception
      'Cannot void %: its e-Invoice is with LHDN awaiting validation. Wait '
      'for the answer, and if it is accepted, cancel it with LHDN first.',
      v_doc.doc_no
      using errcode = '55006';
  end if;

  if v_doc.gl_entry_id is not null then
    perform app.reverse_gl_entry_internal(v_doc.gl_entry_id,  -- 0943
      -- 0888: today, or the day it was posted if that is still to come.
      greatest(app.today(), (select e.entry_date from public.gl_entries e
                              where e.id = v_doc.gl_entry_id)));
  end if;

  -- 0936. And every other journal its goods went out or came back
  -- under: a bundle's components are costed in a journal of their
  -- own, which the reversal above does not reach.
  for v_e in
    select distinct e.id, e.entry_date
      from public.stock_movements m
      join public.gl_entries e on e.id = m.gl_entry_id
     where m.org_id = v_doc.org_id
       and m.source_table in ('sales_documents', 'sales_bundles')
       and m.source_id = v_doc.id
       and e.id is distinct from v_doc.gl_entry_id
     order by e.entry_date, e.id
  loop
    perform app.reverse_gl_entry_internal(v_e.id, greatest(app.today(), v_e.entry_date));  -- 0943
  end loop;

  -- 0936. And the goods. The journals above put the cost back on
  -- 1310; each movement the document made is undone by its
  -- opposite, the same quantity at the same unit cost, on the day
  -- of the reversal and tied to it, so the shelf moves by what 1310
  -- does. On the same line, so a batch or serial comes back as the
  -- one that went.
  insert into public.stock_movements (
    org_id, movement_no, movement_date, movement_type, item_id, warehouse_id,
    quantity, unit_cost, source_table, source_id, source_line_id, gl_entry_id,
    notes, created_by
  )
  select m.org_id,
         app.next_document_number_internal(m.org_id, 'stock_movement'),
         greatest(app.today(), m.movement_date),
         case m.movement_type
           when 'sales_delivery' then 'sales_return'
           when 'sales_return'   then 'sales_delivery'
           when 'assembly_out'   then 'assembly_in'
           when 'assembly_in'    then 'assembly_out'
         end::app.stock_movement_type,
         m.item_id, m.warehouse_id, -m.quantity, m.unit_cost,
         m.source_table, m.source_id, m.source_line_id,
         (select r.id from public.gl_entries r
           where r.reversed_entry_id = m.gl_entry_id
           order by r.created_at desc limit 1),
         'Void of ' || v_doc.doc_no, auth.uid()
    from public.stock_movements m
   where m.org_id = v_doc.org_id
     and m.source_table in ('sales_documents', 'sales_bundles')
     and m.source_id = v_doc.id
     and m.movement_type in ('sales_delivery', 'sales_return',
                             'assembly_out', 'assembly_in')
   order by m.movement_no;

  -- 0937. And the revenue it was earning over time. The reversal above
  -- took back the whole of what the invoice put into deferred revenue;
  -- the months still to come are cancelled, with no journal, since that
  -- has already cleared them. The months already recognised moved
  -- their share out of deferred revenue and into revenue, and are taken
  -- back: Dr each revenue account they credited, Cr deferred revenue,
  -- on the day of the reversal. Left running, the schedule went on
  -- releasing a void sale into revenue every month.
  if exists (select 1 from public.revenue_schedule_periods p
              where p.org_id = v_doc.org_id and p.document_id = v_doc.id) then
    v_on := greatest(app.today(),
                     coalesce((select e.entry_date from public.gl_entries e
                                where e.id = v_doc.gl_entry_id), app.today()));

    select coalesce(jsonb_agg(jsonb_build_object(
             'account_id', x.revenue_account_id,
             'description', 'Revenue recognised on ' || v_doc.doc_no || ', taken back',
             'debit', x.amt, 'credit', 0) order by x.revenue_account_id), '[]'::jsonb),
           coalesce(sum(x.amt), 0)
      into v_taken, v_back
      from (select p.revenue_account_id, sum(p.amount - p.cancelled_amount) as amt
              from public.revenue_schedule_periods p
             where p.org_id = v_doc.org_id
               and p.document_id = v_doc.id
               and p.gl_entry_id is not null
               and p.amount > p.cancelled_amount
             group by p.revenue_account_id) x;

    if v_back > 0 then
      perform public.create_gl_entry(
        v_doc.org_id, v_on, 'revenue_recognition'::app.journal_source,
        jsonb_build_array(jsonb_build_object(
          'account_id', app.deferred_revenue_account(v_doc.org_id),
          'description', 'Deferred revenue restored: ' || v_doc.doc_no || ' voided',
          'debit', 0, 'credit', v_back)) || v_taken,
        'Revenue taken back: ' || v_doc.doc_no || ' voided',
        'revenue_schedule_periods', v_doc.id, v_doc.doc_no,
        app.base_currency(v_doc.org_id), 1);
    end if;

    -- 0938. Recorded, as a credit note's are.
    insert into public.revenue_schedule_cancellations
      (org_id, period_id, cancelled_by_id, amount)
    select p.org_id, p.id, v_doc.id, p.amount - p.cancelled_amount
      from public.revenue_schedule_periods p
     where p.org_id = v_doc.org_id
       and p.document_id = v_doc.id
       and p.gl_entry_id is null
       and p.amount > p.cancelled_amount;

    update public.revenue_schedule_periods p
       set cancelled_amount = p.amount,
           cancelled_by_id  = v_doc.id
     where p.org_id = v_doc.org_id
       and p.document_id = v_doc.id
       and p.gl_entry_id is null
       and p.amount > p.cancelled_amount;
  end if;

  -- 0938. A credit note voided gives back the months it cancelled. Its
  -- cancellation moved its share of the months to come out of deferred
  -- revenue and into revenue, in a journal of its own that the
  -- reversal above does not reach: that journal is reversed, putting
  -- the share back into deferred revenue, and each month gets back what
  -- this note took from it, and no other note's. A month recognised
  -- since released only what was left of it; the note's share of it
  -- is released now, on the day of the reversal.
  if v_doc.doc_type = 'credit_note'
     and exists (select 1 from public.revenue_schedule_cancellations c
                  where c.org_id = v_doc.org_id
                    and c.cancelled_by_id = v_doc.id
                    and c.undone_at is null) then
    v_on := greatest(app.today(),
                     coalesce((select e.entry_date from public.gl_entries e
                                where e.id = v_doc.gl_entry_id), app.today()));

    for v_e in
      select e.id, e.entry_date
        from public.gl_entries e
       where e.org_id = v_doc.org_id
         and e.source_table = 'revenue_schedule_periods'
         and e.source_id = v_doc.id
         and not e.is_reversal
       order by e.entry_date, e.id
    loop
      perform app.reverse_gl_entry_internal(v_e.id, greatest(app.today(), v_e.entry_date));  -- 0943
    end loop;

    select coalesce(jsonb_agg(jsonb_build_object(
             'account_id', x.revenue_account_id,
             'description', 'Revenue released: ' || v_doc.doc_no || ' voided',
             'debit', 0, 'credit', x.amt) order by x.revenue_account_id), '[]'::jsonb),
           coalesce(sum(x.amt), 0)
      into v_taken, v_back
      from (select p.revenue_account_id, sum(c.amount) as amt
              from public.revenue_schedule_cancellations c
              join public.revenue_schedule_periods p on p.id = c.period_id
             where c.org_id = v_doc.org_id
               and c.cancelled_by_id = v_doc.id
               and c.undone_at is null
               and p.gl_entry_id is not null
             group by p.revenue_account_id) x;

    if v_back > 0 then
      perform public.create_gl_entry(
        v_doc.org_id, v_on, 'revenue_recognition'::app.journal_source,
        jsonb_build_array(jsonb_build_object(
          'account_id', app.deferred_revenue_account(v_doc.org_id),
          'description', 'Deferred revenue released: ' || v_doc.doc_no || ' voided',
          'debit', v_back, 'credit', 0)) || v_taken,
        'Revenue released: ' || v_doc.doc_no || ' voided',
        'revenue_schedule_periods', v_doc.id, v_doc.doc_no,
        app.base_currency(v_doc.org_id), 1);
    end if;

    update public.revenue_schedule_periods p
       set cancelled_amount = p.cancelled_amount - c.amount
      from (select c.period_id, sum(c.amount) as amount
              from public.revenue_schedule_cancellations c
             where c.org_id = v_doc.org_id
               and c.cancelled_by_id = v_doc.id
               and c.undone_at is null
             group by c.period_id) c
     where p.id = c.period_id;

    update public.revenue_schedule_cancellations c
       set undone_at = now()
     where c.org_id = v_doc.org_id
       and c.cancelled_by_id = v_doc.id
       and c.undone_at is null;

    -- Named after the note that still holds a share, if one does.
    update public.revenue_schedule_periods p
       set cancelled_by_id = (select c.cancelled_by_id
                                from public.revenue_schedule_cancellations c
                               where c.period_id = p.id and c.undone_at is null
                               order by c.created_at desc, c.id desc limit 1)
     where p.org_id = v_doc.org_id
       and p.id in (select c.period_id from public.revenue_schedule_cancellations c
                     where c.org_id = v_doc.org_id and c.cancelled_by_id = v_doc.id);
  end if;

  -- 0770. What LHDN never accepted is withdrawn. The submit sweep sends
  -- 'draft', 'queued', 'failed' and 'invalid' without looking at the
  -- invoice, so left as it was, an e-Invoice for this sale would still
  -- have gone -- and come back valid for a sale that is void.
  update public.einvoice_documents e
     set status = 'cancelled',
         cancelled_at = now(),
         cancellation_reason = 'Withdrawn before LHDN accepted it: '
           || v_doc.doc_no || ' was voided'
           || coalesce(' (' || nullif(btrim(p_reason), '') || ')', '')
   where e.org_id = v_doc.org_id
     and e.source_table = 'sales_documents'
     and e.source_id = v_doc.id
     and e.status in ('draft', 'queued', 'failed', 'invalid');

  update public.sales_documents
     set status = 'void',
         internal_notes = coalesce(internal_notes || E'\n', '') || 'Voided: ' || coalesce(p_reason, '')
   where id = p_id;
end;
$function$;
