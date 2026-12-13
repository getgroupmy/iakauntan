-- =====================================================================
-- iAkauntan :: 0939 a credit note cancels the months of the line it
-- credits
--
-- `app.cancel_revenue_schedule` cancels a credit note's share of the
-- months an invoice has still to release. It took the share as the
-- note's subtotal over the whole invoice's, and applied it to what was
-- LEFT of each month. So a second note took its share of what the first
-- had left, not of the month; and a note crediting one line took a
-- share of every deferred line beside it.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: a year of service from next month credited a quarter
-- and then another quarter left each month about 43% cancelled, not
-- 50% -- revenue at -RM75 now, to come back RM75 too high later. A note
-- crediting only the RM1000 goods line of an invoice that also defers
-- RM1200 of service cancelled RM545.46 of the service's months. Over
-- the life the totals come right; month by month they do not.
--
-- Production on 13 December: no schedule and no credit note.
--
-- Answered "by the line it credits". Since `0932` a credit line names
-- the line it credits. The function is restated from what `0938` left,
-- with only the lines marked 0939 changed: a month is cancelled by the
-- share the note credits of ITS line, and only what the note credits
-- naming no line is shared across the whole document, as before; the
-- share is of the month's own amount, never more than is left of it.
-- =====================================================================

CREATE OR REPLACE FUNCTION app.cancel_revenue_schedule(p_credit_note_id uuid)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_cn      public.sales_documents;
  v_inv     public.sales_documents;
  v_ratio   numeric;
  v_row     record;
  v_take    numeric(18, 2);
  v_total   numeric(18, 2) := 0;
  v_credits jsonb := '[]'::jsonb;
  v_defer   uuid;
begin
  select * into v_cn from public.sales_documents where id = p_credit_note_id;
  if v_cn.original_invoice_id is null then
    return 0;
  end if;

  select * into v_inv from public.sales_documents
   where id = v_cn.original_invoice_id;
  if v_inv.id is null or coalesce(v_inv.subtotal, 0) = 0 then
    return 0;
  end if;

  -- By value, and never more than the whole. A credit note larger than
  -- the invoice cancels it and no more; the excess is a matter for the
  -- receivable, not for the schedule.
  -- 0939. Only what the note credits WITHOUT naming a line is shared
  -- across the whole document; what it credits line by line is that
  -- line's share, below. A note crediting goods alone cancels none of
  -- the service beside them.
  v_ratio := coalesce((select sum(cl.line_subtotal)
                         from public.sales_document_lines cl
                        where cl.document_id = v_cn.id
                          and cl.credits_line_id is null), 0)
             / v_inv.subtotal;

  for v_row in
    select p.id, p.revenue_account_id, p.amount - p.cancelled_amount as remaining,
           p.amount,  -- 0939
           least(v_ratio + coalesce((select sum(cl.line_subtotal) / nullif(il.line_subtotal, 0)
                                       from public.sales_document_lines cl
                                      where cl.document_id = v_cn.id
                                        and cl.credits_line_id = il.id), 0),
                 1) as ratio  -- 0939
      from public.revenue_schedule_periods p
      join public.sales_document_lines il on il.id = p.line_id  -- 0939
     where p.document_id = v_inv.id
       and p.gl_entry_id is null
       and p.amount > p.cancelled_amount
     order by p.period_end
  loop
    -- 0939. Its share of the month as it was, not of what an earlier
    -- note left of it, and never more than is left.
    v_take := least(round(v_row.amount * v_row.ratio, 2), v_row.remaining);
    if v_take <= 0 then
      continue;
    end if;

    update public.revenue_schedule_periods
       set cancelled_amount = cancelled_amount + v_take,
           cancelled_by_id  = p_credit_note_id
     where id = v_row.id;
    -- 0938. And which note took how much of which month, so a void of
    -- the note can give back exactly its own share.
    insert into public.revenue_schedule_cancellations
      (org_id, period_id, cancelled_by_id, amount)
    values (v_cn.org_id, v_row.id, p_credit_note_id, v_take);

    v_total := v_total + v_take;
    v_credits := v_credits || jsonb_build_object(
      'account_id', v_row.revenue_account_id,
      'description', 'Deferred revenue cancelled',
      'debit', 0, 'credit', v_take);
  end loop;

  if v_total = 0 then
    return 0;
  end if;

  -- Dr the liability, Cr the revenue accounts the periods would have
  -- credited. Summed from the individual reductions, so it balances by
  -- construction.
  v_defer := app.deferred_revenue_account(v_cn.org_id);
  perform public.create_gl_entry(
    v_cn.org_id,
    v_cn.doc_date,
    'revenue_recognition'::app.journal_source,
    jsonb_build_array(jsonb_build_object(
      'account_id', v_defer,
      'description', 'Deferred revenue cancelled by ' || coalesce(v_cn.doc_no, ''),
      'debit', v_total, 'credit', 0)) || v_credits,
    'Deferred revenue cancelled by ' || coalesce(v_cn.doc_no, ''),
    'revenue_schedule_periods', p_credit_note_id,
    v_cn.doc_no, app.base_currency(v_cn.org_id), 1);

  return v_total;
end;
$function$;
