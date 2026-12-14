-- =====================================================================
-- iAkauntan :: 0946 an import or a statement line does not touch the
-- receivable or the payable
--
-- 0945 kept the journal editor and a recurring template off the
-- receivable and payable control accounts, and said imports "have
-- their own doors". The opening-balance importer's does: it skips the
-- control accounts and takes their figure from the open invoices and
-- bills. The journal importer's did not -- `app.validate_journal_rows`
-- asked whether an account was a heading or retired, and
-- `import_journals` then posted a `manual` journal to whatever code the
-- file named. And `post_bank_transaction`, which posts a statement line
-- to the account somebody picks on the reconciliation screen, took a
-- control account as readily as any other: a customer's transfer
-- "categorised" to Trade Debtors lowered the receivable while the
-- invoice stayed open for every sen of it.
--
-- Measured on 14 December 2026, locally, as the owner with the role
-- `authenticated`: an invoice of RM1000; 1210 at RM1000 and the aged
-- listing at RM1000. A journal file Dr 1210 RM500 / Cr 4100 imported:
-- 1210 at RM1500, the listing at RM1000. A RM300 deposit on the
-- statement posted to 1210: 1210 at RM1200, the listing at RM1000, the
-- invoice still owing RM1000.
--
-- Production on 14 December: five statement lines posted, none to a
-- control account; no imported journal; no bank rule.
--
-- Answered "refuse both". A control account is one whose subtype is
-- `accounts_receivable` or `accounts_payable`, as in 0945.
--
--   * `app.validate_journal_rows` reports a row on one as a problem,
--     so the dry run says which row and the commit imports nothing.
--   * `post_bank_transaction` refuses one, and says to record the
--     receipt or payment and match the line to it.
--   * a bank rule may not name one, since all a rule does is offer
--     its account to `post_bank_transaction`.
--
-- Both functions are restated from `pg_get_functiondef` with only the
-- lines marked 0946 added.
-- =====================================================================

