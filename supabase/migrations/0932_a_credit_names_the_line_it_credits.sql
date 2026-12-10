-- =====================================================================
-- iAkauntan :: 0932 a credit names the line it credits
--
-- `invoice_credit_remaining` and `bill_credit_remaining` say how much
-- of each line is still to credit, and `credit_sales_invoice` and
-- `credit_purchase_bill` refuse past it. They counted a note's lines
-- against the invoice's by item and description, not by line, and they
-- counted only a note whose status was `posted`.
--
-- Measured on 10 December 2026, locally, as the owner with the role
-- `authenticated`:
--
--   * an invoice with two lines of the same item and description, RM100
--     and RM500. The RM500 line credited, the RM100 line was refused --
--     "Only 0.0000 of Khidmat is left uncredited" -- and crediting
--     what was left found nothing: RM500 of RM600 could ever come back.
--     A bill the same;
--   * an invoice of two at RM100; one credited, and the note allocated
--     to the invoice, which moves it from `posted` to `completed`. It
--     was then counted as nothing: the invoice had two still to credit,
--     and crediting what was left credited RM200 more -- RM300 back on
--     an invoice of RM200.
--
-- `source_line_id` could not carry the link: progress counts every
-- line that names another there as that line taken forward, so a
-- credit would have marked the invoice fulfilled.
--
-- Production on 10 December: no credit note at all.
--
-- Answered "link each credit to its line" and "count every posted
-- state":
--
--   * each document line may name, in `credits_line_id`, the line it
--     credits -- of its own company, and, for every writer, only a line
--     of the invoice or bill its note credits;
--   * the two crediting functions write it;
--   * the two counting functions count a note once it has reached the
--     ledger -- posted, part-allocated or allocated in full -- and not
--     once it is removed; a line that names a line counts against that
--     one, and a line that names none, made some other way, is matched
--     by its item and description as before.
--
-- The four functions are restated from `pg_get_functiondef` with only
-- the lines marked 0932 changed, and so is `app.refuse_posted_document_change`,
-- whose list of a line's columns frozen once posted takes the link:
-- `posted_document_is_frozen.sql` refused the column until it was named.
-- =====================================================================

alter table public.sales_document_lines add column credits_line_id uuid;
alter table public.sales_document_lines
  add constraint sales_document_lines_credits_line_same_org
  foreign key (org_id, credits_line_id)
  references public.sales_document_lines (org_id, id)
  on delete set null (credits_line_id);
create index sales_document_lines_credits_line_idx
  on public.sales_document_lines (credits_line_id) where credits_line_id is not null;
comment on column public.sales_document_lines.credits_line_id is
  'On a credit note''s line, the line of the invoice it credits: what is '
  'left to credit on that line is counted from it. 0932.';

alter table public.purchase_document_lines add column credits_line_id uuid;
alter table public.purchase_document_lines
  add constraint purchase_document_lines_credits_line_same_org
  foreign key (org_id, credits_line_id)
  references public.purchase_document_lines (org_id, id)
  on delete set null (credits_line_id);
create index purchase_document_lines_credits_line_idx
  on public.purchase_document_lines (credits_line_id) where credits_line_id is not null;
comment on column public.purchase_document_lines.credits_line_id is
  'On a purchase credit note''s line, the line of the bill it credits: '
  'what is left to credit on that line is counted from it. 0932.';

-- ---------------------------------------------------------------------
-- A credit names only a line of what it credits
-- ---------------------------------------------------------------------
create or replace function app.a_credit_names_a_line_of_what_it_credits()
returns trigger
language plpgsql
security definer
set search_path = public, app, pg_temp
as $$
declare
  v_doc_no    text;
  v_doc_type  text;
  v_original  uuid;
  v_orig_no   text;
  v_line_doc  uuid;
  v_line_no   text;
