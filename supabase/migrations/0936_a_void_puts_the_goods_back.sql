-- =====================================================================
-- iAkauntan :: 0936 a void puts the goods back
--
-- `void_sales_document` reverses an invoice's journal: revenue,
-- receivable, and the cost of sales, which puts the goods' cost back on
-- 1310. It did not put the goods back. The movement the invoice made
-- stayed, so the shelf said they had gone and 1310 said they had not.
-- And a bundle's components are costed in a journal of their own
-- (`app.move_document_bundles`), which the reversal never reached: their
-- cost stayed in 5200 and the components stayed off the shelf.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: ten bought at RM25, three sold on an invoice, the
-- invoice voided. 1310 went back to RM250; the shelf stayed at seven,
-- RM175.
--
-- Production on 13 December: 41 movements made by sales documents, 23
-- items tracked, and no sales document voided.
--
-- Answered "void puts stock back". The function is restated from
-- `pg_get_functiondef` of what `0934` left, with only the lines marked
-- 0936 added. After the document's own journal is reversed, so is
-- every other journal its movements were posted under; then each
-- movement it made -- the invoice's own, a bundle's components -- is
-- undone by its opposite: the same quantity at the same unit cost,
-- dated with the reversal and tied to it, on the same line, so a batch
-- or serial comes back as the one that went. A credit note voided takes
-- out again what it put back.
--
-- A batch-tracked part of a bundle has its batches picked for it on
-- the way out (`app.materialise_movement_lots`), and nothing named them
-- on the way back: the void would have been refused, "every unit has
-- to be named". The materialiser is restated too, with only the lines
-- marked 0936 changed: a bundle's part coming back goes to the batches
-- its sale took, as an ingredient off a POS credit note already does.
--
-- A second void of the same document is refused already, by
-- `reverse_gl_entry` ("has already been reversed"), before this runs.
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

CREATE OR REPLACE FUNCTION app.materialise_movement_lots()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_track text;
  v_code  text;
  v_sign  numeric := sign(new.quantity);
  v_found integer := 0;
  r       record;
  v_lot   uuid;
  v_ref   text;
  v_exp   date;
  v_n     integer;
