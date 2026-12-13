-- =====================================================================
-- iAkauntan :: 0942 money is set only against what is owed
--
-- `allocate_with_discount`, the public door for setting a receipt
-- against an invoice, refuses a document that has not reached the
-- ledger ("not posted yet") and one that is void ("owed by nobody").
-- The internal allocator beneath it asks neither, and
-- `record_settlement` -- the app's own "record a receipt / payment" --
-- calls the internal one directly, as do `record_group_payment` and
-- `settle_from_client_account`. `app.apply_allocation` then moves the
-- document's paid amount and status, whatever the document is.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`, through `record_settlement`:
--
--   * a receipt against a VOIDED invoice went through, and the invoice
--     went from void to completed, RM1000 paid; receivables, already
--     cleared by the void, went to -RM2000;
--   * a receipt against a DRAFT invoice went through, and the draft
--     went to completed -- a document that can no longer be posted,
--     the money already out of receivables;
--   * a receipt against an approved SALES ORDER went through, and the
--     order went to completed;
--   * on the supplier side, a draft bill and a purchase order the same.
--
-- Production on 13 December: 89 allocations, every one against a
-- posted invoice or bill.
--
-- Answered "guard every writer". `app.money_is_set_against_what_is_owed`,
-- BEFORE INSERT OR UPDATE on `payment_allocations`, refuses money set
-- against a document that is not one that is owed -- a sales invoice
-- or debit note; a bill or purchase debit note -- or that is deleted,
-- void, or has not reached the ledger. Every door inherits it,
-- including ones not yet written. Looked up by the allocation's own
-- company only: another company's document is the tenant key's to
-- refuse. An update is asked only when it changes the document.
-- =====================================================================

create or replace function app.money_is_set_against_what_is_owed()
returns trigger
language plpgsql
security definer
set search_path = public, app, pg_temp
as $function$
declare
  v_no     text;
  v_type   text;
  v_status text;
  v_posted boolean;
  v_gone   boolean;
begin
  if tg_op = 'UPDATE'
     and new.invoice_id is not distinct from old.invoice_id
     and new.bill_id is not distinct from old.bill_id then
    return new;
  end if;

  if new.invoice_id is not null then
    select d.doc_no, d.doc_type::text, d.status::text,
           d.gl_entry_id is not null, d.deleted_at is not null
      into v_no, v_type, v_status, v_posted, v_gone
      from public.sales_documents d
     where d.id = new.invoice_id and d.org_id = new.org_id;
    if found then
      if v_type not in ('invoice', 'debit_note') then
        raise exception
          '% is a %, and money is set against an invoice or a debit note: '
          'what the customer owes. Raise the invoice and apply it there.',
          v_no, replace(v_type, '_', ' ')
          using errcode = '23514';
      end if;
      if v_gone then
        raise exception '% has been deleted, and is owed by nobody.', v_no
          using errcode = '23514';
      end if;
      if v_status = 'void' then
        raise exception
          '% has been voided, and is owed by nobody. Leave the money '
          'unapplied, or apply it to what the customer does owe.', v_no
          using errcode = '23514';
      end if;
      if not v_posted then
        raise exception '% is not posted yet. Post it, then apply money to it.', v_no
          using errcode = '23514';
      end if;
    end if;
  end if;

  if new.bill_id is not null then
    select d.doc_no, d.doc_type::text, d.status::text,
           d.gl_entry_id is not null, d.deleted_at is not null
      into v_no, v_type, v_status, v_posted, v_gone
      from public.purchase_documents d
     where d.id = new.bill_id and d.org_id = new.org_id;
    if found then
      if v_type not in ('bill', 'purchase_debit_note') then
        raise exception
          '% is a %, and money is set against a bill or a debit note: '
          'what is owed to the supplier. Record the bill and apply it there.',
          v_no, replace(v_type, '_', ' ')
          using errcode = '23514';
      end if;
      if v_gone then
        raise exception '% has been deleted, and is owed to nobody.', v_no
          using errcode = '23514';
      end if;
      if v_status = 'void' then
        raise exception '% has been voided, and is owed to nobody.', v_no
          using errcode = '23514';
      end if;
      if not v_posted then
        raise exception '% is not posted yet. Post it, then apply money to it.', v_no
          using errcode = '23514';
      end if;
    end if;
  end if;

  return new;
end;
$function$;

revoke all on function app.money_is_set_against_what_is_owed()
  from public, anon, authenticated;

create trigger money_is_set_against_what_is_owed
  before insert or update on public.payment_allocations
  for each row execute function app.money_is_set_against_what_is_owed();
