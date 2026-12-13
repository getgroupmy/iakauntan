-- =====================================================================
-- iAkauntan :: 0937 a void stops the revenue it was earning
--
-- An invoice line with a service period does not credit revenue when
-- it posts: it credits deferred revenue (2127), and a schedule of
-- months (`revenue_schedule_periods`) releases it into revenue as each
-- month ends (`recognise_revenue`). A credit note stops the schedule
-- (`0310`). A void did not. `void_sales_document` reversed the
-- invoice's journal -- taking the whole of it back out of 2127 -- and
-- left the schedule running.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: RM1200 of a year's service from seventy days ago,
-- two months recognised (RM200.55), then voided. 2127 was left at a
-- RM200.55 debit -- a liability below nothing -- and revenue at
-- RM200.55 for a sale that is void. Recognised a year on, the ten
-- months to come released as well: revenue RM1200, 2127 RM1200 debit.
--
-- Production on 13 December: no line with a service period, no
-- schedule.
--
-- Answered "stop it and take it back". The function is restated from
-- `pg_get_functiondef` of what `0936` left, with only the lines marked
-- 0937 added: the months to come are cancelled, naming the void as
-- what cancelled them, with no journal; the months recognised are
-- taken back, Dr each revenue account they credited and Cr 2127, on
-- the day of the reversal. Both come back to nothing.
-- =====================================================================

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
    perform public.reverse_gl_entry(v_doc.gl_entry_id,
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
    perform public.reverse_gl_entry(v_e.id, greatest(app.today(), v_e.entry_date));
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

    update public.revenue_schedule_periods p
       set cancelled_amount = p.amount,
           cancelled_by_id  = v_doc.id
     where p.org_id = v_doc.org_id
       and p.document_id = v_doc.id
       and p.gl_entry_id is null
       and p.amount > p.cancelled_amount;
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
