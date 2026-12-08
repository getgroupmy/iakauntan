-- =====================================================================
-- iAkauntan :: 0931 a credit gives back what was charged
--
-- `credit_sales_invoice` and `credit_purchase_bill` copied each line's
-- price and not its own discount, nor its project, department or
-- matter. `transfer_document` -- a quotation or an order raised into an
-- invoice or a bill -- carried the project and the department and not
-- the matter.
--
-- Measured on 8 December 2026, locally, as the owner with the role
-- `authenticated`:
--
--   * an invoice line of RM1,000 less 10%, RM900, credited in full: a
--     credit note of RM1,000, posted as it is made -- receivables at
--     RM100 below nothing and sales at RM100 below nothing, a credit
--     the customer never paid for. The header's own discount is shared
--     by the lines' subtotals, so it went back 11% over as well;
--   * a bill line of RM500 less RM50, RM450, credited in full: a
--     purchase credit note of RM500;
--   * the credit notes' lines in no project, no department and no
--     matter, whatever the invoice's were;
--   * an order line on a matter and project P-2 raised into an invoice:
--     P-2 carried, the matter not, so the matter's ledger never sees
--     the bill to the client.
--
-- Production on 8 December: no line with a discount, and no credit note.
--
-- Answered "carry discount and dimensions". Each function is restated
-- from `pg_get_functiondef` with only the lines marked 0931 changed:
--
--   * a credit copies the line's discount percentage, which the line
--     works out again on the quantity credited; and a fixed discount by
--     the share of the line credited, rounded on what has been credited
--     in all -- so part-credits of a whole line give back exactly its
--     discount, to the sen -- with its project, department and matter;
--   * `transfer_document` carries the matter, on both sides.
-- =====================================================================

-- credit_sales_invoice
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
    created_by)
  values (
    v_doc.org_id, 'credit_note', v_no,
    -- 0889: today, or the original's own day if that is still to come.
    greatest(app.today(), v_doc.doc_date), greatest(app.today(), v_doc.doc_date),
    v_doc.contact_id, v_doc.currency, v_doc.exchange_rate, 'draft',
    -- The link this whole migration exists to create.
    p_invoice, p_invoice,
    coalesce(nullif(btrim(coalesce(p_reason, '')), ''),
             'Credit against ' || v_doc.doc_no),
    auth.uid())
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
      quantity, uom_code, unit_price, tax_code_id, tax_rate,
      is_tax_inclusive, warehouse_id, account_id,
      -- 0931: the line's own discount, and where it was booked.
      discount_percent, discount_amount,
      project_code, department_code, matter_id)
    select v_doc.org_id, v_note, v_n, 'item', l.item_id, l.description,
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

