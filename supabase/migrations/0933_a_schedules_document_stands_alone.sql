-- =====================================================================
-- iAkauntan :: 0933 a schedule's document stands alone
--
-- A schedule is a snapshot of an invoice or a bill. `app.snapshot_document`
-- keeps every column of each line but a few that belong to the document
-- it came off -- written that way so a column added later is not
-- dropped -- and so it kept the line's ties to other documents: the
-- line it was raised from (`source_line_id`), the forecast it came from
-- (`forecast_line_id`), the line it credits (`credits_line_id`, `0932`)
-- and what has been billed or received against it. `app.raise_recurring_document`
-- put them back on every document it raised.
--
-- Measured on 10 December 2026, locally, as the owner with the role
-- `authenticated`: an order of twelve months; the first month invoiced
-- from it; a monthly schedule made from that invoice. Its first raise
-- named the order's line as its own source, and the order read two of
-- twelve invoiced -- climbing by one with every month the schedule
-- runs, past the order's quantity, while nothing the order says reaches
-- the schedule.
--
-- Production on 10 December: no schedule at all.
--
-- Answered "schedule stands alone". The snapshot leaves the ties and
-- the progress counts out, and each raise clears them, for a schedule
-- snapshotted before this. The two functions are restated from
-- `pg_get_functiondef` with only the lines marked 0933 added.
-- =====================================================================

