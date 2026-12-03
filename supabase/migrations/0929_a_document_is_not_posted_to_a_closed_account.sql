-- =====================================================================
-- iAkauntan :: 0929 a document is not posted to a closed account
--
-- `0922` refuses closing an account a document not yet posted names,
-- and `0923` refuses naming a closed account on a new line -- except a
-- line carried on from the line it came from, so that a document in
-- train can still be finished. A goods received note is posted when
-- the goods arrive and billed later, and `0922` does not ask a posted
-- note: it recorded that as not in it.
--
-- Measured on 3 December 2026, locally, as the owner with the role
-- `authenticated`: a goods received note posted with a service line on
-- 6289, not yet billed; `retire_account(6289)` answered "closed"; the
-- bill raised from the note carried 6289 on to its line and posted
-- RM80 into the closed account. There is no way to cancel what is left
-- of a note unbilled, so asking the note when the account closes would
-- hold the account open for as long as the supplier does not bill.
--
-- Production on 3 December: no goods received note at all.
--
-- Answered "refuse at posting", for every writer. A sales or purchase
-- document is not posted while one of its lines names a closed
-- account of its own company -- `deleted_at` set, or `is_active` off;
-- the refusal names the line and the account, so the line is coded to
-- an open account and the document posted. Closing stays free of a
-- note nobody bills, and nothing lands in the account afterwards.
-- Asked at the one moment every posting function shares: when the
-- document's journal is attached (`gl_entry_id` set where it was
-- not). A document already posted is not asked again.
--
-- Not in this: a line that names no account of its own and is posted
-- to its item's or the default account, which `0921` keeps open while
-- an item in use names it.
-- =====================================================================

create or replace function app.a_document_is_not_posted_to_a_closed_account()
returns trigger
language plpgsql
security definer
set search_path = public, app, pg_temp
as $$
declare
  v_line_no integer;
  v_code    text;
  v_name    text;
begin
  -- SECURITY DEFINER because it reads the chart, and a writer who may
  -- not read it must not be waved through by reading nothing.
  if not (new.gl_entry_id is not null and old.gl_entry_id is null) then
    return new;
  end if;

  if tg_table_name = 'sales_documents' then
    select l.line_no, a.code, a.name into v_line_no, v_code, v_name
      from public.sales_document_lines l
      join public.accounts a on a.id = l.account_id and a.org_id = new.org_id
     where l.document_id = new.id
       and (a.deleted_at is not null or not a.is_active)
     order by l.line_no
     limit 1;
  else
    select l.line_no, a.code, a.name into v_line_no, v_code, v_name
      from public.purchase_document_lines l
      join public.accounts a on a.id = l.account_id and a.org_id = new.org_id
     where l.document_id = new.id
       and (a.deleted_at is not null or not a.is_active)
     order by l.line_no
     limit 1;
  end if;

  if v_code is not null then
    raise exception
      '% % is not posted while line % names % %, which is closed: what it '
      'posts there would land in an account that is out of use. Code that '
      'line to an open account, then post it.',
      initcap(replace(new.doc_type::text, '_', ' ')), new.doc_no,
      v_line_no, v_code, v_name
      using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function app.a_document_is_not_posted_to_a_closed_account() from public, anon, authenticated;

comment on function app.a_document_is_not_posted_to_a_closed_account() is
  'Refuses, for every writer, posting a sales or purchase document -- '
  'its journal attached where none was -- while one of its lines names '
  'a closed account of its own company. 0929.';

create trigger a_document_is_not_posted_to_a_closed_account
  before update of gl_entry_id on public.sales_documents
  for each row execute function app.a_document_is_not_posted_to_a_closed_account();

create trigger a_document_is_not_posted_to_a_closed_account
  before update of gl_entry_id on public.purchase_documents
  for each row execute function app.a_document_is_not_posted_to_a_closed_account();