begin
  -- SECURITY DEFINER because it reads the documents, and a writer who
  -- may not read one must not be waved through by reading nothing.
  if new.credits_line_id is null then
    return new;
  end if;
  if tg_op = 'UPDATE'
     and new.credits_line_id is not distinct from old.credits_line_id
     and new.document_id is not distinct from old.document_id then
    return new;
  end if;

  if tg_table_name = 'sales_document_lines' then
    select d.doc_no, d.doc_type::text, d.original_invoice_id, o.doc_no
      into v_doc_no, v_doc_type, v_original, v_orig_no
      from public.sales_documents d
      left join public.sales_documents o on o.id = d.original_invoice_id
     where d.id = new.document_id;
    select l.document_id, sd.doc_no into v_line_doc, v_line_no
      from public.sales_document_lines l
      join public.sales_documents sd on sd.id = l.document_id
     where l.id = new.credits_line_id and l.org_id = new.org_id;
    if v_doc_type is distinct from 'credit_note' then
      v_original := null;
      v_orig_no  := null;
    end if;
  else
    select d.doc_no, d.doc_type::text, d.original_bill_id, o.doc_no
      into v_doc_no, v_doc_type, v_original, v_orig_no
      from public.purchase_documents d
      left join public.purchase_documents o on o.id = d.original_bill_id
     where d.id = new.document_id;
    select l.document_id, pd.doc_no into v_line_doc, v_line_no
      from public.purchase_document_lines l
      join public.purchase_documents pd on pd.id = l.document_id
     where l.id = new.credits_line_id and l.org_id = new.org_id;
    if v_doc_type is distinct from 'purchase_credit_note' then
      v_original := null;
      v_orig_no  := null;
    end if;
  end if;

  -- Another company's line is the tenant key's to refuse, and is
  -- described to nobody.
  if v_line_doc is null then
    return new;
  end if;

  if v_original is null or v_line_doc is distinct from v_original then
    raise exception
      'A line of % may name only a line of the % it credits%, and this one '
      'named a line of %. What is left to credit on an invoice or a bill '
      'is counted from these links.',
      v_doc_no,
      case when tg_table_name = 'sales_document_lines' then 'invoice' else 'bill' end,
      coalesce(' (' || v_orig_no || ')', ' -- and it credits none'),
      v_line_no
      using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function app.a_credit_names_a_line_of_what_it_credits() from public, anon, authenticated;

comment on function app.a_credit_names_a_line_of_what_it_credits() is
  'Refuses, for every writer, a document line whose credits_line_id '
  'names anything but a line of the invoice or bill its credit note '
  'credits. 0932.';

create trigger a_credit_names_a_line_of_what_it_credits
  before insert or update of credits_line_id, document_id on public.sales_document_lines
  for each row execute function app.a_credit_names_a_line_of_what_it_credits();

create trigger a_credit_names_a_line_of_what_it_credits
  before insert or update of credits_line_id, document_id on public.purchase_document_lines
  for each row execute function app.a_credit_names_a_line_of_what_it_credits();