-- app.snapshot_document
CREATE OR REPLACE FUNCTION app.snapshot_document(p_document_id uuid, p_kind text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_header jsonb;
  v_lines jsonb;
begin
  if p_kind = 'sales' then
    select jsonb_build_object(
             'contact_id', d.contact_id,
             'contact_person_id', d.contact_person_id,
             'shipping_address_id', d.shipping_address_id,
             'subject', d.subject,
             'reference', d.reference,
             'currency', d.currency,
             'payment_term_id', d.payment_term_id,
             'discount_percent', d.discount_percent,
             'discount_amount', d.discount_amount,
             'shipping_amount', d.shipping_amount,
             -- 0706. How the document rounds. A standing order from
             -- the same supplier meets the same rounding habit
             -- every month, and a schedule that dropped it would
             -- put back the sen the first bill proved was not
             -- rounded. Null on a snapshot taken before 0706,
             -- which reads as the company's own setting -- the
             -- behaviour those schedules already have.
             'rounding_method', d.rounding_method,
             -- `0410` put a service charge on the header. It was not
             -- added here, so every raise of a schedule made from a
             -- document carrying one billed short by exactly that
             -- amount -- see `0416`'s header.
             'service_charge_amount', d.service_charge_amount,
             -- `0418` put the tax on that charge beside it, two
             -- migrations after `0416` added the line above, and this
             -- was not told about either. Without the code
             -- `report_sst_summary` joins to nothing and drops the
             -- whole charge from the return -- see `0441`'s header.
             'service_charge_tax_code_id', d.service_charge_tax_code_id,
             'service_charge_tax', d.service_charge_tax,
             -- `0131` and `0021`. A schedule that forgets which branch
             -- or which matter the work belongs to puts every future
             -- invoice in the wrong place in the reports it feeds.
             'branch_id', d.branch_id,
             'matter_id', d.matter_id,
             'salesperson_id', d.salesperson_id,
             'notes', d.notes,
             'terms_conditions', d.terms_conditions,
             'custom_fields', d.custom_fields)
      into v_header
      from public.sales_documents d where d.id = p_document_id;

    -- Everything on the line except what belongs to the document it
    -- came off. Listing what to keep instead would quietly drop any
    -- column added after today.
    select jsonb_agg(to_jsonb(l)
             - 'id' - 'org_id' - 'document_id' - 'created_at' - 'updated_at'
             - 'quantity_fulfilled' - 'quantity_invoiced' - 'cost_amount'
             -- 0933: and what ties the line to another document's -- the
             -- line it was raised from, forecast from or credits, and what
             -- has been billed or received against it. A schedule's
             -- documents stand alone.
             - 'source_line_id' - 'forecast_line_id' - 'credits_line_id'
             - 'quantity_billed' - 'quantity_received'
             order by l.line_no)
      into v_lines
      from public.sales_document_lines l where l.document_id = p_document_id;
  else
    select jsonb_build_object(
             'contact_id', d.contact_id,
             'contact_person_id', d.contact_person_id,
             'reference', d.reference,
             'currency', d.currency,
             'payment_term_id', d.payment_term_id,
             'discount_percent', d.discount_percent,
             'discount_amount', d.discount_amount,
             'shipping_amount', d.shipping_amount,
             -- 0706. How the document rounds. A standing order from
             -- the same supplier meets the same rounding habit
             -- every month, and a schedule that dropped it would
             -- put back the sen the first bill proved was not
             -- rounded. Null on a snapshot taken before 0706,
             -- which reads as the company's own setting -- the
             -- behaviour those schedules already have.
             'rounding_method', d.rounding_method,
             -- `0131`, the same omission on the buying side. There is
             -- no service charge on a purchase document: a supplier's
             -- is a line on their bill, not a header amount of ours.
             'branch_id', d.branch_id,
             'requires_self_billed', d.requires_self_billed,
             'notes', d.notes,
             'custom_fields', d.custom_fields)
      into v_header
      from public.purchase_documents d where d.id = p_document_id;

    select jsonb_agg(to_jsonb(l)
             - 'id' - 'org_id' - 'document_id' - 'created_at' - 'updated_at'
             - 'quantity_fulfilled' - 'quantity_invoiced' - 'cost_amount'
             -- 0933: and what ties the line to another document's -- the
             -- line it was raised from, forecast from or credits, and what
             -- has been billed or received against it. A schedule's
             -- documents stand alone.
             - 'source_line_id' - 'forecast_line_id' - 'credits_line_id'
             - 'quantity_billed' - 'quantity_received'
             order by l.line_no)
      into v_lines
      from public.purchase_document_lines l where l.document_id = p_document_id;
  end if;

  if v_header is null then
    raise exception 'Document % not found', p_document_id using errcode = 'P0002';
  end if;
  if v_lines is null then
    raise exception 'A schedule needs a document with lines on it'
      using errcode = '22023';
  end if;

  return jsonb_build_object('header', v_header, 'lines', v_lines);
end; $function$;

-- app.raise_recurring_document
CREATE OR REPLACE FUNCTION app.raise_recurring_document(p_id uuid, p_on date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  r public.recurring_documents;
  v_header jsonb;
  v_line jsonb;
  v_doc uuid;
  v_rate numeric(18, 8);
  v_currency char(3);
  v_base char(3);
  v_no integer := 0;
begin
  select * into r from public.recurring_documents where id = p_id;
  if not found then
    raise exception 'Schedule not found' using errcode = 'P0002';
  end if;

  v_header := r.template -> 'header';
  v_currency := coalesce(v_header ->> 'currency', 'MYR');
  select base_currency into v_base from public.organizations where id = r.org_id;

  -- A retainer billed in dollars is billed at the rate on the day it is
  -- raised, not the rate on the day the schedule was made.
  v_rate := case when v_currency = coalesce(v_base, 'MYR') then 1
                 else app.exchange_rate_for(r.org_id, v_currency, p_on) end;

  if r.kind = 'sales' then
    insert into public.sales_documents (
      org_id, doc_type, doc_no, doc_date, due_date,
      contact_id, contact_person_id, shipping_address_id,
      subject, reference, currency, exchange_rate, payment_term_id,
      discount_percent, discount_amount, shipping_amount, rounding_method,
      service_charge_amount, service_charge_tax_code_id, service_charge_tax,
      branch_id, matter_id, salesperson_id,
      notes, terms_conditions, custom_fields, status)
    values (
      r.org_id, 'invoice',
      app.next_document_number_internal(r.org_id, 'invoice'),
      p_on, p_on + r.payment_terms_days,
      r.contact_id,
      (v_header ->> 'contact_person_id')::uuid,
      (v_header ->> 'shipping_address_id')::uuid,
      v_header ->> 'subject', v_header ->> 'reference',
      v_currency, v_rate, (v_header ->> 'payment_term_id')::uuid,
      coalesce((v_header ->> 'discount_percent')::numeric, 0),
      coalesce((v_header ->> 'discount_amount')::numeric, 0),
      coalesce((v_header ->> 'shipping_amount')::numeric, 0),
      -- 0706. Plain text and no `coalesce`: null is a value here and
      -- means the company's own setting, which is exactly what a
      -- schedule snapshotted before 0706 has and should keep.
      v_header ->> 'rounding_method',
      -- `coalesce` and not a bare cast, because a schedule snapshotted
      -- before this migration has no such key and a missing key reads
      -- as null. Those schedules keep billing what they always billed
      -- until somebody saves the template again; there is nothing on
      -- `recurring_documents` pointing back at the document they were
      -- made from, so they cannot be re-derived here.
      coalesce((v_header ->> 'service_charge_amount')::numeric, 0),
      -- `0441`. The tax on that charge and the code it is under, for
      -- the same reason and with the same `coalesce`: a schedule
      -- snapshotted before `0441` has neither key, and a missing key
      -- reads as null. Those keep billing what they always billed --
      -- untaxed on the return -- until somebody saves the template
      -- again, which is the same limit `0416` recorded and for the same
      -- reason: nothing on `recurring_documents` points back at the
      -- document the snapshot was taken from.
      (v_header ->> 'service_charge_tax_code_id')::uuid,
      coalesce((v_header ->> 'service_charge_tax')::numeric, 0),
      (v_header ->> 'branch_id')::uuid,
      (v_header ->> 'matter_id')::uuid,
      (v_header ->> 'salesperson_id')::uuid,
      v_header ->> 'notes', v_header ->> 'terms_conditions',
      coalesce(v_header -> 'custom_fields', '{}'::jsonb), 'draft')
    returning id into v_doc;

    for v_line in select * from jsonb_array_elements(r.template -> 'lines')
    loop
      v_no := v_no + 1;
      -- The columns dropped from the snapshot have to come back with
      -- values: `jsonb_populate_record` leaves a missing key null, and
      -- this insert names every column, so a null reaches a NOT NULL.
      insert into public.sales_document_lines
      select (jsonb_populate_record(
                null::public.sales_document_lines,
                v_line || jsonb_build_object(
                  'id', gen_random_uuid(),
                  'org_id', r.org_id,
                  'document_id', v_doc,
                  'line_no', v_no,
                  'quantity_fulfilled', 0,
                  'quantity_invoiced', 0,
                  'cost_amount', 0,
                  -- 0933: a template snapshotted before 0933 may still
                  -- carry these; a schedule's document stands alone.
                  'source_line_id', null,
                  'forecast_line_id', null,
                  'credits_line_id', null,
                  'quantity_billed', 0,
                  'quantity_received', 0,
                  'created_at', now(),
                  'updated_at', now()))).*;
    end loop;
  else
    insert into public.purchase_documents (
      org_id, doc_type, doc_no, doc_date, due_date,
      contact_id, contact_person_id, reference,
      currency, exchange_rate, payment_term_id,
      discount_percent, discount_amount, shipping_amount, rounding_method,
      branch_id,
      requires_self_billed, notes, custom_fields, status)
    values (
      r.org_id, 'bill',
      app.next_document_number_internal(r.org_id, 'bill'),
      p_on, p_on + r.payment_terms_days,
      r.contact_id, (v_header ->> 'contact_person_id')::uuid,
      v_header ->> 'reference',
      v_currency, v_rate, (v_header ->> 'payment_term_id')::uuid,
      coalesce((v_header ->> 'discount_percent')::numeric, 0),
      coalesce((v_header ->> 'discount_amount')::numeric, 0),
      coalesce((v_header ->> 'shipping_amount')::numeric, 0),
      -- 0706. Plain text and no `coalesce`: null is a value here and
      -- means the company's own setting, which is exactly what a
      -- schedule snapshotted before 0706 has and should keep.
      v_header ->> 'rounding_method',
      (v_header ->> 'branch_id')::uuid,
      coalesce((v_header ->> 'requires_self_billed')::boolean, false),
      v_header ->> 'notes',
      coalesce(v_header -> 'custom_fields', '{}'::jsonb), 'draft')
    returning id into v_doc;

    for v_line in select * from jsonb_array_elements(r.template -> 'lines')
    loop
      v_no := v_no + 1;
      -- The columns dropped from the snapshot have to come back with
      -- values: `jsonb_populate_record` leaves a missing key null, and
      -- this insert names every column, so a null reaches a NOT NULL.
      insert into public.purchase_document_lines
      select (jsonb_populate_record(
                null::public.purchase_document_lines,
                v_line || jsonb_build_object(
                  'id', gen_random_uuid(),
                  'org_id', r.org_id,
                  'document_id', v_doc,
                  'line_no', v_no,
                  'quantity_fulfilled', 0,
                  'quantity_invoiced', 0,
                  'cost_amount', 0,
                  -- 0933: a template snapshotted before 0933 may still
                  -- carry these; a schedule's document stands alone.
                  'source_line_id', null,
                  'forecast_line_id', null,
                  'credits_line_id', null,
                  'quantity_billed', 0,
                  'quantity_received', 0,
                  'created_at', now(),
                  'updated_at', now()))).*;
    end loop;
  end if;

  if r.auto_post then
    if r.kind = 'sales' then
      perform app.post_sales_document_internal(v_doc);
    else
      perform app.post_purchase_document_internal(v_doc);
    end if;
  end if;

  -- Only a posted invoice is worth sending: a draft has no number the
  -- customer can pay against and may still be changed.
  if r.auto_email and r.kind = 'sales' and r.auto_post then
    perform app.queue_document_email(
      v_doc, 'document_new', 'recurring:' || v_doc::text);
  end if;

  return v_doc;
end; $function$;
