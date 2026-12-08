-- =====================================================================
-- iAkauntan :: 0930 a reversal reverses all of a line
--
-- `reverse_gl_entry` is the one function that copies a journal's lines
-- to reverse them, and every void reverses through it. It swapped the
-- ringgit debit and credit and copied the currency, the rate, the
-- contact, the item and the tax code -- and none of six columns that
-- also say something about the line: `fc_debit`, `fc_credit`,
-- `tax_amount`, `project_code`, `department_code`, `matter_id`. Three
-- default to nought and three to nothing, so the reversal was written
-- and nothing refused it. Found on 5 October and left waiting on the
-- user; `0888` restated the function since and kept the line copy.
--
-- Measured again on 8 December 2026, locally, as the owner with the
-- role `authenticated`: a USD 1,000 bill at 4.20, RM252 of input tax,
-- project P-1 and department D-1, reversed. The ringgit nets to
-- nought. Nothing else does: the payable still carries USD 1,060 and
-- the expense USD 1,000 -- `revalue_foreign_balances` reads those two
-- columns -- and P-1 and D-1 keep the expense while the reversal lands
-- in no project and no department, which is what the profit and loss
-- by dimension, the budgets and the matter ledger read. The tax figure
-- stays on the original and not on its reversal. Nothing in the
-- database reads a journal line's `tax_amount` -- the SST return reads
-- the documents' lines -- so that one is the journal's own record of
-- itself, shown on the journal screen, and not a figure any return
-- declares.
--
-- Production on 8 December: one reversal, of a journal that carried
-- none of the six; nothing to put right in what is already posted.
--
-- Answered "copy all six". Restated from `pg_get_functiondef` with only
-- the lines marked 0930 changed: the foreign amounts are swapped as
-- the ringgit ones are, and the tax figure and the three dimensions are
-- copied, so the line is undone in every column it was written in.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.reverse_gl_entry(p_entry_id uuid, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_entry public.gl_entries;
  v_new_id uuid;
  v_period_id uuid;
  v_status text;
  v_on date := coalesce(p_date, app.today());
begin
  select * into v_entry from public.gl_entries where id = p_entry_id;
  if not found then raise exception 'Journal % not found', p_entry_id; end if;
  if not app.can_post(v_entry.org_id) then
    raise exception 'Insufficient privileges' using errcode = '42501';
  end if;
  if v_entry.status <> 'posted' then
    raise exception 'Only posted journals can be reversed' using errcode = '22023';
  end if;

  -- Reversing twice would contra the contra and put the entry back,
  -- which is the shape of the bug this migration exists to fix.
  if exists (select 1 from public.gl_entries r
              where r.reversed_entry_id = p_entry_id and r.status = 'posted') then
    raise exception 'Journal % has already been reversed', v_entry.entry_no
      using errcode = '22023';
  end if;

  -- 0888: a reversal undoes a journal, and cannot come before it. Dated
  -- earlier, the period between carries the undoing without the thing
  -- undone -- negative revenue in one month, the sale in the next.
  -- A foreign-exchange revaluation is the one exception: it is not
  -- undone but re-measured, and a run for an earlier month takes the
  -- standing one back on that month's day (`fx_shapes.sql`, "a rerun
  -- out of order").
  if v_on < v_entry.entry_date and v_entry.source <> 'fx_revaluation' then
    raise exception
      'Journal % is dated %, and a reversal cannot come before what it '
      'undoes. Date it on or after that day.', v_entry.entry_no,
      to_char(v_entry.entry_date, 'DD Mon YYYY') using errcode = '23514';
  end if;

  v_period_id := app.period_for_date(v_entry.org_id, v_on);
  if v_period_id is null then
    raise exception
      'No fiscal period covers %. Create the fiscal year before posting to it.',
      v_on using errcode = '23514';
  end if;
  select status into v_status from public.fiscal_periods where id = v_period_id;
  if v_status <> 'open' then
    raise exception 'Fiscal period for % is %', v_on, v_status using errcode = '23514';
  end if;

  insert into public.gl_entries (
    org_id, entry_no, entry_date, fiscal_period_id, source, source_table, source_id,
    description, reference, currency, exchange_rate, status, is_reversal,
    reversed_entry_id, posted_at, posted_by, created_by
  ) values (
    v_entry.org_id, app.next_document_number_internal(v_entry.org_id, 'journal'),
    v_on, v_period_id, v_entry.source,
    v_entry.source_table, v_entry.source_id,
    'Reversal of ' || v_entry.entry_no, v_entry.reference,
    v_entry.currency, v_entry.exchange_rate, 'posted', true, v_entry.id,
    now(), auth.uid(), auth.uid()
  ) returning id into v_new_id;

  insert into public.gl_lines (
    org_id, entry_id, line_no, account_id, description, debit, credit,
    currency, exchange_rate, contact_id, item_id, tax_code_id,
    -- 0930: and the rest of what the line says, so the pair nets in
    -- every one of them and not only in ringgit.
    fc_debit, fc_credit, tax_amount,
    project_code, department_code, matter_id)
  select org_id, v_new_id, line_no, account_id,
         'Reversal: ' || coalesce(description, ''),
         credit, debit, currency, exchange_rate, contact_id, item_id, tax_code_id,
         fc_credit, fc_debit, tax_amount,                 -- 0930
         project_code, department_code, matter_id         -- 0930
    from public.gl_lines where entry_id = p_entry_id;

  -- The original stays posted. The pair nets to zero, and both halves
  -- are on the page where an auditor can see what happened.
  return v_new_id;
end; $function$;
