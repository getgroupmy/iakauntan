-- =====================================================================
-- iAkauntan :: 0934 a credited invoice is not voided as well
--
-- `void_sales_document` reverses an invoice's journal. It refuses one
-- with payments applied -- and a credit note allocated to the invoice
-- counts as one -- but not one a credit note credits before it is
-- allocated.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: an invoice of RM100 credited in full, and the
-- invoice then voided. Both went through. The note took the sale back,
-- the void took it back again: receivables and revenue each RM100
-- below where they belong, and the RM100 note still open, to be paid
-- out or set against something else.
--
-- Bills have no void; the buying side is not this.
--
-- Production on 13 December: no credit note at all.
--
-- Answered "refuse the void". `void_sales_document` refuses an
-- invoice that a credit note credits -- one that has reached the
-- ledger, allocated or not, and is not void -- and names the note.
-- Void the note first, or leave the invoice credited, which already
-- undoes it. Restated from `pg_get_functiondef` with only the lines
-- marked 0934 added.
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