-- invoice_credit_remaining
CREATE OR REPLACE FUNCTION public.invoice_credit_remaining(p_invoice uuid)
 RETURNS TABLE(line_id uuid, line_no integer, item_id uuid, description text, uom_code text, unit_price numeric, invoiced numeric, credited numeric, remaining numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare v_org uuid;
begin
  select d.org_id into v_org from public.sales_documents d
   where d.id = p_invoice and d.doc_type = 'invoice';
  if v_org is null then
    raise exception 'No such invoice.' using errcode = 'P0002';
  end if;
  if not app.is_staff_member(v_org) then
    raise exception 'not permitted to read this organization'
      using errcode = '42501';
  end if;

  return query
  -- 0932: a note counts once it has reached the ledger, allocated or
  -- not -- allocating one moves it on from `posted` -- and its line
  -- counts against the line it names. A line that names none, made
  -- some other way, is matched by its item and description as before.
  with notes as (
    select c.id
      from public.sales_documents c
     where c.original_invoice_id = p_invoice
       and c.doc_type = 'credit_note'
       and c.status in ('posted', 'partial', 'completed')   -- 0932
       and c.deleted_at is null                             -- 0932
  ), linked as (                                           -- 0932
    select cl.credits_line_id as line_id, sum(cl.quantity) as qty
      from public.sales_document_lines cl
     where cl.document_id in (select n.id from notes n)
       and cl.line_type = 'item'
       and cl.credits_line_id is not null
     group by cl.credits_line_id
  ), credited as (
    select cl.item_id, cl.description, sum(cl.quantity) as qty
      from public.sales_document_lines cl
     where cl.document_id in (select n.id from notes n)
       and cl.line_type = 'item'
       and cl.credits_line_id is null                       -- 0932
     group by cl.item_id, cl.description
  )
  select l.id, l.line_no, l.item_id, l.description, l.uom_code, l.unit_price,
         l.quantity,
         coalesce(k.qty, 0) + coalesce(c.qty, 0),                -- 0932
         greatest(l.quantity - coalesce(k.qty, 0) - coalesce(c.qty, 0), 0)
    from public.sales_document_lines l
    left join linked k on k.line_id = l.id                       -- 0932
    left join credited c
      on c.item_id is not distinct from l.item_id
     and c.description = l.description
   where l.document_id = p_invoice
     and l.line_type = 'item'
   order by l.line_no;
end;
$function$;

-- bill_credit_remaining
CREATE OR REPLACE FUNCTION public.bill_credit_remaining(p_bill uuid)
 RETURNS TABLE(line_id uuid, line_no integer, item_id uuid, description text, uom_code text, unit_price numeric, billed numeric, credited numeric, remaining numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare v_org uuid;
begin
  select d.org_id into v_org from public.purchase_documents d
   where d.id = p_bill and d.doc_type = 'bill';
  if v_org is null then
    raise exception 'No such bill.' using errcode = 'P0002';
  end if;
  if not app.is_staff_member(v_org) then
    raise exception 'not permitted to read this organization'
      using errcode = '42501';
  end if;

  return query
  -- 0932: a note counts once it has reached the ledger, allocated or
  -- not -- allocating one moves it on from `posted` -- and its line
  -- counts against the line it names. A line that names none, made
  -- some other way, is matched by its item and description as before.
  with notes as (
    select c.id
      from public.purchase_documents c
     where c.original_bill_id = p_bill
       and c.doc_type = 'purchase_credit_note'
       and c.status in ('posted', 'partial', 'completed')   -- 0932
       and c.deleted_at is null                             -- 0932
  ), linked as (                                           -- 0932
    select cl.credits_line_id as line_id, sum(cl.quantity) as qty
      from public.purchase_document_lines cl
     where cl.document_id in (select n.id from notes n)
       and cl.line_type = 'item'
       and cl.credits_line_id is not null
     group by cl.credits_line_id
  ), credited as (
    select cl.item_id, cl.description, sum(cl.quantity) as qty
      from public.purchase_document_lines cl
     where cl.document_id in (select n.id from notes n)
       and cl.line_type = 'item'
       and cl.credits_line_id is null                       -- 0932
     group by cl.item_id, cl.description
  )
  select l.id, l.line_no, l.item_id, l.description, l.uom_code, l.unit_price,
         l.quantity,
         coalesce(k.qty, 0) + coalesce(c.qty, 0),                -- 0932
         greatest(l.quantity - coalesce(k.qty, 0) - coalesce(c.qty, 0), 0)
    from public.purchase_document_lines l
    left join linked k on k.line_id = l.id                       -- 0932
    left join credited c
      on c.item_id is not distinct from l.item_id
     and c.description = l.description
   where l.document_id = p_bill
     and l.line_type = 'item'
   order by l.line_no;
end;
$function$;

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

-- app.refuse_posted_document_change
CREATE OR REPLACE FUNCTION app.refuse_posted_document_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  -- The figures and identifiers the journal was built from. Same list
  -- for both tables; a column absent from one is skipped rather than
  -- assumed.
  c_frozen constant text[] := array[
    'id', 'org_id', 'doc_type', 'doc_no', 'doc_date',
    'currency', 'exchange_rate', 'subtotal', 'discount_amount',
    'discount_percent', 'tax_amount', 'shipping_amount',
    'rounding_amount', 'total_amount', 'base_total_amount',
    'branch_id', 'matter_id', 'posted_at', 'posted_by', 'gl_entry_id',
    'service_charge_amount',
    -- 0418. Frozen for the reason the amount above is: these two are
    -- what the SST-02 return declares, and a figure that can be edited
    -- after posting is a return that stops agreeing with the ledger.
    'service_charge_tax', 'service_charge_tax_code_id',
    -- 0706. `rounding_method` decides `rounding_amount` and
    -- `total_amount`, both already on this list, and the journal
    -- carries the rounding line the two of them produce. A method
    -- changed after posting is a document that stops agreeing with
    -- its own entry.
    'rounding_method'];
  -- The same question asked of the line: which of its columns did the
  -- journal read? Everything else on a line goes on moving, and some of
  -- it has to -- `app.refresh_sales_progress` and
  -- `app.refresh_purchase_progress` write the four progress counters on
  -- the lines of a posted document every time something is transferred
  -- from or received against it, and `source_line_id` is the link they
  -- follow.
  c_line_frozen constant text[] := array[
    'id', 'org_id', 'document_id', 'line_no', 'line_type', 'item_id',
    'description', 'quantity', 'base_quantity', 'uom_code', 'unit_price',
    'discount_amount', 'discount_percent', 'tax_code_id', 'tax_rate',
    'is_tax_inclusive', 'line_subtotal', 'tax_amount', 'line_total',
    'account_id', 'warehouse_id', 'cost_amount',
    'service_start', 'service_end', 'project_code', 'department_code',
    'matter_id',
    -- 0932: on a credit note's line, the line it credits. What is left
    -- to credit is counted from it, so it does not move once posted.
    'credits_line_id'];
  v_is_line boolean := tg_table_name like '%_lines';
  v_entry   uuid;
  v_no      text;
  v_org     uuid;
  v_old     jsonb := case when tg_op = 'INSERT' then null else to_jsonb(old) end;
  v_new     jsonb := case when tg_op = 'DELETE' then null else to_jsonb(new) end;
  v_col     text;
begin
  if v_is_line then
    select d.gl_entry_id, d.doc_no, d.org_id into v_entry, v_no, v_org
      from public.sales_documents d
     where tg_table_name = 'sales_document_lines'
       and d.id = coalesce((v_new ->> 'document_id')::uuid,
                           (v_old ->> 'document_id')::uuid);
    if v_no is null then
      select d.gl_entry_id, d.doc_no, d.org_id into v_entry, v_no, v_org
        from public.purchase_documents d
       where tg_table_name = 'purchase_document_lines'
         and d.id = coalesce((v_new ->> 'document_id')::uuid,
                             (v_old ->> 'document_id')::uuid);
    end if;
  else
    v_entry := (coalesce(v_old, v_new) ->> 'gl_entry_id')::uuid;
    v_no    := coalesce(v_old, v_new) ->> 'doc_no';
    v_org   := nullif(coalesce(v_old, v_new) ->> 'org_id', '')::uuid;
  end if;

  -- Not posted: this is an ordinary document and none of this applies.
  -- A line whose document has already gone is in the same position.
  if v_entry is null then
    return coalesce(new, old);
  end if;

  -- The company is already gone and these rows are cascading away
  -- behind it. `app.write_audit_log` makes the same check for the same
  -- reason, and only on a delete: an insert or an update cannot name an
  -- organization that does not exist, because the row's own foreign key
  -- has already said so.
  if tg_op = 'DELETE'
     and v_org is not null
     and not exists (select 1 from public.organizations o where o.id = v_org)
  then
    return old;
  end if;

  if tg_op = 'DELETE' then
    raise exception
      '% is posted: its journal is in the ledger, which `0238` made '
      'append-only, and deleting it would leave that journal with '
      'nothing to explain it. Void the document instead, which reverses '
      'the journal, or raise a credit note against it.', v_no
      using errcode = '42501';
  end if;

  if tg_op = 'INSERT' then
    raise exception
      'A line cannot be added to %, which is posted. Its journal was '
      'built from the lines it had. Raise a credit note or a further '
      'document instead.', v_no
      using errcode = '42501';
  end if;

  if v_is_line then
    foreach v_col in array c_line_frozen loop
      if (v_new ? v_col)
         and (v_new -> v_col) is distinct from (v_old -> v_col) then
        raise exception
          'Line % of % cannot be changed: % is posted and its journal '
          'was built from this line''s % (% -> %). Void the document or '
          'raise a credit note.',
          coalesce(v_new ->> 'line_no', '?'), v_no, v_no, v_col,
          coalesce(v_old ->> v_col, 'null'), coalesce(v_new ->> v_col, 'null')
          using errcode = '42501';
      end if;
    end loop;
    return new;
  end if;

  foreach v_col in array c_frozen loop
    if (v_new ? v_col)
       and (v_new -> v_col) is distinct from (v_old -> v_col) then
      -- `gl_entry_id` is worth its own sentence: clearing it is not a
      -- disagreement with the ledger, it is a second posting waiting to
      -- happen. `post_sales_document_internal` refuses to post twice by
      -- reading this column and nothing else.
      if v_col = 'gl_entry_id' then
        raise exception
          '% is already posted as journal %. Clearing the link would '
          'let it be posted a second time, and the company would carry '
          'the sale twice. Void the document, which reverses the '
          'journal through `reverse_gl_entry`.',
          v_no, (v_old ->> 'gl_entry_id')
          using errcode = '42501';
      end if;
      raise exception
        '% is posted and % is one of the figures its journal was built '
        'from (% -> %). The ledger is append-only, so this would leave '
        'the document and the accounts disagreeing with no way to '
        'reconcile them. Void the document or raise a credit note.',
        v_no, v_col,
        coalesce(v_old ->> v_col, 'null'), coalesce(v_new ->> v_col, 'null')
        using errcode = '42501';
    end if;
  end loop;

  return new;
end $function$;