begin
  select i.tracking, i.code into v_track, v_code
    from public.items i where i.id = new.item_id;

  if v_track is null or v_track = 'none' then
    return null;
  end if;

  -- 0152's arm, kept. An opening balance has no document line to read
  -- lots from, so `import_opening_stock` writes them itself and this
  -- stands aside.
  if new.source_table = 'opening_stock' then
    return null;
  end if;

  for r in
    select d.lot_ref, d.quantity, d.expiry_date, d.manufactured_on,
           d.supplier_lot_ref
      from public.document_line_lots d
     where new.source_line_id is not null
       and ((new.source_table = 'sales_documents'    and d.sales_line_id = new.source_line_id)
         or (new.source_table = 'purchase_documents' and d.purchase_line_id = new.source_line_id)
         or (new.source_table = 'stock_adjustments'  and d.adjustment_line_id = new.source_line_id))
  loop
    insert into public.stock_lots
      (org_id, item_id, lot_ref, kind, expiry_date, manufactured_on,
       supplier_lot_ref)
    values (new.org_id, new.item_id, r.lot_ref, v_track,
            r.expiry_date, r.manufactured_on, r.supplier_lot_ref)
    on conflict (org_id, item_id, lot_ref) do update
      set expiry_date      = coalesce(excluded.expiry_date, stock_lots.expiry_date),
          manufactured_on  = coalesce(excluded.manufactured_on,
                                      stock_lots.manufactured_on),
          supplier_lot_ref = coalesce(excluded.supplier_lot_ref,
                                      stock_lots.supplier_lot_ref),
          updated_at       = now()
    returning id into v_lot;

    insert into public.stock_movement_lots
      (org_id, movement_id, lot_id, quantity)
    values (new.org_id, new.id, v_lot, r.quantity * v_sign);

    v_found := v_found + 1;
  end loop;

  if v_found > 0 then
    return null;
  end if;

  -- ------------------------------------------------------------------
  -- A transfer arriving: the same batches its own van carried
  -- ------------------------------------------------------------------
  if new.source_table = 'stock_transfers' and new.quantity > 0
     and new.source_line_id is not null then
    declare v_left numeric := new.quantity;
    begin
      for r in
        select sml.lot_id, -sml.quantity as quantity
          from public.stock_movement_lots sml
          join public.stock_movements m on m.id = sml.movement_id
          join public.stock_lots l on l.id = sml.lot_id
         where m.source_table = 'stock_transfers'
           and m.source_line_id = new.source_line_id
           and m.quantity < 0
         order by l.expiry_date asc nulls last, l.lot_ref
      loop
        exit when v_left <= 0;
        insert into public.stock_movement_lots
          (org_id, movement_id, lot_id, quantity)
        values (new.org_id, new.id, r.lot_id, least(r.quantity, v_left));
        v_left  := v_left - least(r.quantity, v_left);
        v_found := v_found + 1;
      end loop;
    end;
    if v_found > 0 then
      return null;
    end if;
  end if;

  -- ------------------------------------------------------------------
  -- A conversion's output: the chicken it came off
  -- ------------------------------------------------------------------
  if new.source_table = 'item_conversions' and new.quantity > 0 then
    select count(distinct sml.lot_id),
           min(l.lot_ref), min(l.expiry_date)
      into v_n, v_ref, v_exp
      from public.stock_movement_lots sml
      join public.stock_lots l on l.id = sml.lot_id
      join public.stock_movements m on m.id = sml.movement_id
     where m.source_table = 'item_conversions'
       and m.source_line_id is not distinct from new.source_line_id
       and m.quantity < 0;

    if coalesce(v_n, 0) <> 1 then
      v_ref := 'CONV-' || to_char(new.movement_date, 'YYYYMMDD') || '-'
                       || left(replace(new.source_id::text, '-', ''), 6);
    end if;

    insert into public.stock_lots
      (org_id, item_id, lot_ref, kind, expiry_date)
    values (new.org_id, new.item_id, v_ref, v_track, v_exp)
    on conflict (org_id, item_id, lot_ref) do update
      set expiry_date = coalesce(excluded.expiry_date, stock_lots.expiry_date),
          updated_at  = now()
    returning id into v_lot;

    insert into public.stock_movement_lots
      (org_id, movement_id, lot_id, quantity)
    values (new.org_id, new.id, v_lot, new.quantity);
    return null;
  end if;

  -- ------------------------------------------------------------------
  -- An ingredient coming back off a credit note
  -- ------------------------------------------------------------------
  --
  -- To the batches this sale took, in the reverse of the order they
  -- were taken in. The last thing out of the pot is the first thing
  -- back into it, and a batch that was emptied and closed should not be
  -- reopened ahead of one that is still open.
  --
  -- 0533: the tie-break used to be `sml.lot_id`, a random uuid, and
  -- `m.created_at` ties whenever one sale line spans two batches --
  -- which is the ordinary case, since that is what happens when a batch
  -- runs out mid-line. So which batch a credit note went back to was
  -- decided by `gen_random_uuid()`.
  --
  -- The order below is exactly the reverse of `app.pick_lots_fefo`'s
  -- `expiry_date asc nulls last, lot_ref`, so what goes back is what the
  -- pick reached last.
  -- 0936. And a bundle's part coming back when its invoice is voided,
  -- the same way: to the batches its sale took. A credit note's bundle
  -- parts took nothing under the note's own id, so they find nothing
  -- here and fall through, as before.
  if new.source_table in ('pos_sales', 'sales_bundles') and new.quantity > 0 then
    declare v_back numeric := new.quantity;
    begin
      for r in
        select sml.lot_id, -sml.quantity as quantity
          from public.stock_movement_lots sml
          join public.stock_movements m on m.id = sml.movement_id
          join public.stock_lots l on l.id = sml.lot_id
         where m.source_table = new.source_table  -- 0936
           and m.source_id = new.source_id
           and m.item_id = new.item_id
           and m.quantity < 0
         order by m.created_at desc,
                  l.expiry_date desc nulls first, l.lot_ref desc
      loop
        exit when v_back <= 0;
        insert into public.stock_movement_lots
          (org_id, movement_id, lot_id, quantity)
        values (new.org_id, new.id, r.lot_id, least(r.quantity, v_back))
        on conflict (movement_id, lot_id) do update
          set quantity = public.stock_movement_lots.quantity
                         + excluded.quantity;
        v_back  := v_back - least(r.quantity, v_back);
        v_found := v_found + 1;
      end loop;
    end;
    if v_found > 0 then
      return null;
    end if;
  end if;

  -- ------------------------------------------------------------------
  -- Anything going out with nobody to ask: earliest expiry first
  -- ------------------------------------------------------------------
  --
  -- The source is deliberately not `sales_documents`: a bundle's
  -- components are not the invoice line, so the first loop above finds
  -- no `document_line_lots` for them and falls through -- and putting
  -- `sales_documents` here would quietly start picking batches for
  -- every ordinary invoice line that somebody forgot to name lots on,
  -- which the invariant currently refuses on purpose.
  if new.quantity < 0
     and new.source_table in ('stock_transfers', 'item_conversions',
                              'pos_sales', 'sales_bundles')
  then
    for r in
      select p.lot_id, p.take
        from app.pick_lots_fefo(new.item_id, new.warehouse_id, new.quantity) p
    loop
      insert into public.stock_movement_lots
        (org_id, movement_id, lot_id, quantity)
      values (new.org_id, new.id, r.lot_id, -r.take);
      v_found := v_found + 1;
    end loop;
    if v_found > 0 then
      return null;
    end if;
  end if;

  raise exception
    'Item % is tracked by %, so every unit has to be named before this '
    'can be posted. Nothing was recorded against this line.',
    v_code, v_track using errcode = '23514';
end;
$function$;
