-- =====================================================================
-- iAkauntan :: 0941 a credit note carries its invoice's salesperson
--
-- `credit_sales_invoice` raised a note with no salesperson. Sales by
-- person (`report_sales_by_person`) puts a document under the person
-- it names, so a return landed in "Not attributed" and the
-- salesperson kept the sale it undid, and the commission on it.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: RM100 credited off a RM300 invoice made by a
-- salesperson at 5%. Her commission stayed RM15; the RM100 sat in "Not
-- attributed".
--
-- Production on 13 December: no salesperson and no credit note.
--
-- Answered "note carries salesperson". The function is restated from
-- `pg_get_functiondef` with only the lines marked 0941 changed: the
-- note names the invoice's salesperson, active or not -- the sale was
-- theirs. Notes raised before are left as they are.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.credit_sales_invoice(p_invoice uuid, p_lines jsonb DEFAULT NULL::jsonb, p_reason text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_src_net numeric(18, 2);
  v_new_net numeric(18, 2);
  v_share   numeric;
  v_doc   public.sales_documents;
  v_note  uuid;
  v_no    text;
  v_row   record;
  v_want  numeric;
  v_n     integer := 0;
begin
  select * into v_doc from public.sales_documents d
   where d.id = p_invoice and d.doc_type = 'invoice';
  if v_doc.id is null then
    raise exception 'No such invoice.' using errcode = 'P0002';
  end if;
  if not app.can_post(v_doc.org_id) then
    raise exception
      'Crediting an invoice posts a document, which needs permission this '
      'account has not been given.'
      using errcode = '42501';
  end if;
  -- Posted, part-paid or paid in full -- all three are invoices that
  -- have reached the ledger and can be credited. A counter sale's
  -- invoice is `completed` the moment the till takes the money, so
  -- testing for `posted` alone would refuse to credit exactly the sales
  -- this migration exists for.
  if v_doc.status not in ('posted', 'partial', 'completed') then
    raise exception
      'That invoice is %, so there is nothing to credit yet.', v_doc.status
      using errcode = '23514';
  end if;

  v_no := app.next_document_number_internal(v_doc.org_id, 'credit_note');

  insert into public.sales_documents (
    org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency,
    exchange_rate, status, original_invoice_id, parent_id, notes,
    created_by,
    salesperson_id)  -- 0941
  values (
    v_doc.org_id, 'credit_note', v_no,
    -- 0889: today, or the original's own day if that is still to come.
    greatest(app.today(), v_doc.doc_date), greatest(app.today(), v_doc.doc_date),
    v_doc.contact_id, v_doc.currency, v_doc.exchange_rate, 'draft',
    -- The link this whole migration exists to create.
    p_invoice, p_invoice,
    coalesce(nullif(btrim(coalesce(p_reason, '')), ''),
             'Credit against ' || v_doc.doc_no),
    auth.uid(),
    -- 0941. Whoever made the sale: a return comes off their sales and
    -- their commission, not off nobody's.
    v_doc.salesperson_id)
  returning id into v_note;

  for v_row in
    select r.*,
           (select (e ->> 'quantity')::numeric
              from jsonb_array_elements(p_lines) e
             where (e ->> 'line')::uuid = r.line_id) as asked
      from public.invoice_credit_remaining(p_invoice) r
  loop
    -- Null asks for everything left; a named line asks for what it says.
    v_want := case when p_lines is null then v_row.remaining
                   else coalesce(v_row.asked, 0) end;
    if v_want <= 0 then
      continue;
    end if;
    if v_want > v_row.remaining then
      raise exception
        'Only % of "%" is left uncredited on %, and this asks for %. A '
        'credit note is a document about money, not authorisation to '
        'invent a return.',
        v_row.remaining, v_row.description, v_doc.doc_no, v_want
        using errcode = '23514';
    end if;

    v_n := v_n + 1;
    -- 0924: with the account the invoice's line was booked to, so the
    -- credit goes back where the sale went. One that has been closed
    -- since is not named again (`0923`): the line then posts as a line
    -- with no account of its own does.
    insert into public.sales_document_lines (
      org_id, document_id, line_no, line_type, item_id, description,
      credits_line_id,                                      -- 0932
      quantity, uom_code, unit_price, tax_code_id, tax_rate,
      is_tax_inclusive, warehouse_id, account_id,
      -- 0931: the line's own discount, and where it was booked.
      discount_percent, discount_amount,
      project_code, department_code, matter_id)
    select v_doc.org_id, v_note, v_n, 'item', l.item_id, l.description,
           l.id,                                                 -- 0932
           v_want, l.uom_code, l.unit_price, l.tax_code_id, l.tax_rate,
           l.is_tax_inclusive, l.warehouse_id,
           (select a.id from public.accounts a
             where a.id = l.account_id
               and a.deleted_at is null and a.is_active),
           l.discount_percent,                                   -- 0931
           -- 0931: a fixed discount by the share of the line credited,
           -- rounded on what has been credited in all, so the credits
           -- of a whole line give back exactly its discount. A
           -- percentage is worked out again on the line, as it was.
           case when coalesce(l.discount_percent, 0) > 0 or v_row.invoiced = 0 then 0
                else round(l.discount_amount * (v_row.credited + v_want) / v_row.invoiced, 2)
                   - round(l.discount_amount * v_row.credited / v_row.invoiced, 2) end,
           l.project_code, l.department_code, l.matter_id        -- 0931
      from public.sales_document_lines l where l.id = v_row.line_id;
  end loop;

  if v_n = 0 then
    -- Nothing to credit. The half-built note is removed rather than
    -- left as an empty document somebody has to explain.
    delete from public.sales_documents d where d.id = v_note;
    raise exception
      'There is nothing left to credit on %.', v_doc.doc_no
      using errcode = '23514';
  end if;

  -- 0440. The header charges, apportioned by the share of the invoice
  -- being credited -- `0417`'s rule, in `0417`'s form.
  select coalesce(sum(line_subtotal), 0) into v_src_net
    from public.sales_document_lines where document_id = p_invoice;
  select coalesce(sum(line_subtotal), 0) into v_new_net
    from public.sales_document_lines where document_id = v_note;

  v_share := case
    -- An invoice whose lines net to zero -- all of it discounted, or a
    -- swap -- has no share to take. All of it on a whole credit and
    -- none on a partial one are the only defensible answers.
    when v_src_net = 0 then case when p_lines is null then 1 else 0 end
    else v_new_net / v_src_net
  end;

  update public.sales_documents d
     set shipping_amount = round(coalesce(v_doc.shipping_amount, 0) * v_share, 2),
         discount_amount = round(coalesce(v_doc.discount_amount, 0) * v_share, 2),
         service_charge_amount =
           round(coalesce(v_doc.service_charge_amount, 0) * v_share, 2)
   where d.id = v_note;

  -- And let the totals be recomputed by the trigger that owns them. It
  -- fires on the lines, so a header amount written after the last line
  -- is in the row and not in the total.
  update public.sales_document_lines
     set line_no = line_no where document_id = v_note;

  perform app.post_sales_document_internal(v_note);
  return v_note;
end;
$function$;
