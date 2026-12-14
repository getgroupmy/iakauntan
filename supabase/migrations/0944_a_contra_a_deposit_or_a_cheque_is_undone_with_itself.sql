-- =====================================================================
-- iAkauntan :: 0944 a contra, a deposit or a cheque is undone with
-- itself
--
-- `0943` refused, from the journal screen, the reversal of a journal an
-- invoice, bill, credit or debit note, receipt or payment posted. Three
-- more set money against documents and have their own undo: a contra
-- (`void_contra`), a deposit (`void_deposit`), a post-dated cheque
-- (`cancel_pdc`). Their journals could still be reversed by hand.
--
-- Measured on 14 December 2026, locally, as an accountant with the role
-- `authenticated`: a contra setting a bill off against RM200 of an
-- invoice, its journal reversed through `reverse_gl_entry` -- allowed;
-- the invoice still RM200 paid, the contra still posted with both its
-- allocations, the ledger having undone it.
--
-- Production on 14 December: none reversed by hand.
--
-- Answered "same refusal for all three". `public.reverse_gl_entry` is
-- restated from what `0943` left, with only the lines marked 0944
-- added: a journal a contra, a deposit or a post-dated cheque posted
-- is refused, naming it and its undo. `void_contra`, `void_deposit` and
-- `cancel_pdc` are restated from `pg_get_functiondef` with only their
-- one reversal, marked 0944, going through `app.reverse_gl_entry_internal`.
-- =====================================================================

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
  -- 0944. Nor one a contra, a deposit or a post-dated cheque posted:
  -- each sets money against documents, and has its own undo.
  elsif v_entry.source_table = 'contra_notes' then
    select c.contra_no into v_no from public.contra_notes c
     where c.id = v_entry.source_id and c.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by contra %, and reversing it here would '
      'leave what it set off showing set off. Void contra % instead.',
      v_entry.entry_no, coalesce(v_no, '?'), coalesce(v_no, '?')
      using errcode = '23514';
  elsif v_entry.source_table = 'deposit_notes' then
    select n.deposit_no into v_no from public.deposit_notes n
     where n.id = v_entry.source_id and n.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by deposit %, and reversing it here would '
      'leave the deposit as it was. Undo it with the deposit.',
      v_entry.entry_no, coalesce(v_no, '?')
      using errcode = '23514';
  elsif v_entry.source_table = 'post_dated_cheques' then
    select c.pdc_no into v_no from public.post_dated_cheques c
     where c.id = v_entry.source_id and c.org_id = v_entry.org_id;
    raise exception
      'Journal % was posted by post-dated cheque %, and reversing it '
      'here would leave the cheque as it was. Cancel cheque % instead.',
      v_entry.entry_no, coalesce(v_no, '?'), coalesce(v_no, '?')
      using errcode = '23514';
  end if;

  return app.reverse_gl_entry_internal(p_entry_id, p_date);
end;
$function$;

CREATE OR REPLACE FUNCTION public.void_contra(p_id uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_note public.contra_notes;
  v_rev  uuid;
begin
  select * into v_note from public.contra_notes where id = p_id;
  if v_note.id is null then
    raise exception 'No such contra.' using errcode = 'P0002';
  end if;
  if not app.can_write_module(v_note.org_id, 'sales')
     or not app.can_write_module(v_note.org_id, 'purchases') then
    raise exception 'not permitted to write for this organization'
      using errcode = '42501';
  end if;
  if v_note.status = 'void' then
    raise exception 'That contra is already void.' using errcode = '23514';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Say why. A contra reversed without a reason is a '
      'question somebody asks later and nobody can answer.'
      using errcode = '23514';
  end if;

  delete from public.payment_allocations where contra_id = p_id;

  if v_note.gl_entry_id is not null then
    v_rev := app.reverse_gl_entry_internal(v_note.gl_entry_id,  -- 0944
      -- 0888: today, or the day it was posted if that is still to come.
      greatest(app.today(), (select e.entry_date from public.gl_entries e
                              where e.id = v_note.gl_entry_id)));
  end if;

  update public.contra_notes
     set status = 'void', void_entry_id = v_rev, void_reason = trim(p_reason),
         voided_at = now(), voided_by = auth.uid()
   where id = p_id;
  return v_rev;
end;
$function$;

CREATE OR REPLACE FUNCTION public.void_deposit(p_id uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_note public.deposit_notes;
  v_rev  uuid;
begin
  select * into v_note from public.deposit_notes where id = p_id;
  if v_note.id is null then
    raise exception 'No such deposit.' using errcode = 'P0002';
  end if;
  if not app.can_write_module(v_note.org_id,
        case when v_note.kind = 'customer' then 'sales' else 'purchases' end) then
    raise exception 'not permitted to write for this organization'
      using errcode = '42501';
  end if;
  if v_note.status = 'void' then
    raise exception 'That deposit is already void.' using errcode = '23514';
  end if;
  if v_note.balance_amount <> v_note.amount then
    raise exception
      'Deposit % has already been used: % applied, % given back, % kept. '
      'Undo those first.',
      v_note.deposit_no, v_note.applied_amount, v_note.refunded_amount,
      v_note.forfeited_amount using errcode = '23514';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Say why.' using errcode = '23514';
  end if;

  if v_note.gl_entry_id is not null then
    v_rev := app.reverse_gl_entry_internal(v_note.gl_entry_id,  -- 0944
      -- 0888: today, or the day it was posted if that is still to come.
      greatest(app.today(), (select e.entry_date from public.gl_entries e
                              where e.id = v_note.gl_entry_id)));
  end if;

  if v_note.bank_account_id is not null then
    update public.bank_accounts
       set current_balance = current_balance
             + case when v_note.kind = 'customer' then -v_note.amount
                    else v_note.amount end
     where id = v_note.bank_account_id;
  end if;

  update public.deposit_notes
     set status = 'void', void_entry_id = v_rev, void_reason = trim(p_reason),
         voided_at = now(), voided_by = auth.uid(), balance_amount = 0
   where id = p_id;
  return v_rev;
end;
$function$;

CREATE OR REPLACE FUNCTION public.cancel_pdc(p_id uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_c   public.post_dated_cheques;
  v_rev uuid;
begin
  select * into v_c from public.post_dated_cheques where id = p_id;
  if v_c.id is null then
    raise exception 'No such cheque.' using errcode = 'P0002';
  end if;
  if not app.can_write_module(v_c.org_id,
        case when v_c.direction = 'incoming' then 'sales' else 'purchases' end) then
    raise exception 'not permitted to write for this organization'
      using errcode = '42501';
  end if;
  if v_c.status <> 'held' then
    raise exception
      'That cheque is %. One that has been paid in, cleared or returned is '
      'not cancelled — it is what happened.', v_c.status using errcode = '23514';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Say why.' using errcode = '23514';
  end if;

  if v_c.gl_entry_id is not null then
    v_rev := app.reverse_gl_entry_internal(v_c.gl_entry_id, app.today());  -- 0944
  end if;
  delete from public.payment_allocations where pdc_id = p_id;

  update public.post_dated_cheques
     set status = 'cancelled', bounce_reason = trim(p_reason),
         bounce_entry_id = v_rev
   where id = p_id;
  return v_rev;
end;
$function$;
