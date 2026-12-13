-- =====================================================================
-- iAkauntan :: 0938 a voided credit note gives back the months it
-- cancelled
--
-- A credit note against an invoice whose revenue is earned month by
-- month cancels its share of the months to come
-- (`app.cancel_revenue_schedule`, `0310`): it moves that share out of
-- deferred revenue (2127) and into revenue, in a journal of its own,
-- and marks each month. Voiding the note reversed the note's own
-- journal and nothing else: the cancellation stood, the months stayed
-- cancelled, and the share sat in revenue.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: RM1200 of a year's service from today, credited in
-- full, the note voided. Revenue RM1200 at once and every month still
-- cancelled. The invoice voided after it (`0937`): 2127 at a RM1200
-- debit and revenue RM1200.
--
-- Production on 13 December: no schedule and no credit note.
--
-- Answered "undo the cancellation". A month keeps only a running
-- `cancelled_amount` and the last note in `cancelled_by_id`, so with
-- two notes against one invoice nothing said how much each had taken.
-- `public.revenue_schedule_cancellations` now says: one row for each
-- note and month, written by `app.cancel_revenue_schedule` (restated
-- with only the lines marked 0938 added) and by a void's own
-- cancellation of the months to come. Read by members as the months
-- are; written only by those definers. What is already cancelled is
-- recorded once here, against the note the month names -- exact for
-- any month one note cancelled, which is every month there is today.
--
-- `void_sales_document` is restated from what `0937` left, with only
-- the lines marked 0938 added: voiding a credit note reverses its
-- cancellation journal, gives each month back what this note took,
-- releases at once the note's share of any month recognised since, and
-- names in `cancelled_by_id` the note that still holds a share, if any.
-- =====================================================================

alter table public.revenue_schedule_periods
  add constraint revenue_schedule_periods_org_id_id_key unique (org_id, id);

create table public.revenue_schedule_cancellations (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references public.organizations (id) on delete cascade,
  period_id       uuid not null,
  cancelled_by_id uuid not null,
  amount          numeric(18, 2) not null check (amount > 0),
  undone_at       timestamptz,
  created_at      timestamptz not null default now(),
  constraint revenue_schedule_cancellations_period_same_org
    foreign key (org_id, period_id)
    references public.revenue_schedule_periods (org_id, id) on delete cascade,
  constraint revenue_schedule_cancellations_by_same_org
    foreign key (org_id, cancelled_by_id)
    references public.sales_documents (org_id, id)
);

create index revenue_schedule_cancellations_by_idx
  on public.revenue_schedule_cancellations (org_id, cancelled_by_id)
  where undone_at is null;
create index revenue_schedule_cancellations_period_idx
  on public.revenue_schedule_cancellations (period_id);

comment on table public.revenue_schedule_cancellations is
  'Which document cancelled how much of which month of a revenue '
  'schedule: a credit note its share, a void the months to come. '
  '`undone_at` is set when a voided credit note gives its share back. '
  'The month''s `cancelled_amount` is the sum of the rows not undone.';

alter table public.revenue_schedule_cancellations enable row level security;

create policy revenue_schedule_cancellations_read
  on public.revenue_schedule_cancellations
  for select to authenticated using (app.is_org_member(org_id));
create policy staff_records_select
  on public.revenue_schedule_cancellations
  as restrictive for select to authenticated
  using (not app.is_self_service_only(org_id));

revoke all on public.revenue_schedule_cancellations from anon, authenticated;
grant select on public.revenue_schedule_cancellations to authenticated;

-- What is already cancelled, once, against the note each month names.
insert into public.revenue_schedule_cancellations
  (org_id, period_id, cancelled_by_id, amount, created_at)
select p.org_id, p.id, p.cancelled_by_id, p.cancelled_amount, p.created_at
  from public.revenue_schedule_periods p
 where p.cancelled_amount > 0
   and p.cancelled_by_id is not null;

-- Into the live feed, as every table with an org_id is
-- (`live_change_feed.sql`).
create trigger live_change_insert after insert on public.revenue_schedule_cancellations
  referencing new table as new_rows
  for each statement execute function app.note_live_change();
create trigger live_change_update after update on public.revenue_schedule_cancellations
  referencing old table as old_rows new table as new_rows
  for each statement execute function app.note_live_change();
create trigger live_change_delete after delete on public.revenue_schedule_cancellations
  referencing old table as old_rows
  for each statement execute function app.note_live_change();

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
  v_ratio := least(coalesce(v_cn.subtotal, 0) / v_inv.subtotal, 1);
  if v_ratio <= 0 then
    return 0;
  end if;

  for v_row in
    select id, revenue_account_id, amount - cancelled_amount as remaining
      from public.revenue_schedule_periods
     where document_id = v_inv.id
       and gl_entry_id is null
       and amount > cancelled_amount
     order by period_end
  loop
    v_take := round(v_row.remaining * v_ratio, 2);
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
      perform public.reverse_gl_entry(v_e.id, greatest(app.today(), v_e.entry_date));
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