-- credit_purchase_bill
CREATE OR REPLACE FUNCTION public.credit_purchase_bill(p_bill uuid, p_lines jsonb DEFAULT NULL::jsonb, p_reason text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_src_net numeric(18, 2);
  v_new_net numeric(18, 2);
  v_share   numeric;
  v_doc  public.purchase_documents;
  v_note uuid;
  v_no   text;
  v_row  record;
  v_want numeric;
  v_n    integer := 0;
begin
  select * into v_doc from public.purchase_documents d
   where d.id = p_bill and d.doc_type = 'bill';
  if v_doc.id is null then
    raise exception 'No such bill.' using errcode = 'P0002';
  end if;
  if not app.can_post(v_doc.org_id) then
    raise exception
      'Crediting a bill posts a document, which needs permission this '
      'account has not been given.'
      using errcode = '42501';
  end if;
  if v_doc.status not in ('posted', 'partial', 'completed') then
    raise exception
      'That bill is %, so there is nothing to credit yet.', v_doc.status
      using errcode = '23514';
  end if;

  v_no := app.next_document_number_internal(
            v_doc.org_id, 'purchase_credit_note');

  insert into public.purchase_documents (
    org_id, doc_type, doc_no, doc_date, due_date, contact_id, currency,
    exchange_rate, status, original_bill_id, parent_id, notes, created_by)
  values (
    v_doc.org_id, 'purchase_credit_note', v_no,
    -- 0889: today, or the original's own day if that is still to come.
    greatest(app.today(), v_doc.doc_date), greatest(app.today(), v_doc.doc_date),
    v_doc.contact_id, v_doc.currency,
    -- The bill's rate, not today's. The credit reverses money recorded
    -- at that rate; re-resolving it would book an FX gain on a return.
    v_doc.exchange_rate, 'draft',
    p_bill, p_bill,
    coalesce(nullif(btrim(coalesce(p_reason, '')), ''),
             'Credit against ' || v_doc.doc_no),
    auth.uid())
  returning id into v_note;

  for v_row in
    select r.*,
           (select (e ->> 'quantity')::numeric
              from jsonb_array_elements(p_lines) e
             where (e ->> 'line')::uuid = r.line_id) as asked
      from public.bill_credit_remaining(p_bill) r
  loop
    v_want := case when p_lines is null then v_row.remaining
                   else coalesce(v_row.asked, 0) end;
    if v_want <= 0 then
      continue;
    end if;
    if v_want > v_row.remaining then
      raise exception
        'Only % of "%" is left uncredited on %, and this asks for %. A '
        'credit note is a document about money, not a claim for goods '
        'the supplier never sent.',
        v_row.remaining, v_row.description, v_doc.doc_no, v_want
        using errcode = '23514';
    end if;

    v_n := v_n + 1;
    -- 0924: an account closed since the bill posted is not named
    -- again (`0923` would refuse the whole credit): the line then
    -- posts as a line with no account of its own does.
    insert into public.purchase_document_lines (
      org_id, document_id, line_no, line_type, item_id, description,
      quantity, uom_code, unit_price, tax_code_id, tax_rate,
      is_tax_inclusive, warehouse_id, account_id,
      -- 0931: the line's own discount, and where it was booked.
      discount_percent, discount_amount,
      project_code, department_code, matter_id)
    select v_doc.org_id, v_note, v_n, 'item', l.item_id, l.description,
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
           case when coalesce(l.discount_percent, 0) > 0 or v_row.billed = 0 then 0
                else round(l.discount_amount * (v_row.credited + v_want) / v_row.billed, 2)
                   - round(l.discount_amount * v_row.credited / v_row.billed, 2) end,
           l.project_code, l.department_code, l.matter_id        -- 0931
      from public.purchase_document_lines l where l.id = v_row.line_id;
  end loop;

  if v_n = 0 then
    -- Nothing to credit. The half-built note needs no deleting: this
    -- raise unwinds the whole call, and the insert above goes with it.
    --
    -- `0269` deletes the row first, and the mutation run showed that
    -- line is dead there too — removing it changed no assertion, because
    -- there is no path out of here that does not raise. Said out loud so
    -- the next reader does not copy it back in thinking it was load
    -- bearing.
    raise exception
      'There is nothing left to credit on %.', v_doc.doc_no
      using errcode = '23514';
  end if;

  -- 0440. Same rule, same form. `purchase_documents` carries shipping
  -- and a discount; there is no service charge on the buying side.
  select coalesce(sum(line_subtotal), 0) into v_src_net
    from public.purchase_document_lines where document_id = p_bill;
  select coalesce(sum(line_subtotal), 0) into v_new_net
    from public.purchase_document_lines where document_id = v_note;

  v_share := case
    when v_src_net = 0 then case when p_lines is null then 1 else 0 end
    else v_new_net / v_src_net
  end;

  update public.purchase_documents d
     set shipping_amount = round(coalesce(v_doc.shipping_amount, 0) * v_share, 2),
         discount_amount = round(coalesce(v_doc.discount_amount, 0) * v_share, 2)
   where d.id = v_note;

  update public.purchase_document_lines
     set line_no = line_no where document_id = v_note;

  perform app.post_purchase_document_internal(v_note);
  return v_note;
end;
$function$;

-- transfer_document
CREATE OR REPLACE FUNCTION public.transfer_document(p_source_id uuid, p_target_type text, p_lines jsonb DEFAULT NULL::jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_sales      public.sales_documents;
  v_purchase   public.purchase_documents;
  v_is_sales   boolean;
  v_org        uuid;
  v_source_type text;
  v_counter    text;
  v_new_id     uuid;
  v_doc_no     text;
  v_due        date;
  v_term_id    uuid;
  v_term_days  integer;
  v_no         integer := 0;
  v_want       numeric(18, 4);
  v_left       numeric(18, 4);
  v_share      numeric(18, 8);
  v_src_net    numeric(18, 2);
  v_new_net    numeric(18, 2);
  -- 0646. What an approval rule would be about, if one covered this.
  v_kind       app.approval_entity;
  v_amount     numeric(18, 2);
  -- 0478. Who the new document is made out to, and their rows.
  v_holder     public.contacts;
  v_contact    uuid;
  v_person     uuid;
  v_address    uuid;
  r            record;
begin
  select * into v_sales from public.sales_documents where id = p_source_id;
  v_is_sales := found;

  if v_is_sales then
    v_org := v_sales.org_id;
    v_source_type := v_sales.doc_type::text;
    if v_sales.deleted_at is not null or v_sales.status = 'void' then
      raise exception 'Document % has been voided', v_sales.doc_no
        using errcode = '23514';
    end if;
  else
    select * into v_purchase from public.purchase_documents where id = p_source_id;
    if not found then
      raise exception 'Document % not found', p_source_id using errcode = 'P0002';
    end if;
    v_org := v_purchase.org_id;
    v_source_type := v_purchase.doc_type::text;
    if v_purchase.deleted_at is not null or v_purchase.status = 'void' then
      raise exception 'Document % has been voided', v_purchase.doc_no
        using errcode = '23514';
    end if;
  end if;

  if not app.can_write(v_org) then
    raise exception 'Insufficient privileges to transfer' using errcode = '42501';
  end if;
  perform app.require_side(v_org, case when v_is_sales then 'sales' else 'purchases' end);

  -- 0646. An approval rule that nothing consulted.
  --
  -- `app.refuse_unapproved_posting` is the only place an approval
  -- decision was ever read, and it fires on the transition into
  -- `posted`. SEVEN of the fifteen document types never post --
  -- quotation, proforma, sales order, delivery order, purchase
  -- requisition, purchase order, purchase return -- and the rule
  -- editor offers every one of them. So a company could set "purchase
  -- orders over ten thousand need the owner", save it, watch it appear
  -- in the list, submit an order for approval, have somebody approve
  -- it -- and the answer was written to a table nothing asked.
  --
  -- The transfer is where a document that does not post becomes an
  -- act: a requisition becomes an order, an order becomes goods
  -- received, a quotation becomes a sale. So the decision is read here
  -- too, with the same two functions the posting trigger uses, and a
  -- rule means the same thing whichever kind of document carries it.
  --
  -- On the SOURCE, not the target. The thing being authorised is
  -- acting on this document; a requisition is approved and then
  -- becomes an order, which is the order procurement is done in
  -- everywhere. The target gets its own gate at posting if it posts.
  --
  -- It inherits `app.approval_required`'s fail-open on the module, for
  -- the reason `approvals.sql` sets out at length: a company whose
  -- add-on lapsed must not be left holding documents it cannot move
  -- and no screen to release them.
  v_kind := case when v_is_sales then 'sales_document'
                 else 'purchase_document' end;
  -- 0908: in the company's own currency, as the posting gate reads it.
  v_amount := app.approval_amount(v_kind, p_source_id);
  if app.approval_required(v_org, v_kind, v_source_type, v_amount)
     and not app.is_approved(v_org, v_kind, p_source_id) then
    raise exception
      '% needs approving before it can be turned into a %. Send it for '
      'approval first.',
      case when v_is_sales then v_sales.doc_no else v_purchase.doc_no end,
      replace(p_target_type, '_', ' ')
      using errcode = '42501';
  end if;

  -- 0374. A price that ran out. A quotation and a proforma are both
  -- offers with a date on them, and turning one into an order or an
  -- invoice after that date charges last quarter's price for this
  -- quarter's work — quietly, because every downstream figure agrees
  -- with it. Refused rather than warned: honouring an expired quote is
  -- a decision somebody makes, and `extend_document_validity` is where
  -- they make it and where it is recorded.
  if v_is_sales
     and v_sales.doc_type in ('quotation', 'proforma')
     and v_sales.valid_until is not null
     and v_sales.valid_until < app.today() then
    raise exception
      '% was only valid until %. Extend it, or raise a new one at '
      'today''s prices.', v_sales.doc_no, to_char(v_sales.valid_until, 'DD Mon YYYY')
      using errcode = '23514';
  end if;

  -- Raises on a transition that is not part of either cycle.
  v_counter := app.transfer_counter(v_source_type, p_target_type);

  -- 0478. The offer was made to a prospect; the sale is the customer
  -- record's. Resolved before anything is written.
  if v_is_sales then
    v_contact := v_sales.contact_id;
    v_person  := v_sales.contact_person_id;
    v_address := v_sales.shipping_address_id;

    select * into v_holder from public.contacts where id = v_sales.contact_id;
    if v_holder.contact_type = 'prospect' then
      v_contact := app.customer_record_of(v_sales.contact_id);
      if v_contact is null then
        raise exception
          '% is a prospect. Create a Customer record for them first; '
          'the % is then made out to it.',
          v_holder.name,
          replace(p_target_type, '_', ' ')
          using errcode = '23514',
                hint = 'Open the prospect, then Records, then '
                       '"Create a Customer record".';
      end if;

      -- The same person and the same door, on the customer record's
      -- own rows; empty where there is no such row, never the
      -- prospect's.
      select p2.id into v_person
        from public.contact_persons p1
        join public.contact_persons p2
          on p2.contact_id = v_contact
         and p2.name = p1.name
         and coalesce(p2.email, '') = coalesce(p1.email, '')
       where p1.id = v_sales.contact_person_id
       order by p2.is_primary desc, p2.created_at
       limit 1;
      if not found then v_person := null; end if;

      select a2.id into v_address
        from public.contact_addresses a1
        join public.contact_addresses a2
          on a2.contact_id = v_contact
         and a2.label = a1.label
         and coalesce(a2.address_line1, '') = coalesce(a1.address_line1, '')
         and coalesce(a2.postcode, '') = coalesce(a1.postcode, '')
       where a1.id = v_sales.shipping_address_id
       order by a2.is_default desc, a2.created_at
       limit 1;
      if not found then v_address := null; end if;
    end if;
  end if;

  v_doc_no := app.next_document_number_internal(v_org, p_target_type);

  -- A document that will be settled needs a due date; ageing is built on
  -- it and a null there quietly parks the debt in "not yet due" forever.
  if p_target_type in ('invoice', 'bill') then
    v_term_id := case when v_is_sales then v_sales.payment_term_id
                      else v_purchase.payment_term_id end;
    if v_term_id is not null then
      select days into v_term_days from public.payment_terms where id = v_term_id;
    end if;
    v_due := app.today() + coalesce(v_term_days, 30);
  end if;

  if v_is_sales then
    insert into public.sales_documents (
      org_id, doc_type, doc_no, doc_date, due_date, contact_id,
      contact_person_id, shipping_address_id, reference, subject, parent_id,
      payment_term_id, currency, exchange_rate, salesperson_id,
      opportunity_id, matter_id, branch_id, notes, terms_conditions, status,
      created_by, delivery_date
    ) values (
      v_org, p_target_type::app.sales_doc_type, v_doc_no, app.today(), v_due,
      v_contact, v_person, v_address,
      v_sales.reference, v_sales.subject, v_sales.id,
      v_sales.payment_term_id, v_sales.currency, v_sales.exchange_rate,
      v_sales.salesperson_id, v_sales.opportunity_id, v_sales.matter_id,
      -- Which branch quoted it is which branch invoices it. An amount
      -- can be split across two invoices; a branch cannot, so this
      -- carries whole.
      v_sales.branch_id,
      v_sales.notes, v_sales.terms_conditions, 'draft', auth.uid(),
      -- 0374. The date promised on the quotation is the date promised on
      -- the order, and on the delivery order raised from it. Dropping it
      -- at each step is how a promise becomes nobody's.
      case when p_target_type in ('sales_order', 'delivery_order')
           then v_sales.delivery_date end
    ) returning id into v_new_id;

    for r in
      select l.*,
             (select (e ->> 'quantity')::numeric
                from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) e
               where (e ->> 'line_id')::uuid = l.id) as asked
        from public.sales_document_lines l
       where l.document_id = p_source_id
       order by l.line_no
    loop
      v_left := r.quantity - case v_counter
        when 'quantity_invoiced' then r.quantity_invoiced
        else r.quantity_fulfilled end;

      v_want := case when p_lines is null then greatest(v_left, 0)
                     else coalesce(r.asked, 0) end;
      if v_want <= 0 then continue; end if;

      if v_want > v_left then
        raise exception
          'Line % has % outstanding; % was asked for.',
          r.line_no, v_left, v_want using errcode = '23514';
      end if;

      v_no := v_no + 1;
      insert into public.sales_document_lines (
        org_id, document_id, line_no, line_type, item_id, description,
        classification_code, quantity, uom_code, unit_price, discount_percent,
        discount_amount, tax_code_id, tax_rate, is_tax_inclusive, warehouse_id,
        account_id, project_code, department_code, source_line_id,
        service_start, service_end,
        matter_id                                         -- 0931
      ) values (
        v_org, v_new_id, v_no, r.line_type, r.item_id, r.description,
        r.classification_code, v_want, r.uom_code, r.unit_price,
        r.discount_percent,
        -- A cash discount is proportional to what is being taken, not
        -- carried whole onto a partial transfer.
        case when r.quantity = 0 then 0
             else round(r.discount_amount * v_want / r.quantity, 2) end,
        r.tax_code_id, r.tax_rate, r.is_tax_inclusive, r.warehouse_id,
        r.account_id, r.project_code, r.department_code, r.id,
        -- The period is a property of what was sold, not of the piece of
        -- paper it was first written on. Dropping it here would let a
        -- quoted twelve-month contract arrive at the invoice as income
        -- earned on the day, and nobody would see it go.
        r.service_start, r.service_end,
        r.matter_id                                       -- 0931
      );
    end loop;

    -- The header amounts, on the same rule the line above states:
    -- proportional to what is being taken, not carried whole onto a
    -- partial transfer and not dropped on a whole one.
    --
    -- Before this they were not carried at all, so a quotation for
    -- RM1000 of goods with RM50 delivery and RM100 off the job was
    -- invoiced at RM1080 against RM1030 quoted: the customer was billed
    -- fifty ringgit more than the price they had agreed, because the
    -- discount went and the delivery went with it.
    --
    -- The share is measured on line value rather than on quantity,
    -- because two lines at different prices are not two equal halves of
    -- a delivery charge. It is taken against the *source's* total and
    -- not against what is left, so two half-transfers add back to one
    -- whole -- exactly the property the line-level proration has.
    v_src_net := coalesce(v_sales.subtotal, 0);
    select coalesce(subtotal, 0) into v_new_net
      from public.sales_documents where id = v_new_id;

    v_share := case
      -- A document whose lines come to nothing but which carries a
      -- delivery charge. There is no value to apportion by, so the
      -- only defensible answers are all of it on a whole transfer and
      -- none of it on a partial one.
      when v_src_net = 0 then case when p_lines is null then 1 else 0 end
      else v_new_net / v_src_net
    end;

    update public.sales_documents d
       set shipping_amount = round(coalesce(v_sales.shipping_amount, 0) * v_share, 2),
           discount_amount = round(coalesce(v_sales.discount_amount, 0) * v_share, 2),
           service_charge_amount =
             round(coalesce(v_sales.service_charge_amount, 0) * v_share, 2)
     where d.id = v_new_id;

    -- And then let the arithmetic be done by the one function that owns
    -- it. `app.recalc_sales_totals` is a trigger on the *lines*, so a
    -- header amount written after the last line is in the row and not
    -- in the total -- which is how the figures above came to disagree
    -- with each other in the first place. Touching a line re-runs it
    -- over the header this function has just finished writing.
    --
    -- Rather than either of the alternatives: computing the share
    -- before the header insert would mean writing the `v_want`
    -- expression a second time, where the two copies can drift apart
    -- silently; and setting `total_amount` here by hand would put this
    -- function in the business of arithmetic that belongs somewhere
    -- else, on a draft somebody is still going to edit.
    update public.sales_document_lines
       set line_no = line_no where document_id = v_new_id;
  else
    insert into public.purchase_documents (
      org_id, doc_type, doc_no, doc_date, due_date, contact_id,
      contact_person_id, reference, parent_id, payment_term_id,
      currency, exchange_rate, branch_id, notes, status, created_by
    ) values (
      v_org, p_target_type::app.purchase_doc_type, v_doc_no, app.today(), v_due,
      v_purchase.contact_id, v_purchase.contact_person_id,
      v_purchase.reference, v_purchase.id, v_purchase.payment_term_id,
      v_purchase.currency, v_purchase.exchange_rate, v_purchase.branch_id,
      v_purchase.notes, 'draft', auth.uid()
    ) returning id into v_new_id;

    for r in
      select l.*,
             (select (e ->> 'quantity')::numeric
                from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) e
               where (e ->> 'line_id')::uuid = l.id) as asked
        from public.purchase_document_lines l
       where l.document_id = p_source_id
       order by l.line_no
    loop
      -- 0903. On a purchase order a goods received note and a bill
      -- raised straight from the order each receive the goods, so the
      -- two draw on the one quantity. Goods received on a note are
      -- billed from the note, which clears what it accrued.
      v_left := r.quantity - case
        when v_source_type = 'purchase_order'
          then r.quantity_received + r.quantity_billed
        when v_counter = 'quantity_billed' then r.quantity_billed
        else r.quantity_received end;

      v_want := case when p_lines is null then greatest(v_left, 0)
                     else coalesce(r.asked, 0) end;
      if v_want <= 0 then continue; end if;

      if v_want > v_left then
        raise exception
          'Line % has % outstanding; % was asked for.',
          r.line_no, v_left, v_want using errcode = '23514';
      end if;

      v_no := v_no + 1;
      insert into public.purchase_document_lines (
        org_id, document_id, line_no, line_type, item_id, description,
        classification_code, quantity, uom_code, unit_price, discount_percent,
        discount_amount, tax_code_id, tax_rate, is_tax_inclusive, warehouse_id,
        account_id, project_code, department_code, source_line_id,
        matter_id                                         -- 0931
      ) values (
        v_org, v_new_id, v_no, r.line_type, r.item_id, r.description,
        r.classification_code, v_want, r.uom_code, r.unit_price,
        r.discount_percent,
        case when r.quantity = 0 then 0
             else round(r.discount_amount * v_want / r.quantity, 2) end,
        r.tax_code_id, r.tax_rate, r.is_tax_inclusive, r.warehouse_id,
        r.account_id, r.project_code, r.department_code, r.id,
        r.matter_id                                       -- 0931
      );
    end loop;

    -- The same on the buying side. A purchase order with carriage on it
    -- part-received and part-billed would otherwise be billed for the
    -- goods and never for the carriage. There is no service charge on a
    -- purchase document: a supplier's is a line on their bill.
    v_src_net := coalesce(v_purchase.subtotal, 0);
    select coalesce(subtotal, 0) into v_new_net
      from public.purchase_documents where id = v_new_id;

    v_share := case
      when v_src_net = 0 then case when p_lines is null then 1 else 0 end
      else v_new_net / v_src_net
    end;

    update public.purchase_documents d
       set shipping_amount = round(coalesce(v_purchase.shipping_amount, 0) * v_share, 2),
           discount_amount = round(coalesce(v_purchase.discount_amount, 0) * v_share, 2)
     where d.id = v_new_id;

    -- The same touch, for the same reason.
    update public.purchase_document_lines
       set line_no = line_no where document_id = v_new_id;
  end if;

  if v_no = 0 then
    -- 0903. Where the other road took it, say which, and where to go.
    if not v_is_sales and v_source_type = 'purchase_order'
       and p_lines is null
       and exists (select 1 from public.purchase_document_lines l
                    where l.document_id = p_source_id
                      and case p_target_type when 'bill' then l.quantity_received
                                             else l.quantity_billed end > 0) then
      raise exception '%', case p_target_type
        when 'bill' then format(
          '%s has been received on a goods received note. Bill it from '
          'the note, which clears what the note accrued.', v_purchase.doc_no)
        else format(
          '%s has been billed straight from the order, and that bill '
          'received the goods.', v_purchase.doc_no) end
        using errcode = '23514';
    end if;
    -- Nothing was left to take. The empty document is rolled back rather
    -- than left behind, because a stray zero-line draft in the numbering
    -- sequence is a document somebody has to explain later.
    raise exception
      'Nothing left to transfer — every line has already been taken forward.'
      using errcode = '23514';
  end if;

  return v_new_id;
end;
$function$;