CREATE OR REPLACE FUNCTION app.validate_journal_rows(p_org_id uuid, p_rows jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  r         jsonb;
  i         integer := 0;
  v_out     jsonb := '[]'::jsonb;
  v_no      text;
  v_key     text;
  v_date    date;
  v_account text;
  v_contact text;
  v_debit   numeric;
  v_credit  numeric;
  v_problem text;
  v_acct    record;
  v_heads   jsonb := '{}'::jsonb;
  v_head    jsonb;
  v_sums    jsonb := '{}'::jsonb;
  v_rows_of jsonb := '{}'::jsonb;
  v_pair    jsonb;
  v_dr      numeric;
  v_cr      numeric;
  v_first   integer;
begin
  for r in select * from jsonb_array_elements(p_rows)
  loop
    i := i + 1;
    v_problem := null;

    v_no      := app.import_text(r, 'entry_no');
    v_date    := app.import_date(app.import_text(r, 'entry_date'));
    v_account := app.import_text(r, 'account_code');
    v_contact := app.import_text(r, 'contact_code');
    v_debit   := app.import_number(app.import_text(r, 'debit'), 0);
    v_credit  := app.import_number(app.import_text(r, 'credit'), 0);
    v_key     := lower(coalesce(v_no, ''));

    v_acct := null;
    if v_account is not null then
      select a.id, a.is_group, a.is_active,
             a.name, a.account_subtype into v_acct  -- 0946
        from public.accounts a
       where a.org_id = p_org_id and lower(a.code) = lower(v_account);
    end if;

    if v_no is null then
      v_problem := 'No entry number. It is what groups the lines of one '
                || 'journal together, so a row without one cannot belong '
                || 'to anything.';
    elsif v_date is null then
      v_problem := format('%s has no date, or one that could not be '
                       || 'read.', v_no);
    elsif v_account is null then
      v_problem := 'No account code.';
    elsif v_acct.id is null then
      v_problem := format(
        'There is no account %s in the chart. Import the chart first.',
        v_account);
    -- A group account is a heading. Posting to one puts money where no
    -- report will add it up, and the chart screen shows it under a
    -- total that does not include it.
    elsif v_acct.is_group then
      v_problem := format(
        '%s is a heading, not an account you can post to. Use one of the '
        'accounts under it.', v_account);
    elsif not v_acct.is_active then
      v_problem := format('%s has been retired.', v_account);
    -- 0946. The receivable and the payable are what the invoices,
    -- bills, receipts and payments say; a journal to one leaves its
    -- aged listing no longer adding up to it.
    elsif v_acct.account_subtype in ('accounts_receivable',  -- 0946
                                     'accounts_payable') then  -- 0946
      v_problem := format(  -- 0946
        '%s %s is a control account: what it holds is what the '  -- 0946
        'invoices, bills, receipts and payments say, and a journal to '  -- 0946
        'it leaves the aged listing no longer adding up to it. Import '  -- 0946
        'the open invoices and bills instead, and the opening balances '  -- 0946
        'without it.', v_account, v_acct.name);  -- 0946
    elsif v_debit is null or v_credit is null then
      v_problem := 'The debit or the credit could not be read as a '
                || 'number.';
    elsif round(v_debit, 2) < 0 or round(v_credit, 2) < 0 then
      v_problem := 'A negative debit is a credit. Put it in the other '
                || 'column.';
    -- One column or the other. A line carrying both is two lines that
    -- were merged, and netting them would hide whichever is smaller
    -- from every report that looks at turnover rather than balance.
    elsif round(v_debit, 2) <> 0 and round(v_credit, 2) <> 0 then
      v_problem := 'This line has both a debit and a credit. A line is '
                || 'one or the other.';
    elsif round(v_debit, 2) = 0 and round(v_credit, 2) = 0 then
      v_problem := 'This line is for nothing.';
    -- `0774`. The column may be left empty; a code that is given has to
    -- be somebody. Dropping it was the alternative, and that posts a
    -- line on trade debtors with no customer on it -- the debtors
    -- account and the customer's ledger then disagree, and nothing said
    -- so. The other three importers already refuse it.
    elsif v_contact is not null and not exists (
      select 1 from public.contacts c
       where c.org_id = p_org_id and lower(c.code) = lower(v_contact)
         and c.deleted_at is null)
    then
      v_problem := format(
        'There is no customer or supplier with the code %s. Import the '
        'contacts first, or leave the column empty.', v_contact);
    end if;

    if v_problem is null then
      v_head := v_heads -> v_key;
      if v_head is null then
        if exists (
          select 1 from public.gl_entries e
           where e.org_id = p_org_id
             and e.import_source = 'journals'
             and lower(e.import_ref) = v_key)
        then
          v_problem := format(
            '%s was imported before. Running the same file twice does '
            'not import it twice.', v_no);
        else
          v_heads := v_heads || jsonb_build_object(v_key,
            jsonb_build_object('row', i, 'date', v_date));
        end if;
      elsif (v_head ->> 'date')::date <> v_date then
        v_problem := format(
          'Row %s dates %s %s and this row dates it %s.',
          v_head ->> 'row', v_no, v_head ->> 'date', v_date);
      end if;
    end if;

    -- Running totals for the balance check below. Only sound rows
    -- count: an entry whose lines could not be read is already refused,
    -- and adding its unreadable figures in would report a second
    -- problem about the first one.
    if v_problem is null then
      v_pair := coalesce(v_sums -> v_key,
                         jsonb_build_object('dr', 0, 'cr', 0));
      v_sums := v_sums || jsonb_build_object(v_key, jsonb_build_object(
        'dr', (v_pair ->> 'dr')::numeric + round(v_debit, 2),
        'cr', (v_pair ->> 'cr')::numeric + round(v_credit, 2)));
      if not (v_rows_of ? v_key) then
        v_rows_of := v_rows_of || jsonb_build_object(v_key, i);
      end if;
    end if;

    v_out := v_out || jsonb_build_object(
      'row', i,
      'doc_no', v_no,
      'status', case when v_problem is null then 'ok' else 'error' end,
      'problem', v_problem);
  end loop;

  -- The check that makes a journal a journal. Reported against the
  -- FIRST row of the entry, because that is the line somebody scrolls
  -- to, and with both totals and the difference, because "does not
  -- balance" sends them to add up a column by hand.
  for v_key in select jsonb_object_keys(v_sums)
  loop
    v_dr := ((v_sums -> v_key) ->> 'dr')::numeric;
    v_cr := ((v_sums -> v_key) ->> 'cr')::numeric;
    if round(v_dr, 2) <> round(v_cr, 2) then
      v_first := (v_rows_of ->> v_key)::integer;
      v_out := (
        select jsonb_agg(
          case when (x ->> 'row')::integer = v_first
               then x || jsonb_build_object(
                 'status', 'error',
                 'problem', format(
                   '%s does not balance: %s in debits against %s in '
                   'credits, %s out.',
                   x ->> 'doc_no',
                   to_char(v_dr, 'FM999G999G990D00'),
                   to_char(v_cr, 'FM999G999G990D00'),
                   to_char(abs(v_dr - v_cr), 'FM999G999G990D00')))
               else x end
          order by (x ->> 'row')::integer)
          from jsonb_array_elements(v_out) x);
    end if;
  end loop;

  return v_out;
end $function$;

CREATE OR REPLACE FUNCTION public.post_bank_transaction(p_transaction_id uuid, p_account_id uuid, p_description text DEFAULT NULL::text, p_contact_id uuid DEFAULT NULL::uuid, p_matter_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  t         public.bank_transactions;
  v_bank    public.bank_accounts;
  v_acct    public.accounts;
  v_entry   uuid;
  v_desc    text;
  v_amount  numeric(18, 2);
begin
  select * into t from public.bank_transactions where id = p_transaction_id;
  if not found then
    raise exception 'Statement line % not found', p_transaction_id
      using errcode = 'P0002';
  end if;
  if not app.can_post(t.org_id) then
    raise exception 'Insufficient privileges' using errcode = '42501';
  end if;
  if t.reconciliation_id is not null then
    raise exception
      'That line belongs to a reconciliation that has been completed.'
      using errcode = '23514';
  end if;
  if t.matched_table is not null then
    raise exception
      'That line is already matched to something. Unmatch it first if it '
      'should be posted instead.'
      using errcode = '23514';
  end if;

  v_amount := round(t.amount, 2);
  if v_amount = 0 then
    raise exception
      'That line is for nothing, so there is nothing to post.'
      using errcode = '23514';
  end if;

  select * into v_bank from public.bank_accounts where id = t.bank_account_id;

  select * into v_acct from public.accounts
   where id = p_account_id and org_id = t.org_id and deleted_at is null;
  if not found then
    raise exception 'No such account in this company.' using errcode = 'P0002';
  end if;
  if v_acct.is_group then
    raise exception
      '% is a heading, not an account postings can go to. Choose one of '
      'the accounts under it.', v_acct.name
      using errcode = '23514';
  end if;
  -- 0946. A customer's money is a receipt and a supplier's a payment;
  -- straight to the control account, the invoice stays open on the
  -- aged listing while the account no longer says it is owed.
  if v_acct.account_subtype in ('accounts_receivable',  -- 0946
                                'accounts_payable') then  -- 0946
    raise exception  -- 0946
      '% % is a control account: what it holds is what the invoices, '  -- 0946
      'bills, receipts and payments say, and a statement line posted to it '  -- 0946
      'leaves the aged listing no longer adding up to it. Money from a '  -- 0946
      'customer is a receipt and money to a supplier is a payment: record '  -- 0946
      'it, then match this line to it.', v_acct.code, v_acct.name  -- 0946
      using errcode = '23514';  -- 0946
  end if;  -- 0946
  if v_acct.id = v_bank.account_id then
    raise exception
      'Both sides of that posting would be the same account, which would '
      'record no movement at all. Choose the account the money came from '
      'or went to.'
      using errcode = '23514';
  end if;

  -- A matter belonging to another firm is refused by
  -- `gl_lines_matter_same_org` at the table whatever route built the
  -- line -- `0688` -- but the message would be about a composite foreign
  -- key. Said here instead, while there is still a person to tell.
  if p_matter_id is not null
     and not exists (select 1 from public.matters m
                      where m.id = p_matter_id and m.org_id = t.org_id) then
    raise exception 'No such matter in this company.' using errcode = 'P0002';
  end if;

  v_desc := nullif(trim(coalesce(p_description, '')), '');
  v_desc := coalesce(v_desc, nullif(trim(coalesce(t.description, '')), ''),
                     'Bank statement line');

  -- The bank's side takes the sign the column already carries; the
  -- chosen account takes the other one.
  v_entry := app.create_gl_entry_internal(
    p_org_id => t.org_id,
    p_entry_date => t.transaction_date,
    p_source => 'bank_transaction'::app.journal_source,
    p_lines => jsonb_build_array(
      -- No `matter_id` on the bank's leg, deliberately. See the header:
      -- `post_expense` leaves its bank credit untagged too, and a matter
      -- ledger is what was spent on the matter rather than a balanced
      -- set of books for it.
      jsonb_build_object(
        'account_id', v_bank.account_id,
        'description', v_desc,
        'debit', case when v_amount > 0 then v_amount else 0 end,
        'credit', case when v_amount < 0 then -v_amount else 0 end),
      jsonb_build_object(
        'account_id', v_acct.id,
        'description', v_desc,
        'contact_id', p_contact_id,
        'matter_id', p_matter_id,
        'debit', case when v_amount < 0 then -v_amount else 0 end,
        'credit', case when v_amount > 0 then v_amount else 0 end)),
    p_description => v_desc,
    p_source_table => 'bank_transactions',
    p_source_id => t.id,
    p_reference => t.reference);

  -- Matched to the journal it just became, through the same columns a
  -- match to a receipt uses -- so `unmatch_bank_transaction`,
  -- `bank_reconciliation_status` and the completion stamp all go on
  -- reading one thing.
  update public.bank_transactions
     set matched_table = 'gl_entries', matched_id = v_entry,
         gl_entry_id = v_entry, is_reconciled = true,
         reconciled_at = now(), updated_at = now()
   where id = p_transaction_id;

  return v_entry;
end;
$function$;

create or replace function app.a_bank_rule_keeps_off_control_accounts()
returns trigger
language plpgsql
security definer
set search_path = public, app, pg_temp
as $$
declare
  v_acct public.accounts;
begin
  select * into v_acct from public.accounts where id = new.account_id;
  if v_acct.account_subtype in ('accounts_receivable', 'accounts_payable') then
    raise exception
      'A bank rule may not post to % %, a control account: what it holds is '
      'what the invoices, bills, receipts and payments say. A rule for a '
      'customer or a supplier names the contact, and the line is matched to '
      'their receipt or payment.', v_acct.code, v_acct.name
      using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function app.a_bank_rule_keeps_off_control_accounts()
  from public, anon, authenticated;

create trigger a_bank_rule_keeps_off_control_accounts
  before insert or update of account_id on public.bank_rules
  for each row execute function app.a_bank_rule_keeps_off_control_accounts();
