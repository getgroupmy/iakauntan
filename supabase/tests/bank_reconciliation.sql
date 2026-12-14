-- =====================================================================
-- iAkauntan :: bank reconciliation tests
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/bank_reconciliation.sql
--
-- Two things here are worth more than the rest put together: importing
-- the same statement twice must not double the lines, and a
-- reconciliation that does not balance must not be closable. Both are
-- silent failures — the first leaves a bank account overstated, the
-- second buries whatever the difference was.
--
-- Nothing is written; the file rolls back.
-- =====================================================================

begin;

\i supabase/tests/_helpers.sql

create or replace function pg_temp.br_org(p_name text)
returns uuid language plpgsql as $$
declare v_org uuid;
begin
  v_org := pg_temp.test_org(p_name);
  perform public.create_fiscal_year(v_org, date '2026-01-01');
  return v_org;
end;
$$;

-- A bank account with one posted receipt into it.
create or replace function pg_temp.bank_with_receipt(
  p_org uuid, p_amount numeric, out bank_id uuid, out receipt_id uuid)
language plpgsql as $$
declare v_acct uuid; v_cust uuid; v_inv uuid;
begin
  -- On its own ledger account, and `v_acct` read back off it. Every
  -- assertion below that names an account names this one, and on the
  -- 1120 heading "the reconciliation posted to the bank it was given"
  -- and "it posted to the parent of every bank" were the same row.
  bank_id := pg_temp.test_bank_account(
    p_org, 'Maybank current', 'current', 'MYR', 0, 0, '1234');
  v_acct  := pg_temp.bank_gl(bank_id);

  insert into public.contacts (org_id, code, name, contact_type)
  values (p_org, 'C-001', 'Buyer', 'customer') returning id into v_cust;

  insert into public.sales_documents
    (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
     subtotal, total_amount, balance_amount, status)
  values (p_org, 'invoice', 'INV-1', date '2026-03-01', v_cust, 'MYR', 1,
          p_amount, p_amount, p_amount, 'draft')
  returning id into v_inv;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, description, quantity, unit_price)
  values (p_org, v_inv, 1, 'Sale', 1, p_amount);
  perform public.post_sales_document(v_inv);

  insert into public.receipts
    (org_id, receipt_no, receipt_date, contact_id, amount, unapplied_amount,
     currency, exchange_rate, bank_account_id)
  values (p_org, 'RCP-1', date '2026-03-05', v_cust, p_amount, p_amount,
          'MYR', 1, bank_id)
  returning id into receipt_id;
  insert into public.payment_allocations (org_id, receipt_id, invoice_id, amount)
  values (p_org, receipt_id, v_inv, p_amount);
  perform public.post_receipt(receipt_id);
end;
$$;

-- ---------------------------------------------------------------------
-- Import, match, complete
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Bank Rec Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_line uuid;
  r jsonb; v_st jsonb; v_rec uuid; v_sugg record;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);

  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-03-06','description','Transfer in',
                       'reference','RCP-1','amount',1000)));
  perform pg_temp.check_eq('one line imported', (r->>'imported')::numeric, 1);

  -- The ordinary mistake: months overlap and the same days are imported
  -- again. Every shared line would otherwise be counted twice.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-03-06','description','Transfer in',
                       'reference','RCP-1','amount',1000)));
  perform pg_temp.check_eq('the repeat is skipped', (r->>'skipped')::numeric, 1);
  perform pg_temp.check_eq('and nothing was added', (r->>'imported')::numeric, 0);

  select id into v_line from public.bank_transactions where bank_account_id = v_bank;

  -- Before matching, the books are ahead of the bank by the whole receipt.
  v_st := public.bank_reconciliation_status(v_bank, date '2026-03-31', 1000);
  perform pg_temp.check_eq('book balance', (v_st->>'book_balance')::numeric, 1000);
  perform pg_temp.check_eq('all of it unpresented',
    (v_st->>'unpresented')::numeric, 1000);
  perform pg_temp.check_eq('so the statement should read nothing',
    (v_st->>'expected_statement')::numeric, 0);
  perform pg_temp.check_eq('and it is out by the receipt',
    (v_st->>'difference')::numeric, -1000);

  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
    raise exception 'FAIL: completed a reconciliation that did not balance';
  exception when sqlstate '23514' then
    raise notice 'ok   an unbalanced reconciliation cannot be completed';
  end;

  select * into v_sugg from public.suggest_bank_matches(v_line);
  perform pg_temp.check_true('the receipt is suggested',
    v_sugg.source_table = 'receipts' and v_sugg.source_id = v_rcp);

  perform public.match_bank_transaction(v_line, 'receipts', v_rcp);

  v_st := public.bank_reconciliation_status(v_bank, date '2026-03-31', 1000);
  perform pg_temp.check_eq('nothing unpresented once matched',
    (v_st->>'unpresented')::numeric, 0);
  perform pg_temp.check_eq('and it balances', (v_st->>'difference')::numeric, 0);

  v_rec := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
  perform pg_temp.check_true('a reconciliation was recorded', v_rec is not null);
  perform pg_temp.check_true('and the line is stamped with it',
    (select reconciliation_id = v_rec from public.bank_transactions where id = v_line));

  -- A completed reconciliation that can still be edited underneath is
  -- not a record of anything.
  begin
    perform public.unmatch_bank_transaction(v_line);
    raise exception 'FAIL: a completed line was unmatched';
  exception when sqlstate '23514' then
    raise notice 'ok   a completed line cannot be unpicked';
  end;
end $$;

-- ---------------------------------------------------------------------
-- One book item, one statement line
--
-- Matching the same receipt to two deposits reconciles both and leaves
-- the account short by one of them.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Double Match Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_a uuid; v_b uuid;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 500);

  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-03-05','description','In A','amount',500),
    jsonb_build_object('transaction_date','2026-03-06','description','In B','amount',500)));

  select id into v_a from public.bank_transactions
   where bank_account_id = v_bank and description = 'In A';
  select id into v_b from public.bank_transactions
   where bank_account_id = v_bank and description = 'In B';

  perform public.match_bank_transaction(v_a, 'receipts', v_rcp);
  begin
    perform public.match_bank_transaction(v_b, 'receipts', v_rcp);
    raise exception 'FAIL: one receipt was matched to two statement lines';
  exception when sqlstate '23514' then
    raise notice 'ok   a document can only satisfy one line';
  end;
end $$;

-- ---------------------------------------------------------------------
-- A reconciliation carries on from the last one
--
-- 0085 refused a difference and stopped there, which let the same period
-- be closed twice and let a date behind a closed one be closed again.
-- Both passed the difference test for the wrong reason: every line up to
-- that date was already reconciled, so there was nothing left to be out
-- by. Each wrote a completed reconciliation that stamped no lines at
-- all — a register reading as three months of diligence and being one.
--
-- The line count is what tells a real reconciliation from a phantom, so
-- it is asserted rather than the row count alone.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Rec Forward Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_line uuid; v_first uuid; v_second uuid;
  r jsonb;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date', '2026-03-06',
                       'description', 'Transfer in',
                       'reference', 'RCP-1', 'amount', 1000)));
  select id into v_line from public.bank_transactions
   where bank_account_id = v_bank;
  perform public.match_bank_transaction(v_line, 'receipts', v_rcp);

  v_first := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
  perform pg_temp.check_eq('the reconciliation closed over its line',
    (select h.lines from public.report_bank_reconciliations(v_org) h), 1);

  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
    raise exception 'FAIL: the same period was closed twice';
  exception when sqlstate '23514' then
    raise notice 'ok   the same statement date cannot be closed twice';
  end;

  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-03-10', 1000);
    raise exception 'FAIL: a period behind a closed one was closed';
  exception when sqlstate '23514' then
    raise notice 'ok   nor can one behind it';
  end;

  -- The refusals are only worth having if the register stayed clean.
  perform pg_temp.check_eq('and the register holds one reconciliation',
    (select count(*) from public.report_bank_reconciliations(v_org)), 1);
end $$;

-- ---------------------------------------------------------------------
-- Reopening, which is what makes refusing safe
--
-- Without a way back, one wrong date closes the account past where
-- anybody wanted it, permanently. The redo afterwards is the assertion
-- that matters: a reopen that leaves the account unable to be
-- reconciled again has not undone anything.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Rec Reopen Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_line uuid; v_first uuid; v_later uuid;
  r jsonb;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date', '2026-03-06',
                       'description', 'Transfer in',
                       'reference', 'RCP-1', 'amount', 1000)));
  select id into v_line from public.bank_transactions
   where bank_account_id = v_bank;
  perform public.match_bank_transaction(v_line, 'receipts', v_rcp);
  v_first := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);

  perform public.reopen_bank_reconciliation(v_first);
  perform pg_temp.check_eq('reopening takes it out of the register',
    (select count(*) from public.report_bank_reconciliations(v_org)), 0);
  perform pg_temp.check_true('and releases the line it closed over',
    (select reconciliation_id is null from public.bank_transactions
      where id = v_line));
  -- Released, not unmatched: reopening undoes the closing, not the work.
  perform pg_temp.check_true('while leaving it matched',
    (select is_reconciled from public.bank_transactions where id = v_line));

  v_first := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
  perform pg_temp.check_eq('so the period can be closed again',
    (select h.lines from public.report_bank_reconciliations(v_org) h), 1);

  -- Once something later exists, the earlier one is out of reach: the
  -- later reconciliation was closed over lines this would release.
  v_later := public.complete_bank_reconciliation(v_bank, date '2026-04-30', 1000);
  begin
    perform public.reopen_bank_reconciliation(v_first);
    raise exception 'FAIL: an earlier reconciliation was reopened';
  exception when sqlstate '23514' then
    raise notice 'ok   an earlier reconciliation cannot be reopened';
  end;

  perform pg_temp.check_true('and the register says which one may be',
    (select h.can_reopen from public.report_bank_reconciliations(v_org) h
      where h.statement_date = date '2026-04-30'));
  perform pg_temp.check_true('and which may not',
    (select not h.can_reopen from public.report_bank_reconciliations(v_org) h
      where h.statement_date = date '2026-03-31'));
  perform pg_temp.check_eq('with both on file',
    (select count(*) from public.report_bank_reconciliations(v_org)), 2);
end $$;

-- ---------------------------------------------------------------------
-- Who may read the register
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Rec Access Sdn Bhd');
  v_owner uuid := (select user_id from public.org_members
                    where org_id = v_org and role = 'owner' limit 1);
  v_buyer uuid := pg_temp.another_user('purchaser@bankrec.test');
  v_msg text;
begin
  insert into public.org_members (org_id, user_id, role)
  values (v_org, v_buyer, 'purchaser');
  perform pg_temp.sign_in_as(v_buyer);
  begin
    perform * from public.report_bank_reconciliations(v_org);
    v_msg := null;
  exception when others then
    v_msg := sqlerrm;
  end;
  -- A caught exception unwinds the sign-in with it.
  perform pg_temp.sign_in_as(v_owner);
  perform pg_temp.check_true('a purchaser cannot read the register',
    v_msg = 'Insufficient privileges to read the ledger');
  perform pg_temp.check_eq('and the owner can, on an empty one',
    (select count(*) from public.report_bank_reconciliations(v_org)), 0);
end $$;

-- ---------------------------------------------------------------------
-- The running balance, which is the only figure on a statement that can
-- be checked against the rest of the statement (0369)
-- ---------------------------------------------------------------------
do $$
declare
  v_org  uuid := pg_temp.br_org('Balance Chain Sdn Bhd');
  v_bank uuid; v_rcp uuid;
  r jsonb; v_msg text; v_said text;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);

  -- A statement that adds up, with two lines on its last day — which is
  -- what makes the closing figure a choice rather than a lookup.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-01','description','Opening',
                       'amount',500,'running_balance',500),
    jsonb_build_object('transaction_date','2026-04-02','description','Rent',
                       'amount',-200,'running_balance',300),
    jsonb_build_object('transaction_date','2026-04-03','description','Sale',
                       'amount',300,'running_balance',600),
    jsonb_build_object('transaction_date','2026-04-03','description','Fee',
                       'amount',-20,'running_balance',580)));
  perform pg_temp.check_eq('four lines imported', (r->>'imported')::numeric, 4);
  perform pg_temp.check_eq('and three links of the chain were checked',
    (r->>'balance_checks')::numeric, 3);
  perform pg_temp.check_eq('the balance is stored, not merely read',
    (select running_balance from public.bank_transactions
      where bank_account_id = v_bank and transaction_date = date '2026-04-02'),
    300);
  -- The last line of the last day, not the first one on it. Both are
  -- dated 3 April and only one of them is what the account holds.
  perform pg_temp.check_eq('and the closing figure comes back',
    (r->>'closing_balance')::numeric, 580);
  -- Compared as text: the helper has no date overload, and the JSON is
  -- what the app reads anyway.
  perform pg_temp.check_eq('dated', r->>'closing_date', '2026-04-03');

  -- The failure the whole thing exists for: a line the paste clipped.
  -- Without the chain this imports cleanly and the account is short by
  -- 200 for as long as it takes somebody to find it.
  begin
    perform public.import_bank_transactions(v_bank, jsonb_build_array(
      jsonb_build_object('transaction_date','2026-05-01','description','A',
                         'amount',100,'running_balance',700),
      jsonb_build_object('transaction_date','2026-05-03','description','C',
                         'amount',50,'running_balance',550)));
    raise exception 'FAIL: a statement with a hole in it was imported';
  exception when sqlstate '23514' then
    v_said := sqlerrm;
  end;
  perform pg_temp.check_true('a missing line is refused',
    v_said like '%running balance%');
  perform pg_temp.check_true('and the message names the line to go and look at',
    v_said like '%line 2%' and v_said like '%line 1%');
  perform pg_temp.check_eq('and nothing from that statement landed',
    (select count(*) from public.bank_transactions
      where bank_account_id = v_bank and transaction_date >= date '2026-05-01'),
    0);

  -- Newest-first is an ordinary export. Checked forwards it fails on its
  -- first pair, and the message would blame a missing line for what is
  -- only the order.
  --
  -- Two lines on its top day as well, and going this way round the
  -- closing figure is the first of them rather than the last.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-03','description','Z2',
                       'amount',100,'running_balance',900),
    jsonb_build_object('transaction_date','2026-06-03','description','Z',
                       'amount',300,'running_balance',800),
    jsonb_build_object('transaction_date','2026-06-02','description','Y',
                       'amount',-200,'running_balance',500),
    jsonb_build_object('transaction_date','2026-06-01','description','X',
                       'amount',500,'running_balance',700)));
  perform pg_temp.check_eq('a newest-first statement imports', (r->>'imported')::numeric, 4);
  perform pg_temp.check_eq('and its chain is checked too',
    (r->>'balance_checks')::numeric, 3);
  perform pg_temp.check_eq('with the closing figure taken from the top of it',
    (r->>'closing_balance')::numeric, 900);

  -- And a hole in one running the other way is caught the same.
  begin
    perform public.import_bank_transactions(v_bank, jsonb_build_array(
      jsonb_build_object('transaction_date','2026-07-03','description','Z',
                         'amount',300,'running_balance',900),
      jsonb_build_object('transaction_date','2026-07-01','description','X',
                         'amount',500,'running_balance',100)));
    raise exception 'FAIL: a hole in a newest-first statement was imported';
  exception when sqlstate '23514' then
    v_msg := sqlerrm;
  end;
  perform pg_temp.check_true('a newest-first hole is refused too',
    v_msg like '%running balance%');

  -- A statement with no balance column at all still imports. The check
  -- is worth having; it is not worth refusing every bank that does not
  -- print one.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-08-01','description','No column',
                       'amount',75)));
  perform pg_temp.check_eq('an unbalanced statement still imports',
    (r->>'imported')::numeric, 1);
  perform pg_temp.check_eq('and claims no checks it did not make',
    (r->>'balance_checks')::numeric, 0);
  perform pg_temp.check_true('nor a closing figure it does not have',
    (r->>'closing_balance') is null);

  -- A gap in the middle is CHECKED ACROSS, which is `0713` and is a
  -- change from what this file asserted before it.
  --
  -- `0369` compared adjacent lines only, so the blank in the middle
  -- here broke the chain and nothing was checked at all. That reads as
  -- cautious and was not: Hong Leong prints a balance on 21 lines of a
  -- 95-line statement, so under the old rule 74 of them were checked by
  -- nothing, and a reader that dropped one of those 74 was never
  -- contradicted.
  --
  -- 10 and 10 between balances of 10 and 30 is a span that bridges, so
  -- the link across the gap is claimed BECAUSE it was verified.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-09-01','description','A',
                       'amount',10,'running_balance',10),
    jsonb_build_object('transaction_date','2026-09-02','description','B',
                       'amount',10),
    jsonb_build_object('transaction_date','2026-09-03','description','C',
                       'amount',10,'running_balance',30)));
  perform pg_temp.check_eq('a blank balance does not stop the import',
    (r->>'imported')::numeric, 3);
  perform pg_temp.check_eq('and the run across the gap is checked as one span',
    (r->>'balance_checks')::numeric, 1);

  -- And the whole point of checking it: the same shape with the middle
  -- line gone no longer bridges, and used to import in silence.
  begin
    perform public.import_bank_transactions(v_bank, jsonb_build_array(
      jsonb_build_object('transaction_date','2026-10-01','description','A',
                         'amount',10,'running_balance',10),
      jsonb_build_object('transaction_date','2026-10-03','description','C',
                         'amount',10,'running_balance',30)));
    raise exception 'FAIL: a line missing from a run was imported';
  exception when sqlstate '23514' then
    v_msg := sqlerrm;
  end;
  perform pg_temp.check_true('a line missing from the run is refused',
    v_msg like '%should come to 20.00%');
end $$;

-- ---------------------------------------------------------------------
-- Two withdrawals that look like one, and one that looks like two
-- ---------------------------------------------------------------------
do $$
declare
  v_org  uuid := pg_temp.br_org('Twice Over Sdn Bhd');
  v_bank uuid; v_rcp uuid; r jsonb;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);

  -- Two RM 50 cash withdrawals on one day, same machine, same wording.
  -- Ordinary, and until 0369 the second one was dropped every time and
  -- the account was short by fifty ringgit with nothing to say so.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-10','description','ATM CASH',
                       'amount',-50,'running_balance',950),
    jsonb_build_object('transaction_date','2026-04-10','description','ATM CASH',
                       'amount',-50,'running_balance',900)));
  perform pg_temp.check_eq('both genuine withdrawals land',
    (r->>'imported')::numeric, 2);
  perform pg_temp.check_eq('and neither is called a duplicate',
    (r->>'skipped')::numeric, 0);

  -- The same paste again. Both balances already exist, so both are the
  -- lines already here rather than two more of them.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-10','description','ATM CASH',
                       'amount',-50,'running_balance',950),
    jsonb_build_object('transaction_date','2026-04-10','description','ATM CASH',
                       'amount',-50,'running_balance',900)));
  perform pg_temp.check_eq('re-importing the overlap adds nothing',
    (r->>'imported')::numeric, 0);
  perform pg_temp.check_eq('and skips both', (r->>'skipped')::numeric, 2);
  perform pg_temp.check_eq('the account holds two lines, not four',
    (select count(*) from public.bank_transactions
      where bank_account_id = v_bank and transaction_date = date '2026-04-10'),
    2);
end $$;

-- ---------------------------------------------------------------------
-- Reachability
-- ---------------------------------------------------------------------
do $$
begin
  perform pg_temp.check_true('import is closed to anon',
    not has_function_privilege('anon',
      'public.import_bank_transactions(uuid, jsonb)', 'execute'));
  perform pg_temp.check_true('and completing is too',
    not has_function_privilege('anon',
      'public.complete_bank_reconciliation(uuid, date, numeric)', 'execute'));
  perform pg_temp.check_true('and reopening',
    not has_function_privilege('anon',
      'public.reopen_bank_reconciliation(uuid)', 'execute'));
  perform pg_temp.check_true('while the register is open to authenticated',
    has_function_privilege('authenticated',
      'public.report_bank_reconciliations(uuid, uuid)', 'execute'));
end $$;

-- =====================================================================
-- Which document a statement line could be
--
-- `suggest_bank_matches` is what a bookkeeper actually works from: it
-- reads a statement line and offers the receipts, supplier payments and
-- expenses it might be. Until now the file called it once, against a
-- book holding a single receipt, and asserted that the receipt came
-- back. A mutation sweep put fourteen changes through it — the sign of
-- the line, the bank charge on either side, the date window, the
-- already-matched exclusion, the company, the posted-only rule and the
-- ordering — and every one of them survived. With one candidate in the
-- book, the right answer comes back whatever the filters say.
--
-- What the filters are for is a book with more than one thing in it:
--
--   * the sign. A statement credit is a receipt and a debit is a
--     payment or an expense. Offering the wrong side invites a
--     bookkeeper to tie a customer's money to a supplier's bill;
--   * the bank charge. A customer sends RM 1,000 and the bank credits
--     RM 990, keeping ten; paying a supplier RM 1,000 costs RM 1,010.
--     The statement and the document never carry the same figure, and
--     the charge is subtracted on one side and added on the other;
--   * the window. Seven days by default, so a receipt for the same
--     amount a fortnight later is a different receipt;
--   * what is already taken. A document tied to another line must not
--     be offered again, or the same money is banked twice;
--   * the company, and posted only. A draft receipt is not in the
--     ledger to reconcile against.
--
-- The block below builds one book holding all of those at once.
-- =====================================================================

create or replace function pg_temp.sug_org(p_name text)
returns uuid language plpgsql as $$
declare v_org uuid;
begin
  v_org := pg_temp.test_org(p_name);
  perform public.create_fiscal_year(v_org, date '2026-01-01');
  return v_org;
end; $$;

create or replace function pg_temp.sug_receipt(
  p_org uuid, p_bank uuid, p_contact uuid, p_no text, p_amount numeric,
  p_on date, p_charges numeric, p_post boolean)
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  insert into public.receipts
    (org_id, receipt_no, receipt_date, contact_id, amount, unapplied_amount,
     currency, exchange_rate, bank_account_id, bank_charges)
  values (p_org, p_no, p_on, p_contact, p_amount, p_amount, 'MYR', 1,
          p_bank, p_charges)
  returning id into v_id;
  if p_post then perform public.post_receipt(v_id); end if;
  return v_id;
end; $$;

create or replace function pg_temp.sug_payment(
  p_org uuid, p_bank uuid, p_contact uuid, p_no text, p_amount numeric,
  p_on date, p_charges numeric)
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  insert into public.purchase_payments
    (org_id, payment_no, payment_date, contact_id, amount, unapplied_amount,
     currency, exchange_rate, bank_account_id, bank_charges, payment_mode_code)
  values (p_org, p_no, p_on, p_contact, p_amount, p_amount, 'MYR', 1,
          p_bank, p_charges, '02')
  returning id into v_id;
  perform public.post_purchase_payment(v_id);
  return v_id;
end; $$;

create or replace function pg_temp.sug_expense(
  p_org uuid, p_bank uuid, p_contact uuid, p_account uuid, p_no text,
  p_amount numeric, p_on date)
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  insert into public.expenses
    (org_id, expense_no, expense_date, contact_id, account_id, bank_account_id,
     description, currency, exchange_rate, amount, total_amount,
     payment_mode_code)
  values (p_org, p_no, p_on, p_contact, p_account, p_bank, 'Sundry', 'MYR', 1,
          p_amount, p_amount, '02')
  returning id into v_id;
  perform public.post_expense(v_id);
  return v_id;
end; $$;

create or replace function pg_temp.sug_line(
  p_bank uuid, p_on date, p_amount numeric, p_desc text)
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  perform public.import_bank_transactions(p_bank, jsonb_build_array(
    jsonb_build_object('transaction_date', p_on::text, 'description', p_desc,
                       'reference', p_desc, 'amount', p_amount)));
  select id into v_id from public.bank_transactions
   where bank_account_id = p_bank and transaction_date = p_on
     and amount = p_amount and description = p_desc
   order by created_at desc limit 1;
  return v_id;
end; $$;

create or replace function pg_temp.sug_foreign_receipt(
  p_org uuid, p_amount numeric, p_on date)
returns uuid language plpgsql as $$
declare v_acct uuid; v_bank uuid; v_c uuid; v_id uuid;
begin
  v_bank := pg_temp.test_bank_account(
    p_org, 'Their bank', 'current', 'MYR', 0, 0, '7777', 'CIMB');
  v_acct := pg_temp.bank_gl(v_bank);
  insert into public.contacts (org_id, code, name, contact_type)
  values (p_org, 'C-X', 'Their buyer', 'customer') returning id into v_c;
  insert into public.receipts
    (org_id, receipt_no, receipt_date, contact_id, amount, unapplied_amount,
     currency, exchange_rate, bank_account_id)
  values (p_org, 'RCP-X', p_on, v_c, p_amount, p_amount, 'MYR', 1, v_bank)
  returning id into v_id;
  perform public.post_receipt(v_id);
  return v_id;
end; $$;

do $$
declare
  v_org uuid := pg_temp.sug_org('Padan Bank Sdn Bhd');
  v_other uuid;
  v_bank uuid; v_acct uuid;
  v_cust uuid; v_supp uuid; v_exp_acct uuid;
  v_in uuid; v_out uuid; v_net uuid; v_charged uuid; v_two uuid;
  v_r1 uuid; v_r2 uuid; v_r3 uuid; v_r4 uuid; v_r7 uuid; v_r8 uuid; v_r9 uuid;
  v_p1 uuid; v_p2 uuid; v_p3 uuid; v_e1 uuid;
  v_spare uuid; v_taken uuid;
  v_n integer; r record;
begin
  v_bank := pg_temp.test_bank_account(
    v_org, 'Maybank current', 'current', 'MYR', 0, 0, '9001');
  v_acct := pg_temp.bank_gl(v_bank);

  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'C-001', 'Buyer Bhd', 'customer') returning id into v_cust;
  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'S-001', 'Parts Bhd', 'supplier') returning id into v_supp;
  -- The first expense LEAF. Unordered and unfiltered this was 5000
  -- COST OF SALES, a heading, which `0765` refuses a line on.
  select id into v_exp_acct from public.accounts
   where org_id = v_org and account_type = 'expense' and not is_group
   order by code limit 1;

  -- ------------------------------------------------------------------
  -- Money in on the tenth
  -- ------------------------------------------------------------------
  v_r1 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-1', 1000, date '2026-03-10', 0, true);
  -- Same money, a fortnight later: outside the seven-day window.
  v_r2 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-2', 1000, date '2026-03-25', 0, true);
  -- Same money, two days out, but already tied to another line.
  v_r3 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-3', 1000, date '2026-03-12', 0, true);
  -- Same money, a day out, and never posted.
  v_r4 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-4', 1000, date '2026-03-11', 0, false);
  -- The same amount going the other way on the same day.
  v_p1 := pg_temp.sug_payment(v_org, v_bank, v_supp, 'PAY-1', 1000, date '2026-03-10', 0);
  -- And another company's receipt for the same amount on the same day.
  v_other := pg_temp.sug_org('Bukan Kita Sdn Bhd');
  v_spare := pg_temp.sug_foreign_receipt(v_other, 1000, date '2026-03-10');

  v_in := pg_temp.sug_line(v_bank, date '2026-03-10', 1000, 'Transfer in');
  -- Park RCP-3 against a line of its own so it is genuinely taken.
  v_two := pg_temp.sug_line(v_bank, date '2026-03-12', 1000, 'Another transfer in');
  perform public.match_bank_transaction(v_two, 'receipts', v_r3);

  select count(*)::integer into v_n from public.suggest_bank_matches(v_in);
  perform pg_temp.check_eq(
    'one statement line, one receipt it could be', v_n, 1);
  select * into r from public.suggest_bank_matches(v_in);
  perform pg_temp.check_eq('and it is the one banked that day', r.doc_no, 'RCP-1');
  perform pg_temp.check_eq('with no days between them', r.day_gap, 0);

  -- ------------------------------------------------------------------
  -- Money out on the fifteenth
  -- ------------------------------------------------------------------
  v_p2 := pg_temp.sug_payment(v_org, v_bank, v_supp, 'PAY-2', 800, date '2026-03-15', 0);
  v_e1 := pg_temp.sug_expense(v_org, v_bank, v_supp, v_exp_acct, 'EXP-1', 800,
                              date '2026-03-15');
  perform pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-5', 800, date '2026-03-15', 0, true);

  v_out := pg_temp.sug_line(v_bank, date '2026-03-15', -800, 'Transfer out');
  perform pg_temp.check_eq('money out offers the payment and the expense',
    (select count(*)::integer from public.suggest_bank_matches(v_out)), 2);
  perform pg_temp.check_eq('and never a receipt',
    (select count(*)::integer from public.suggest_bank_matches(v_out)
      where source_table = 'receipts'), 0);
  perform pg_temp.check_eq('nor does money in offer a payment',
    (select count(*)::integer from public.suggest_bank_matches(v_in)
      where source_table <> 'receipts'), 0);

  -- A payment already tied to a line drops off the same way a receipt
  -- does. The two exclusions are written separately, one per branch, so
  -- one of them holding says nothing about the other.
  v_taken := pg_temp.sug_line(v_bank, date '2026-03-15', -800, 'Paid, and matched');
  perform public.match_bank_transaction(v_taken, 'purchase_payments', v_p2);
  perform pg_temp.check_eq('a payment already taken is not offered again',
    (select count(*)::integer from public.suggest_bank_matches(v_out)
      where source_table = 'purchase_payments'), 0);
  perform pg_temp.check_eq('and the expense is still there to choose',
    (select count(*)::integer from public.suggest_bank_matches(v_out)), 1);

  -- ------------------------------------------------------------------
  -- A line for nothing
  -- ------------------------------------------------------------------
  -- Both sides carry a sign test as well as the amount comparison, and
  -- for every non-zero line the comparison alone would do the work: a
  -- receipt and a payment are both CHECKed at nought or more, so
  -- neither can equal a debit. Nought is the one figure where the sign
  -- tests earn their place -- a zero receipt can be posted and a zero
  -- statement line can be imported, and without them a line for nothing
  -- would offer every zero document in the book, on both sides at once.
  -- One of each, because the two sign tests are written separately and
  -- a zero receipt says nothing about the payment branch.
  perform pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-NIL', 0,
                              date '2026-03-18', 0, true);
  perform pg_temp.sug_payment(v_org, v_bank, v_supp, 'PAY-NIL', 0,
                              date '2026-03-18', 0);
  v_taken := pg_temp.sug_line(v_bank, date '2026-03-18', 0, 'Nothing at all');
  perform pg_temp.check_eq('a statement line for nothing matches nothing',
    (select count(*)::integer from public.suggest_bank_matches(v_taken)), 0);

  -- ------------------------------------------------------------------
  -- What the bank kept
  -- ------------------------------------------------------------------
  -- The customer sent RM 1,000 and the bank credited RM 990, keeping ten
  -- ringgit for the transfer. The statement says 990 and the receipt
  -- says 1,000, and the ten ringgit is the whole reason the two do not
  -- look alike.
  v_r7 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-6', 1000, date '2026-03-20', 10, true);
  v_net := pg_temp.sug_line(v_bank, date '2026-03-20', 990, 'Transfer in less charge');
  perform pg_temp.check_eq('a receipt is matched net of what the bank kept',
    (select count(*)::integer from public.suggest_bank_matches(v_net)), 1);
  perform pg_temp.check_eq('and it is the receipt for the gross',
    (select doc_no from public.suggest_bank_matches(v_net)), 'RCP-6');

  -- And the other way: paying a supplier RM 1,000 costs RM 1,010,
  -- because the charge is on top rather than out of it.
  v_p3 := pg_temp.sug_payment(v_org, v_bank, v_supp, 'PAY-3', 1000, date '2026-03-22', 10);
  v_charged := pg_temp.sug_line(v_bank, date '2026-03-22', -1010, 'Transfer out plus charge');
  perform pg_temp.check_eq('a payment is matched with the charge added on',
    (select count(*)::integer from public.suggest_bank_matches(v_charged)), 1);
  perform pg_temp.check_eq('and it is the payment for the net',
    (select doc_no from public.suggest_bank_matches(v_charged)), 'PAY-3');

  -- ------------------------------------------------------------------
  -- The nearest one first
  -- ------------------------------------------------------------------
  v_r8 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-7', 500, date '2026-03-05', 0, true);
  v_r9 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-8', 500, date '2026-03-08', 0, true);
  v_two := pg_temp.sug_line(v_bank, date '2026-03-05', 500, 'Five hundred in');
  perform pg_temp.check_eq('both are offered',
    (select count(*)::integer from public.suggest_bank_matches(v_two)), 2);
  perform pg_temp.check_eq('and the closest date is first',
    (select doc_no from public.suggest_bank_matches(v_two) limit 1), 'RCP-7');

  -- ------------------------------------------------------------------
  -- Somebody else's statement
  -- ------------------------------------------------------------------
  -- The suggestions name every unmatched receipt and payment of a size,
  -- with the customer against each. That is a readable summary of a
  -- company's banking, and the membership check is the only thing
  -- between it and anybody holding a session.
  perform pg_temp.sign_in_as(pg_temp.another_user('nosy@example.test'));
  begin
    perform * from public.suggest_bank_matches(v_in);
    raise exception 'FAIL: a stranger read the suggestions';
  exception when insufficient_privilege then
    raise notice 'ok   a stranger cannot see what a company banked';
  end;
  perform pg_temp.sign_out();
end $$;

-- =====================================================================
-- Matching, and what a closed month will not do
--
-- The block above covers the suggestions -- which document a statement
-- line could be. This one covers the act: tying a line to a document,
-- and closing the month over the lines that are tied.
--
-- A sweep found the arithmetic of closing well asserted (a period
-- cannot be closed twice, a reconciliation that does not balance cannot
-- be completed) and almost everything about WHICH LINES a completed
-- reconciliation claims left open. That is the half that matters to an
-- auditor: a reconciliation stamping a line the bank has not shown, or
-- a line an earlier month already claimed, is a record of an agreement
-- that did not happen.
--
--   * a document that never reached the ledger cannot be matched --
--     there is no journal for the bank to have seen;
--   * nor one belonging to another company. The lookup is by id, and
--     the org in that lookup is the only thing scoping it;
--   * matching and closing are both posting decisions. Somebody who may
--     read the books may not decide what the bank has agreed;
--   * a line inside a completed reconciliation cannot be matched again.
--     `unmatch` was already refused; `match` was not;
--   * and a month takes its own lines and no others. March leaves
--     April's line alone -- matched already, so only its date keeps it
--     out -- and April, closing on top of March, takes one line rather
--     than both. Nor does either month stamp a line that was never
--     matched to anything: the bank's own error and its reversal stay
--     open.
-- =====================================================================

do $$
declare
  v_org uuid := pg_temp.sug_org('Padan Tutup Sdn Bhd');
  v_them uuid; v_acct uuid; v_bank uuid; v_cust uuid;
  v_r1 uuid; v_r2 uuid; v_draft uuid; v_theirs uuid;
  v_march uuid; v_april uuid; v_err1 uuid; v_err2 uuid; v_rec uuid;
  v_clerk uuid; v_owner uuid := pg_temp.test_user();
begin
  v_bank := pg_temp.test_bank_account(
    v_org, 'Maybank current', 'current', 'MYR', 0, 0, '5001');
  v_acct := pg_temp.bank_gl(v_bank);
  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'C-001', 'Buyer Bhd', 'customer') returning id into v_cust;

  v_r1 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-1', 1000,
                              date '2026-03-10', 0, true);
  -- Banked in April, so it belongs to April's reconciliation.
  v_r2 := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-2', 500,
                              date '2026-04-05', 0, true);
  -- Never posted, so there is no journal for the bank to have seen.
  v_draft := pg_temp.sug_receipt(v_org, v_bank, v_cust, 'RCP-3', 1000,
                                 date '2026-03-10', 0, false);

  v_march := pg_temp.sug_line(v_bank, date '2026-03-10', 1000, 'March in');
  v_april := pg_temp.sug_line(v_bank, date '2026-04-05', 500, 'April in');

  -- The bank debited us in error on the twelfth and put it back the same
  -- day. Neither line answers to anything in the books, and the pair nets
  -- to nothing, so March still agrees with the statement.
  v_err1 := pg_temp.sug_line(v_bank, date '2026-03-12', -25, 'Bank error');
  v_err2 := pg_temp.sug_line(v_bank, date '2026-03-12', 25, 'Bank error put back');

  -- ------------------------------------------------------------------
  -- What cannot be matched
  -- ------------------------------------------------------------------
  begin
    perform public.match_bank_transaction(v_march, 'receipts', v_draft);
    raise exception 'FAIL: an unposted receipt was matched';
  exception when sqlstate 'P0002' then
    raise notice 'ok   a receipt that never reached the ledger cannot be matched';
  end;

  v_them := pg_temp.sug_org('Bukan Kita Sdn Bhd');
  v_theirs := pg_temp.sug_foreign_receipt(v_them, 1000, date '2026-03-10');
  begin
    perform public.match_bank_transaction(v_march, 'receipts', v_theirs);
    raise exception 'FAIL: another company''s receipt was matched';
  exception when sqlstate 'P0002' then
    raise notice 'ok   nor one belonging to another company';
  end;

  -- Matching is a posting decision, not a reading one.
  v_clerk := pg_temp.another_user('clerk@example.test');
  insert into public.org_members (org_id, user_id, role, status, joined_at)
  values (v_org, v_clerk, 'viewer', 'active', now())
  on conflict (org_id, user_id) do update set role = 'viewer', status = 'active';
  perform pg_temp.sign_in_as(v_clerk);
  begin
    perform public.match_bank_transaction(v_march, 'receipts', v_r1);
    raise exception 'FAIL: somebody who cannot post matched a line';
  exception when insufficient_privilege then
    raise notice 'ok   and matching needs somebody who may post';
  end;
  perform pg_temp.sign_in_as(v_owner);

  -- ------------------------------------------------------------------
  -- Closing March
  -- ------------------------------------------------------------------
  perform public.match_bank_transaction(v_march, 'receipts', v_r1);

  -- The same receipt against the same line is that match keyed twice,
  -- not a second deposit. Refusing it would make a repeated click look
  -- like money arriving twice.
  perform public.match_bank_transaction(v_march, 'receipts', v_r1);
  perform pg_temp.check_eq('keying the same match again changes nothing',
    (select count(*)::integer from public.bank_transactions
      where matched_table = 'receipts' and matched_id = v_r1), 1);

  -- April's line is matched before March closes, so nothing but its date
  -- keeps it out of March's reconciliation.
  perform public.match_bank_transaction(v_april, 'receipts', v_r2);

  perform pg_temp.sign_in_as(v_clerk);
  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
    raise exception 'FAIL: somebody who cannot post closed the month';
  exception when insufficient_privilege then
    raise notice 'ok   closing the month needs somebody who may post';
  end;
  perform pg_temp.sign_in_as(v_owner);

  v_rec := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
  perform pg_temp.check_true('March closes', v_rec is not null);

  -- The April line is April's business. A reconciliation that swept it
  -- in would claim the bank had shown money it had not, and April would
  -- open with a line already spoken for.
  perform pg_temp.check_true('and April''s line is left for April',
    (select reconciliation_id is null from public.bank_transactions
      where id = v_april));
  perform pg_temp.check_true('while March''s is stamped with it',
    (select reconciliation_id = v_rec from public.bank_transactions
      where id = v_march));

  -- A reconciliation says which lines the bank and the books agreed on.
  -- The two the bank raised and took back agreed with nothing, so the
  -- month leaves them open rather than closing over them.
  perform pg_temp.check_eq(
    'and the lines nothing was matched to are left open',
    (select count(*)::integer from public.bank_transactions
      where id in (v_err1, v_err2)
        and not is_reconciled and reconciliation_id is null), 2);

  -- ------------------------------------------------------------------
  -- And what a closed month refuses
  -- ------------------------------------------------------------------
  begin
    perform public.match_bank_transaction(v_march, 'receipts', v_r1);
    raise exception 'FAIL: a line inside a closed reconciliation was rematched';
  exception when check_violation then
    raise notice 'ok   a line inside a closed month cannot be matched again';
  end;

  -- ------------------------------------------------------------------
  -- Closing April
  -- ------------------------------------------------------------------
  v_rec := public.complete_bank_reconciliation(v_bank, date '2026-04-30', 1500);
  perform pg_temp.check_true('April closes on top of March', v_rec is not null);
  perform pg_temp.check_true(
    'and takes only its own line, not the one March already claimed',
    (select count(*) = 1 from public.bank_transactions
      where reconciliation_id = v_rec));
end $$;

-- ---------------------------------------------------------------------
-- The fourteen a mutation sweep found
--
-- Thirty-five one-line mutants of import_bank_transactions against six
-- test files. Every mutant of the RUNNING BALANCE died on the first
-- run -- the chain walked forwards and backwards, the step undone going
-- backwards, the hole refused, the count of links claimed, the closing
-- figure taken from the last line of the latest day. Fourteen survived,
-- and they are the front door and the duplicate key: the same split
-- this programme has now seen on ten functions running.
--
-- The key is the one worth explaining. A line already here is matched
-- on date, amount, description, reference and balance, and only the
-- balance half was asserted, because the one probe for it re-pasted an
-- identical statement -- under which dropping ANY single field still
-- skips the line, since the others still match. Each field is asserted
-- below with a pair that differs in exactly that field and nothing
-- else, with no balance column at all so the balance half cannot stand
-- in for the field under test. Drop the date and a standing order
-- charged monthly is imported once and then never again; drop the
-- reference and two identical transfers on one day collapse into one.
-- ---------------------------------------------------------------------
do $$
declare
  v_org   uuid := pg_temp.br_org('Sweep Statement Sdn Bhd');
  v_owner uuid := (select user_id from public.org_members
                    where org_id = v_org and role = 'owner' limit 1);
  v_clerk uuid := pg_temp.another_user('reader@statement.test');
  v_bank  uuid; v_rcp uuid; r jsonb; v_msg text; v_state text;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);

  -- ==================================================================
  -- 1. The front door
  -- ==================================================================
  begin
    perform public.import_bank_transactions(gen_random_uuid(),
      jsonb_build_array(jsonb_build_object(
        'transaction_date','2026-05-01','description','X','amount',10)));
    v_msg := null;
  exception when others then get stacked diagnostics v_msg = message_text;
  end;
  perform pg_temp.check_true('a statement for an account we do not hold',
    v_msg like 'Bank account % not found');

  insert into public.org_members (org_id, user_id, role)
  values (v_org, v_clerk, 'purchaser');
  perform pg_temp.sign_in_as(v_clerk);
  begin
    perform public.import_bank_transactions(v_bank,
      jsonb_build_array(jsonb_build_object(
        'transaction_date','2026-05-01','description','X','amount',10)));
    v_msg := null;
  exception when others then get stacked diagnostics v_msg = message_text;
  end;
  perform pg_temp.sign_in_as(v_owner);
  -- The WHOLE message, not merely that something was raised: the marker
  -- above would satisfy a null check on its own.
  perform pg_temp.check_eq('somebody who may not post may not import',
    v_msg, 'Insufficient privileges');
  perform pg_temp.check_eq('and nothing of theirs reached the account',
    (select count(*) from public.bank_transactions
      where bank_account_id = v_bank and transaction_date = date '2026-05-01'),
    0);

  -- A date and an amount are the two things a line cannot do without.
  -- Asserted separately, because one guard covers both and either half
  -- of it can be cut on its own.
  begin
    perform public.import_bank_transactions(v_bank,
      jsonb_build_array(jsonb_build_object(
        'transaction_date','2026-05-01','description','No amount')));
    v_msg := null;
  exception when others then get stacked diagnostics v_msg = message_text;
  end;
  perform pg_temp.check_true('a line with no amount is refused',
    v_msg like 'Every line needs a date and an amount%');

  begin
    perform public.import_bank_transactions(v_bank,
      jsonb_build_array(jsonb_build_object(
        'description','No date','amount',10)));
    v_msg := null;
  exception when others then get stacked diagnostics v_msg = message_text;
  end;
  perform pg_temp.check_true('and a line with no date',
    v_msg like 'Every line needs a date and an amount%');

  -- ==================================================================
  -- 2. What makes a line the same line, one field at a time
  --
  -- No running_balance on any of these. With one the balance half of
  -- the key distinguishes the pair by itself, and the field under test
  -- is never reached.
  -- ==================================================================
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-01','description','TNG RELOAD',
                       'reference','R1','amount',-30)));
  perform pg_temp.check_eq('the first of them lands', (r->>'imported')::numeric, 1);

  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-02','description','TNG RELOAD',
                       'reference','R1','amount',-30)));
  perform pg_temp.check_eq('the same charge on another day is another charge',
    (r->>'imported')::numeric, 1);

  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-01','description','TNG RELOAD',
                       'reference','R1','amount',-31)));
  perform pg_temp.check_eq('a different amount is a different line',
    (r->>'imported')::numeric, 1);

  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-01','description','TNG TOPUP',
                       'reference','R1','amount',-30)));
  perform pg_temp.check_eq('so is a different description',
    (r->>'imported')::numeric, 1);

  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-01','description','TNG RELOAD',
                       'reference','R2','amount',-30)));
  perform pg_temp.check_eq('and so is a different reference',
    (r->>'imported')::numeric, 1);

  perform pg_temp.check_eq('five lines, none of them each other',
    (select count(*) from public.bank_transactions
      where bank_account_id = v_bank
        and transaction_date between date '2026-06-01' and date '2026-06-02'),
    5);

  -- And the control: with every field the same it IS the same line.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-06-01','description','TNG RELOAD',
                       'reference','R1','amount',-30)));
  perform pg_temp.check_eq('while the same line again is the same line',
    (r->>'skipped')::numeric, 1);

  -- ==================================================================
  -- 3. Which way the money went, and what the row carries
  --
  -- transaction_type is what the register colours and what a cash-flow
  -- summary groups on. Reversed, every statement reads as its own
  -- mirror image while every figure on it stays right -- which is why
  -- nothing else in this file would notice.
  -- ==================================================================
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-07-01','description','Money in',
                       'amount',120.50),
    jsonb_build_object('transaction_date','2026-07-01','description','Money out',
                       'amount',-45),
    -- A bank charge waived, or a reversal that nets to nothing. It is
    -- not money leaving.
    jsonb_build_object('transaction_date','2026-07-01','description','Nothing',
                       'amount',0),
    jsonb_build_object('transaction_date','2026-07-02','description','   ',
                       'amount',5,'reference','   ')));

  perform pg_temp.check_eq('money coming in is a deposit',
    (select transaction_type from public.bank_transactions
      where bank_account_id = v_bank and description = 'Money in'), 'deposit');
  perform pg_temp.check_eq('and money going out a withdrawal',
    (select transaction_type from public.bank_transactions
      where bank_account_id = v_bank and description = 'Money out'), 'withdrawal');
  perform pg_temp.check_eq('a line for nothing is not money leaving',
    (select transaction_type from public.bank_transactions
      where bank_account_id = v_bank and description = 'Nothing'), 'deposit');

  -- A column of spaces is an empty column, not a description of spaces.
  -- Stored as a blank it would defeat the duplicate key, which compares
  -- coalesce(description, '') -- and it would print as a blank line in
  -- the register rather than as one with nothing to say.
  perform pg_temp.check_eq('a description of spaces is no description',
    (select count(*) from public.bank_transactions
      where bank_account_id = v_bank and transaction_date = date '2026-07-02'
        and description is null and reference is null), 1);

  -- Every row of one import carries that import's batch, which is what
  -- lets a statement pasted into the wrong account be taken back out.
  perform pg_temp.check_eq('every line of the import carries its batch',
    (select count(*) from public.bank_transactions
      where bank_account_id = v_bank
        and import_batch_id = (r->>'batch_id')::uuid), 4);

  -- The sen. `round(amount, 2)` is EQUIVALENT -- bank_transactions.amount
  -- is numeric(18, 2) and rounds identically on the way in -- and is
  -- recorded here as the sixth equivalent mutant of this programme
  -- rather than removed: it is what makes the figure compared against
  -- the running balance the same figure that is stored.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-07-03','description','Interest',
                       'amount',10.567)));
  perform pg_temp.check_eq('a figure with more than sen on it is rounded',
    (select amount from public.bank_transactions
      where bank_account_id = v_bank and description = 'Interest'), 10.57);

  raise notice 'ok   bank statements: the fourteen a sweep found';
end $$;

-- ---------------------------------------------------------------------
-- `0716`: nothing in the books is not a difference
--
-- The screenshot this comes from: a Maybank statement for October 2025,
-- scanned and imported perfectly, against an account whose ledger
-- begins in January 2026. Book balance 0, statement 11,008.23, "out by
-- -11,008.23", and an explanation offering three causes -- an unmatched
-- line, a double entry, a charge the books have not heard of -- none of
-- which is a thing that happened. There was nothing in the books at all.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid; v_acct uuid; v_bank uuid; v_st jsonb; v_said text;
  v_cust uuid; v_rcp uuid; v_inv uuid;
begin
  v_org := pg_temp.br_org('Books After The Statement Sdn Bhd');
  v_bank := pg_temp.test_bank_account(
    v_org, 'Maybank current', 'current', 'MYR', 0, 0, '9001');
  v_acct := pg_temp.bank_gl(v_bank);

  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-02-10','description','Payment in',
                       'amount',300,'running_balance',300),
    jsonb_build_object('transaction_date','2026-02-20','description','Payment in',
                       'amount',200,'running_balance',500)));

  v_st := public.bank_reconciliation_status(v_bank, date '2026-02-28', 500);

  -- The figures the screen already had, unchanged.
  perform pg_temp.check_eq('an empty ledger holds nothing',
    (v_st->>'book_balance')::numeric, 0);
  perform pg_temp.check_eq('so the difference is the statement itself',
    (v_st->>'difference')::numeric, -500);
  perform pg_temp.check_eq('and every line is unmatched',
    (v_st->>'unmatched_lines')::numeric, 2);

  -- The two it did not have. A book balance of zero cannot tell
  -- "nothing posted" from "posted and netted off"; the count can.
  perform pg_temp.check_eq('nothing at all is posted to the account',
    (v_st->>'posted_entries')::numeric, 0);
  perform pg_temp.check_true('and the books have no start yet',
    v_st->>'books_start' is null);

  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-02-28', 500);
    raise exception 'FAIL: completed against an empty ledger';
  exception when sqlstate '23514' then
    v_said := SQLERRM;
  end;
  perform pg_temp.check_true(
    'the refusal says the books are empty, not that there is a difference',
    position('Nothing is posted' in v_said) > 0);
  perform pg_temp.check_true(
    'and it does not send somebody hunting a discrepancy',
    position('bury the difference' in v_said) = 0);

  -- Now the ledger exists, but it starts AFTER the statement -- which
  -- is the case that was reported, and the one worth naming a date for.
  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'C-900', 'Buyer', 'customer') returning id into v_cust;
  insert into public.sales_documents
    (org_id, doc_type, doc_no, doc_date, contact_id, currency, exchange_rate,
     subtotal, total_amount, balance_amount, status)
  values (v_org, 'invoice', 'INV-900', date '2026-05-01', v_cust, 'MYR', 1,
          700, 700, 700, 'draft')
  returning id into v_inv;
  insert into public.sales_document_lines
    (org_id, document_id, line_no, description, quantity, unit_price)
  values (v_org, v_inv, 1, 'Sale', 1, 700);
  perform public.post_sales_document(v_inv);
  insert into public.receipts
    (org_id, receipt_no, receipt_date, contact_id, amount, unapplied_amount,
     currency, exchange_rate, bank_account_id)
  values (v_org, 'RCP-900', date '2026-05-06', v_cust, 700, 700, 'MYR', 1, v_bank)
  returning id into v_rcp;
  insert into public.payment_allocations (org_id, receipt_id, invoice_id, amount)
  values (v_org, v_rcp, v_inv, 700);
  perform public.post_receipt(v_rcp);

  v_st := public.bank_reconciliation_status(v_bank, date '2026-02-28', 500);
  perform pg_temp.check_eq('still nothing posted by the statement date',
    (v_st->>'posted_entries')::numeric, 0);
  perform pg_temp.check_eq(
    'but the books now have a start, and it is after the statement',
    v_st->>'books_start', '2026-05-06');

  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-02-28', 500);
    raise exception 'FAIL: completed against books that start later';
  exception when sqlstate '23514' then
    v_said := SQLERRM;
  end;
  perform pg_temp.check_true('the refusal names the day the books start',
    position('2026-05-06' in v_said) > 0);

  -- And where there IS something posted by the statement date, this is
  -- an ordinary difference again and reads like one. Nothing about
  -- `0716` may weaken the refusal that `0085` exists for.
  v_st := public.bank_reconciliation_status(v_bank, date '2026-05-31', 500);
  perform pg_temp.check_true('the ledger is no longer empty',
    (v_st->>'posted_entries')::numeric > 0);

  begin
    perform public.complete_bank_reconciliation(v_bank, date '2026-05-31', 500);
    raise exception 'FAIL: completed a reconciliation that did not balance';
  exception when sqlstate '23514' then
    v_said := SQLERRM;
  end;
  perform pg_temp.check_true('a real difference is still refused as one',
    position('bury the difference' in v_said) > 0);

  raise notice 'ok   an empty ledger is named as one, not shown as a difference';
end $$;

-- ---------------------------------------------------------------------
-- `0717`: a statement line can become a posting
--
-- Before this, `suggest_bank_matches` could only offer documents that
-- were already posted, so a statement imported into an empty ledger had
-- nowhere to go: twenty-four lines, twenty-four answers of "Record the
-- receipt or payment first", and no way on that screen to record one.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid; v_gl uuid; v_bank uuid; v_card uuid; v_card_gl uuid;
  v_in uuid; v_out uuid; v_zero uuid; v_purchase uuid;
  v_sales uuid; v_rent uuid; v_group uuid; v_other_org uuid; v_theirs uuid;
  v_entry uuid; v_st jsonb; v_said text; v_rec uuid;
begin
  v_org := pg_temp.br_org('Nothing Posted Yet Sdn Bhd');
  -- `v_gl` is set from the bank account below, not looked up.
  select id into v_sales from public.accounts where org_id = v_org and code = '4100';
  select id into v_rent from public.accounts where org_id = v_org and code = '6200';
  select id into v_group from public.accounts where org_id = v_org and code = '4000';

  v_bank := pg_temp.test_bank_account(
    v_org, 'Maybank current', 'current', 'MYR', 0, 0, '7001');
  v_gl   := pg_temp.bank_gl(v_bank);

  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-02','description','Sale settled',
                       'amount',900,'running_balance',900),
    jsonb_build_object('transaction_date','2026-04-08','description','Office rent',
                       'amount',-400,'running_balance',500),
    jsonb_build_object('transaction_date','2026-04-09','description','Nil fee',
                       'amount',0,'running_balance',500)));

  select id into v_in from public.bank_transactions
   where bank_account_id = v_bank and amount = 900;
  select id into v_out from public.bank_transactions
   where bank_account_id = v_bank and amount = -400;
  select id into v_zero from public.bank_transactions
   where bank_account_id = v_bank and amount = 0;

  -- Money in: the bank is debited, the account chosen is credited.
  v_entry := public.post_bank_transaction(v_in, v_sales);
  perform pg_temp.check_eq('money in debits the bank',
    (select debit from public.gl_lines
      where entry_id = v_entry and account_id = v_gl), 900);
  perform pg_temp.check_eq('and credits the account chosen',
    (select credit from public.gl_lines
      where entry_id = v_entry and account_id = v_sales), 900);
  perform pg_temp.check_eq('the journal is filed as a bank transaction',
    (select source::text from public.gl_entries where id = v_entry),
    'bank_transaction');
  perform pg_temp.check_eq('and points back at the line it came from',
    (select source_id from public.gl_entries where id = v_entry), v_in);
  perform pg_temp.check_true('the line is matched to its own journal',
    (select matched_table = 'gl_entries' and matched_id = v_entry
        and gl_entry_id = v_entry and is_reconciled
       from public.bank_transactions where id = v_in));
  perform pg_temp.check_eq('it takes the date the money moved',
    (select entry_date from public.gl_entries where id = v_entry)::text,
    '2026-04-02');
  perform pg_temp.check_eq('and the line description where none is given',
    (select description from public.gl_entries where id = v_entry),
    'Sale settled');

  -- Money out: the other way round, on the same rule and no branch.
  v_entry := public.post_bank_transaction(v_out, v_rent, 'April rent');
  perform pg_temp.check_eq('money out credits the bank',
    (select credit from public.gl_lines
      where entry_id = v_entry and account_id = v_gl), 400);
  perform pg_temp.check_eq('and debits the account chosen',
    (select debit from public.gl_lines
      where entry_id = v_entry and account_id = v_rent), 400);
  perform pg_temp.check_eq('a description given is the one used',
    (select description from public.gl_entries where id = v_entry),
    'April rent');

  -- Which is the whole point: the reconciliation can now close.
  v_st := public.bank_reconciliation_status(v_bank, date '2026-04-30', 500);
  perform pg_temp.check_eq('the books now hold what the statement says',
    (v_st->>'book_balance')::numeric, 500);
  perform pg_temp.check_eq('with nothing the bank has not seen',
    (v_st->>'unpresented')::numeric, 0);
  perform pg_temp.check_eq('and no difference left',
    (v_st->>'difference')::numeric, 0);
  v_rec := public.complete_bank_reconciliation(v_bank, date '2026-04-30', 500);
  perform pg_temp.check_true('so it closes', v_rec is not null);
end $$;

do $$
declare
  v_org uuid; v_gl uuid; v_bank uuid; v_line uuid; v_second uuid;
  v_sales uuid; v_rent uuid; v_group uuid;
  v_other uuid; v_theirs uuid; v_entry uuid; v_said text;
begin
  v_org := pg_temp.br_org('Refusals Sdn Bhd');
  -- `v_gl` is set from the bank account below, not looked up.
  select id into v_sales from public.accounts where org_id = v_org and code = '4100';
  select id into v_group from public.accounts where org_id = v_org and code = '4000';
  v_bank := pg_temp.test_bank_account(
    v_org, 'Maybank current', 'current', 'MYR', 0, 0, '7002');
  v_gl   := pg_temp.bank_gl(v_bank);

  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-02','description','In',
                       'amount',100,'running_balance',100),
    jsonb_build_object('transaction_date','2026-04-03','description','Nil',
                       'amount',0,'running_balance',100)));
  select id into v_line from public.bank_transactions
   where bank_account_id = v_bank and amount = 100;
  select id into v_second from public.bank_transactions
   where bank_account_id = v_bank and amount = 0;

  begin
    perform public.post_bank_transaction(v_second, v_sales);
    raise exception 'FAIL: posted a line for nothing';
  exception when sqlstate '23514' then
    raise notice 'ok   a line for nothing has nothing to post';
  end;

  -- By its words, not by SQLSTATE alone. Since `0765` a guard on
  -- `gl_lines` refuses a line on a heading too, with the same 23514 --
  -- so with this function's own heading check removed the posting was
  -- still refused, one step later, and an assertion on the code alone
  -- went on passing. The 0946 re-sweep found the mutant alive.
  begin
    perform public.post_bank_transaction(v_line, v_group);
    raise exception 'FAIL: posted to a heading';
  exception when sqlstate '23514' then
    if sqlerrm not like '% is a heading, not an account postings can go to.%' then
      raise exception 'FAIL: a heading was refused, but not by post_bank_transaction: %', sqlerrm;
    end if;
    raise notice 'ok   a heading cannot receive a posting';
  end;

  begin
    perform public.post_bank_transaction(v_line, v_gl);
    raise exception 'FAIL: posted both sides to the bank itself';
  exception when sqlstate '23514' then
    raise notice 'ok   both sides on one account is refused';
  end;

  v_other := pg_temp.br_org('Somebody Else Sdn Bhd');
  select id into v_theirs from public.accounts where org_id = v_other and code = '4100';
  begin
    perform public.post_bank_transaction(v_line, v_theirs);
    raise exception 'FAIL: posted to another company account';
  exception when sqlstate 'P0002' then
    raise notice 'ok   another company''s account is not offered';
  end;

  -- One line, one posting. A second would double the figure.
  v_entry := public.post_bank_transaction(v_line, v_sales);
  begin
    perform public.post_bank_transaction(v_line, v_sales);
    raise exception 'FAIL: posted the same line twice';
  exception when sqlstate '23514' then
    raise notice 'ok   a line already matched cannot be posted again';
  end;

  -- ---------------------------------------------------------------
  -- Undo, which is where this would have rotted
  -- ---------------------------------------------------------------
  perform public.unmatch_bank_transaction(v_line);
  perform pg_temp.check_true('unmatching frees the line',
    (select not is_reconciled and gl_entry_id is null and matched_table is null
       from public.bank_transactions where id = v_line));
  perform pg_temp.check_eq('and the journal it made is reversed',
    (select count(*) from public.gl_entries
      where reversed_entry_id = v_entry and status = 'posted'), 1);
  perform pg_temp.check_eq('so the books are back where they were',
    (select coalesce(sum(l.debit - l.credit), 0) from public.gl_lines l
       join public.gl_entries e on e.id = l.entry_id
      where l.account_id = v_gl and e.status = 'posted'), 0);

  -- The failure this reversal exists for: undo, redo, and the figure
  -- would otherwise be in the books twice.
  perform public.post_bank_transaction(v_line, v_sales);
  perform pg_temp.check_eq('posting it again does not double it',
    (select coalesce(sum(l.debit - l.credit), 0) from public.gl_lines l
       join public.gl_entries e on e.id = l.entry_id
      where l.account_id = v_gl and e.status = 'posted'), 100);

  raise notice 'ok   a statement line posts once, and undoes cleanly';
end $$;

do $$
declare
  v_org uuid; v_gl uuid; v_card uuid; v_line uuid; v_entry uuid; v_buy uuid;
begin
  -- A card, whose figures `0712` stores negated so that one meaning of
  -- `amount` serves every account type. A purchase must RAISE what is
  -- owed, which on a liability is a credit.
  v_org := pg_temp.br_org('Card Holder Sdn Bhd');
  select id into v_gl from public.accounts where org_id = v_org and code = '2120';
  select id into v_buy from public.accounts where org_id = v_org and code = '5100';

  insert into public.bank_accounts
    (org_id, account_id, name, bank_name, account_number, account_type)
  values (v_org, v_gl, 'AmBank card', 'AmBank', '7003', 'credit_card')
  returning id into v_card;

  -- As printed on the statement: a purchase raising the balance owed.
  perform public.import_bank_transactions(v_card, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-04','description','Petrol',
                       'amount',150,'running_balance',150)));
  select id into v_line from public.bank_transactions where bank_account_id = v_card;
  perform pg_temp.check_eq('the card stores a purchase negated',
    (select amount from public.bank_transactions where id = v_line), -150);

  v_entry := public.post_bank_transaction(v_line, v_buy);
  perform pg_temp.check_eq('so a card purchase credits the card',
    (select credit from public.gl_lines
      where entry_id = v_entry and account_id = v_gl), 150);
  perform pg_temp.check_eq('and debits what was bought',
    (select debit from public.gl_lines
      where entry_id = v_entry and account_id = v_buy), 150);

  raise notice 'ok   a card purchase raises what is owed';
end $$;


-- ---------------------------------------------------------------------
-- The nine things a mutation sweep found nothing standing on
--
-- `scripts/mutation_targets.py` puts post_bank_transaction at the top
-- of forty-five money movers because only two files reach it, and the
-- sweep then killed 18 of 27 mutants across both. These are the other
-- nine, each with the mutant it exists to kill named beside it.
-- ---------------------------------------------------------------------
do $$
declare
  v_org   uuid;
  v_owner uuid;
  v_clerk uuid;
  v_bank  uuid; v_gl uuid;
  v_sales uuid; v_rent uuid; v_dead uuid;
  v_cust  uuid;
  v_cents uuid; v_ref uuid; v_blank uuid; v_bare uuid; v_shut uuid;
  v_entry uuid; v_msg text; v_rec uuid;
begin
  v_org   := pg_temp.br_org('Nine Gaps Sdn Bhd');
  v_owner := (select user_id from public.org_members
               where org_id = v_org and role = 'owner' limit 1);
  v_clerk := pg_temp.another_user('clerk@ninegaps.test');
  v_bank  := pg_temp.test_bank_account(
    v_org, 'Maybank current', 'current', 'MYR', 0, 0, '7004');
  v_gl    := pg_temp.bank_gl(v_bank);
  select id into v_sales from public.accounts where org_id = v_org and code = '4100';
  select id into v_rent  from public.accounts where org_id = v_org and code = '6200';

  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'C-9', 'Puan Salmah', 'customer') returning id into v_cust;

  -- A line with CENTS, a line with a REFERENCE, a line whose own
  -- description is blank, and one to shut a reconciliation over. Every
  -- other fixture in this file posts round hundreds with a description,
  -- which is why four of the nine mutants below had nothing to kill
  -- them.
  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-05-02','description','Odd sum',
                       'amount',123.45,'running_balance',123.45),
    jsonb_build_object('transaction_date','2026-05-03','description','Rent',
                       'reference','CHQ-80241','amount',-60,
                       'running_balance',63.45),
    jsonb_build_object('transaction_date','2026-05-04',
                       'amount',40,'running_balance',103.45),
    jsonb_build_object('transaction_date','2026-05-05','description','Shut me',
                       'amount',10,'running_balance',113.45),
    jsonb_build_object('transaction_date','2026-05-06','description','Not yours',
                       'amount',20,'running_balance',133.45)));
  select id into v_cents from public.bank_transactions
   where bank_account_id = v_bank and amount = 123.45;
  select id into v_ref   from public.bank_transactions
   where bank_account_id = v_bank and amount = -60;
  select id into v_bare  from public.bank_transactions
   where bank_account_id = v_bank and amount = 40;
  select id into v_shut  from public.bank_transactions
   where bank_account_id = v_bank and amount = 10;
  select id into v_blank from public.bank_transactions
   where bank_account_id = v_bank and amount = 20;

  -- 1. THE PERMISSION GUARD, which neither file asserted. A statement
  --    line posted straight to the ledger is a posting, and
  --    `app.can_post` is what says who may make one. Kills "anybody can
  --    post a statement line to the ledger".
  insert into public.org_members (org_id, user_id, role)
  values (v_org, v_clerk, 'purchaser');
  perform pg_temp.sign_in_as(v_clerk);
  begin
    perform public.post_bank_transaction(v_blank, v_sales);
    v_msg := null;
  exception when others then get stacked diagnostics v_msg = message_text;
  end;
  -- A caught exception unwinds the sign-in with it.
  perform pg_temp.sign_in_as(v_owner);
  -- The WHOLE message. A fragment would be satisfied by any of the four
  -- other guards above it that also say "privileges" somewhere.
  perform pg_temp.check_eq('somebody who may not post may not post a line',
    v_msg, 'Insufficient privileges');
  perform pg_temp.check_true('and the line is untouched',
    (select not is_reconciled and gl_entry_id is null
       from public.bank_transactions where id = v_blank));

  -- 2. THE CENTS. `round(t.amount, 2)` is a no-op on a numeric(18,2)
  --    column, so the boundary worth standing on is not the rounding
  --    but an amount that HAS cents to lose. Kills "the amount is
  --    rounded to whole ringgit, losing the cents".
  v_entry := public.post_bank_transaction(v_cents, v_sales);
  perform pg_temp.check_eq('a line with cents keeps them on the bank leg',
    (select debit from public.gl_lines
      where entry_id = v_entry and account_id = v_gl), 123.45);
  perform pg_temp.check_eq('and on the account chosen',
    (select credit from public.gl_lines
      where entry_id = v_entry and account_id = v_sales), 123.45);

  -- 3. THE REFERENCE. A cheque number off the statement is how a
  --    bookkeeper finds the journal again, and nothing read it back.
  --    Kills "the statement's own reference is not carried onto the
  --    journal".
  -- 4. THE CONTACT, on the chosen account's leg only -- the argument
  --    exists so an unmatched payment can still name who it was to.
  --    Kills "the contact is not recorded on the posting".
  v_entry := public.post_bank_transaction(
    v_ref, v_rent, 'April rent', v_cust);
  perform pg_temp.check_eq('the statement reference reaches the journal',
    (select reference from public.gl_entries where id = v_entry), 'CHQ-80241');
  perform pg_temp.check_eq('and the contact named reaches the line',
    (select contact_id from public.gl_lines
      where entry_id = v_entry and account_id = v_rent), v_cust);

  -- 5. WHEN it was reconciled. The stamp is what a reconciliation
  --    screen sorts and filters on, and a null one reads as never.
  --    Kills "WHEN the line was reconciled is not recorded".
  perform pg_temp.check_true('posting stamps when the line was reconciled',
    (select reconciled_at is not null
       from public.bank_transactions where id = v_ref));

  -- 6. A DESCRIPTION OF NOTHING BUT SPACES must fall through to the
  --    line's own, not be written as the journal's description. Kills
  --    "a description of nothing but spaces is used as the
  --    description".
  v_entry := public.post_bank_transaction(v_blank, v_sales, '   ');
  perform pg_temp.check_eq('spaces are not a description',
    (select description from public.gl_entries where id = v_entry),
    'Not yours');

  -- 7. A LINE WITH NO DESCRIPTION AT ALL -- which an MT940 import
  --    produces routinely -- falls to the literal. The third step of a
  --    three-step fallback, which every other fixture in this file
  --    skips by always giving the line a description. Kills "a line
  --    with no description of its own gets a null one".
  perform pg_temp.check_true('the imported line really has none',
    (select description is null
       from public.bank_transactions where id = v_bare));
  v_entry := public.post_bank_transaction(v_bare, v_sales);
  perform pg_temp.check_eq('so the journal says what it is',
    (select description from public.gl_entries where id = v_entry),
    'Bank statement line');
  perform pg_temp.check_eq('on both its legs',
    (select count(*) from public.gl_lines
      where entry_id = v_entry and description = 'Bank statement line'), 2);

  -- 8. A DELETED ACCOUNT is not an account. Soft-deleting is how this
  --    schema retires a code that has history, and the lookup's
  --    `deleted_at is null` is the only thing keeping it off the
  --    picker's results. Kills "a DELETED account is still offered to
  --    post against".
  insert into public.accounts
    (org_id, code, name, account_type, account_subtype, is_group, deleted_at)
  values (v_org, '4199', 'Retired sales code', 'revenue', 'sales',
          false, now())
  returning id into v_dead;
  perform pg_temp.check_refused(
    'a retired account cannot be posted to',
    format('select public.post_bank_transaction(%L, %L)', v_shut, v_dead),
    'No such account in this company.', 'P0002');

  -- 9. A LINE INSIDE A COMPLETED RECONCILIATION. The guard is FIRST in
  --    the body, ahead of the already-matched one, and both raise
  --    23514 -- so only the whole message tells them apart, and with
  --    the first one cut the second answers in its place. That is the
  --    shape this sweep keeps finding: two guards, one code, one
  --    fixture, and no way to say which fired.
  --
  --    `unmatch_bank_transaction` refuses a line in a closed
  --    reconciliation too, so there is no route to a line that is
  --    stamped with one and not matched. Both guards therefore always
  --    hold together here, which is exactly why the message matters.
  perform public.post_bank_transaction(v_shut, v_sales);
  v_rec := public.complete_bank_reconciliation(v_bank, date '2026-05-31',
    (select coalesce(sum(amount), 0) from public.bank_transactions
      where bank_account_id = v_bank and is_reconciled));
  perform pg_temp.check_true('the reconciliation closes', v_rec is not null);
  perform pg_temp.check_true('and stamps the line it closed over',
    (select reconciliation_id = v_rec
       from public.bank_transactions where id = v_shut));
  perform pg_temp.check_refused(
    'a line in a closed reconciliation cannot be posted again',
    format('select public.post_bank_transaction(%L, %L)', v_shut, v_rent),
    'That line belongs to a reconciliation that has been completed.',
    '23514');

  raise notice 'ok   nine gaps a mutation sweep found, now stood on';
end $$;



-- ---------------------------------------------------------------------
-- Closed only by closing it  (0761), and the rest rule by rule
--
-- `authenticated` could insert, update and delete `bank_reconciliations`
-- directly, so a "completed" reconciliation out by any amount could be
-- written without the function, and every real close before its date
-- refused. Now only the two functions write the table.
--
-- And a sweep of `complete_bank_reconciliation` (0716) left two
-- mutants: nothing asked it to close an account that is not there, and
-- no reconciliation still IN PROGRESS sat after the one being closed --
-- only a completed one may stand in the way.
-- ---------------------------------------------------------------------
do $$
declare
  v_owner uuid := pg_temp.test_user();
  v_org uuid; v_bank uuid; v_other uuid; v_rec uuid; v_role text; v_ok boolean;
begin
  v_org := pg_temp.test_org('Rekonsil Tertutup Sdn Bhd');
  perform public.create_fiscal_year(v_org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.sign_in_as(v_owner);
  v_bank := pg_temp.test_bank_account(v_org, 'Current account');
  v_other := pg_temp.test_bank_account(v_org, 'Second account');

  -- The table, directly, as the owner: nothing written.
  begin
    set local role authenticated;
    v_role := current_user;
    begin
      insert into public.bank_reconciliations
        (org_id, bank_account_id, statement_date, statement_balance,
         book_balance, difference, status, completed_at, completed_by)
      values (v_org, v_bank, date '2026-12-31', 99999, 0, 99999,
              'completed', now(), v_owner);
      v_ok := true;
    exception when insufficient_privilege then v_ok := false;
    end;
  end;
  reset role;
  perform pg_temp.check_true('the test ran under row level security',
    v_role = 'authenticated');
  perform pg_temp.check_true('a completed reconciliation cannot be written straight into the table',
    not v_ok);

  -- The control: the function closes, and what it closed cannot be
  -- edited or deleted round it either.
  perform pg_temp.sign_in_as(v_owner);
  v_rec := public.complete_bank_reconciliation(v_bank, date '2026-01-31', 0);
  -- EQUIVALENT, for the sweep of `complete_bank_reconciliation`: storing
  -- `p_statement_balance` without its `round(..., 2)`. The column is
  -- numeric(18,2) and rounds whatever it is given.
  perform pg_temp.check_true('while closing it the proper way works',
    v_rec is not null);
  begin
    set local role authenticated;
    begin
      update public.bank_reconciliations set statement_balance = 5
       where id = v_rec;
      v_ok := true;
    exception when insufficient_privilege then v_ok := false;
    end;
  end;
  reset role;
  perform pg_temp.check_true('nor can a closed one be rewritten', not v_ok);
  perform pg_temp.sign_in_as(v_owner);
  begin
    set local role authenticated;
    begin
      delete from public.bank_reconciliations where id = v_rec;
      v_ok := true;
    exception when insufficient_privilege then v_ok := false;
    end;
  end;
  reset role;
  perform pg_temp.check_true('or deleted round reopen''s rules', not v_ok);
  perform pg_temp.check_eq('and it is still there',
    (select count(*) from public.bank_reconciliations where id = v_rec), 1);

  -- An account that is not there.
  perform pg_temp.sign_in_as(v_owner);
  perform pg_temp.check_refused('an account that is not there is not reconciled',
    format('select public.complete_bank_reconciliation(%L, %L, 0)', gen_random_uuid(), date '2026-02-28'),
    '%not found%', 'P0002');

  -- One still in progress, later, does not stand in the way. Written as
  -- the table's owner: nothing a client can do makes one now.
  insert into public.bank_reconciliations
    (org_id, bank_account_id, statement_date, statement_balance,
     book_balance, difference, status)
  values (v_org, v_other, date '2026-12-31', 0, 0, 0, 'in_progress');
  perform pg_temp.sign_in_as(v_owner);
  perform pg_temp.check_true('a reconciliation still in progress later does not block this one',
    public.complete_bank_reconciliation(v_other, date '2026-03-31', 0) is not null);
  perform pg_temp.sign_out();
end $$;

-- =====================================================================
-- A statement line is matched to what went through its own account (`0772`)
--
-- Measured before `0772`: a company with a Maybank and a CIMB account
-- banked a receipt into Maybank, imported a CIMB line for the same sum,
-- and `match_bank_transaction` took the match -- CIMB then read nothing
-- unmatched and a difference it could not explain, and Maybank's own
-- line could no longer have the receipt ("already matched to another
-- line"). `suggest_bank_matches` offered exactly that pairing: it chose
-- by company, amount and date, never by account. Every block above has
-- ONE bank account, so the right account and any account were the same
-- row and nothing here could tell them apart.
--
-- Also the rules a mutation sweep of `match_bank_transaction`
-- (`mutants/match_bank_transaction.py`) found nothing standing on: a
-- line that does not exist, and another company's payment, expense or
-- journal -- each refused by the company filter with its own sentence,
-- and by a foreign key underneath it with somebody else's, which is why
-- the whole message is asserted.
-- =====================================================================
do $$
declare
  v_org uuid; v_them uuid; v_may uuid; v_cimb uuid; v_their_bank uuid;
  v_cust uuid; v_sup uuid; v_their_sup uuid; v_exp_acct uuid; v_their_acct uuid;
  v_rcp uuid; v_pay uuid; v_exp uuid; v_jv_may uuid; v_jv_none uuid; v_jv_cimb uuid;
  v_their_pay uuid; v_their_exp uuid; v_their_jv uuid;
  v_cimb_in uuid; v_may_in uuid; v_cimb_out uuid; v_may_out uuid;
  v_cimb_out2 uuid; v_may_out2 uuid; v_cimb_jv uuid;
begin
  v_them := pg_temp.sug_org('Syarikat Lain Bank Sdn Bhd');
  v_their_bank := pg_temp.test_bank_account(
    v_them, 'Their Maybank', 'current', 'MYR', 0, 0, '9999');
  insert into public.contacts (org_id, code, name, contact_type)
  values (v_them, 'S-T', 'Their supplier', 'supplier') returning id into v_their_sup;
  select id into v_their_acct from public.accounts
   where org_id = v_them and account_type = 'expense' and not is_group and is_active
   order by code limit 1;
  v_their_pay := pg_temp.sug_payment(v_them, v_their_bank, v_their_sup, 'PAY-T', 400,
    date '2026-03-05', 0);
  v_their_exp := pg_temp.sug_expense(v_them, v_their_bank, v_their_sup, v_their_acct,
    'EXP-T', 250, date '2026-03-05');
  v_their_jv := public.post_manual_journal(v_them, date '2026-03-06',
    jsonb_build_array(
      jsonb_build_object('account_id', pg_temp.bank_gl(v_their_bank), 'debit', 300, 'credit', 0),
      jsonb_build_object('account_id', (select id from public.accounts
                                         where org_id = v_them and code = '3100'),
                         'debit', 0, 'credit', 300)),
    'Their transfer');

  v_org := pg_temp.sug_org('Dua Bank Sdn Bhd');
  v_may := pg_temp.test_bank_account(v_org, 'Maybank current', 'current', 'MYR', 0, 0, '1111');
  v_cimb := pg_temp.test_bank_account(v_org, 'CIMB current', 'current', 'MYR', 0, 0, '2222');
  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'C-1', 'Pembeli', 'customer') returning id into v_cust;
  insert into public.contacts (org_id, code, name, contact_type)
  values (v_org, 'S-1', 'Pembekal', 'supplier') returning id into v_sup;
  select id into v_exp_acct from public.accounts
   where org_id = v_org and account_type = 'expense' and not is_group and is_active
   order by code limit 1;

  -- Everything through Maybank, and the same figures on both banks'
  -- statements, so amount, date and company cannot choose between them.
  v_rcp := pg_temp.sug_receipt(v_org, v_may, v_cust, 'RCP-M', 1000, date '2026-03-05', 0, true);
  v_pay := pg_temp.sug_payment(v_org, v_may, v_sup, 'PAY-M', 400, date '2026-03-05', 0);
  v_exp := pg_temp.sug_expense(v_org, v_may, v_sup, v_exp_acct, 'EXP-M', 250, date '2026-03-05');
  v_cimb_in   := pg_temp.sug_line(v_cimb, date '2026-03-06', 1000, 'CIMB in');
  v_may_in    := pg_temp.sug_line(v_may,  date '2026-03-06', 1000, 'MAY in');
  v_cimb_out  := pg_temp.sug_line(v_cimb, date '2026-03-06', -400, 'CIMB out');
  v_may_out   := pg_temp.sug_line(v_may,  date '2026-03-06', -400, 'MAY out');
  v_cimb_out2 := pg_temp.sug_line(v_cimb, date '2026-03-06', -250, 'CIMB out 2');
  v_may_out2  := pg_temp.sug_line(v_may,  date '2026-03-06', -250, 'MAY out 2');
  v_cimb_jv   := pg_temp.sug_line(v_cimb, date '2026-03-06', 300, 'CIMB journal');

  -- Offered on its own account and not on the other.
  perform pg_temp.check_eq('a Maybank receipt is not offered for a CIMB line',
    (select count(*)::integer from public.suggest_bank_matches(v_cimb_in) where source_id = v_rcp), 0);
  perform pg_temp.check_eq('and is for a Maybank one',
    (select count(*)::integer from public.suggest_bank_matches(v_may_in) where source_id = v_rcp), 1);
  perform pg_temp.check_eq('a Maybank supplier payment is not offered for a CIMB line',
    (select count(*)::integer from public.suggest_bank_matches(v_cimb_out) where source_id = v_pay), 0);
  perform pg_temp.check_eq('and is for a Maybank one',
    (select count(*)::integer from public.suggest_bank_matches(v_may_out) where source_id = v_pay), 1);
  perform pg_temp.check_eq('a Maybank expense is not offered for a CIMB line',
    (select count(*)::integer from public.suggest_bank_matches(v_cimb_out2) where source_id = v_exp), 0);
  perform pg_temp.check_eq('and is for a Maybank one',
    (select count(*)::integer from public.suggest_bank_matches(v_may_out2) where source_id = v_exp), 1);

  -- And refused when asked for by hand, saying where it went.
  perform pg_temp.check_refused('a CIMB line is not matched to a receipt banked into Maybank',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_in, 'receipts', v_rcp),
    'RCP-M went through Maybank current, not CIMB current. A statement line is matched to what passed through its own account.',
    '23514');
  perform pg_temp.check_refused('nor to a supplier payment made from Maybank',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_out, 'purchase_payments', v_pay),
    'PAY-M went through Maybank current, not CIMB current.%', '23514');
  perform pg_temp.check_refused('nor to an expense paid from Maybank',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_out2, 'expenses', v_exp),
    'EXP-M went through Maybank current, not CIMB current.%', '23514');

  v_jv_may := public.post_manual_journal(v_org, date '2026-03-06',
    jsonb_build_array(
      jsonb_build_object('account_id', pg_temp.bank_gl(v_may), 'debit', 300, 'credit', 0),
      jsonb_build_object('account_id', (select id from public.accounts
                                         where org_id = v_org and code = '3100'),
                         'debit', 0, 'credit', 300)),
    'Into Maybank');
  v_jv_none := public.post_manual_journal(v_org, date '2026-03-06',
    jsonb_build_array(
      jsonb_build_object('account_id', v_exp_acct, 'debit', 300, 'credit', 0),
      jsonb_build_object('account_id', (select id from public.accounts
                                         where org_id = v_org and code = '3100'),
                         'debit', 0, 'credit', 300)),
    'No bank in it');
  perform pg_temp.check_refused('nor to a journal on Maybank',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_jv, 'gl_entries', v_jv_may),
    (select entry_no from public.gl_entries where id = v_jv_may)
      || ' went through Maybank current, not CIMB current.%', '23514');
  perform pg_temp.check_refused('nor to one that touched no bank at all',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_jv, 'gl_entries', v_jv_none),
    (select entry_no from public.gl_entries where id = v_jv_none)
      || ' went through no bank account, not CIMB current.%', '23514');

  -- The half that says the rule is about the ACCOUNT, not a refusal of
  -- everything: Maybank's own line still takes the receipt the CIMB line
  -- was refused, and a journal on CIMB is matched to a CIMB line.
  perform public.match_bank_transaction(v_may_in, 'receipts', v_rcp);
  perform pg_temp.check_true('Maybank''s own line takes the receipt',
    (select is_reconciled and matched_id = v_rcp
       from public.bank_transactions where id = v_may_in));
  v_jv_cimb := public.post_manual_journal(v_org, date '2026-03-06',
    jsonb_build_array(
      jsonb_build_object('account_id', pg_temp.bank_gl(v_cimb), 'debit', 300, 'credit', 0),
      jsonb_build_object('account_id', (select id from public.accounts
                                         where org_id = v_org and code = '3100'),
                         'debit', 0, 'credit', 300)),
    'Into CIMB');
  perform public.match_bank_transaction(v_cimb_jv, 'gl_entries', v_jv_cimb);
  perform pg_temp.check_true('and a journal on CIMB is matched to a CIMB line',
    (select is_reconciled and gl_entry_id = v_jv_cimb
       from public.bank_transactions where id = v_cimb_jv));

  -- The sweep's survivors.
  perform pg_temp.check_refused('a statement line that does not exist is said so',
    format('select public.match_bank_transaction(%L, %L, %L)', gen_random_uuid(), 'receipts', v_rcp),
    'Statement line % not found', 'P0002');
  perform pg_temp.check_refused('another company''s supplier payment is not found here',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_out, 'purchase_payments', v_their_pay),
    'Nothing posted found in purchase_payments with id ' || v_their_pay || ' for this organization.',
    'P0002');
  perform pg_temp.check_refused('nor its expense',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_out2, 'expenses', v_their_exp),
    'Nothing posted found in expenses with id ' || v_their_exp || ' for this organization.',
    'P0002');
  perform pg_temp.check_refused('nor its journal',
    format('select public.match_bank_transaction(%L, %L, %L)', v_cimb_out, 'gl_entries', v_their_jv),
    'Nothing posted found in gl_entries with id ' || v_their_jv || ' for this organization.',
    'P0002');
  perform pg_temp.sign_out();
end $$;

-- ---------------------------------------------------------------------
-- Letting go of a match, rule by rule  (`unmatch_bank_transaction`, 0717)
--
-- The file unmatched two lines: one closed into a reconciliation, which
-- is refused, and one that had posted its own journal, which is
-- reversed. It never let go of a RECEIPT -- so an unmatch that reversed
-- whatever entry the line pointed at, the receipt's own posting
-- included, passed -- and never asked on what date the reversal fell,
-- or what happens to a journal somebody had already reversed by hand.
--
-- Two mutants are equivalent and say so in their file: an entry a
-- line made can be held by no other line while it stands (the match
-- refuses a document already matched), and nothing in the schema moves
-- a posted entry to draft or void.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Unmatch Rules Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_sales uuid;
  v_l1 uuid; v_l2 uuid; v_l3 uuid;
  v_rentry uuid; v_e2 uuid; v_e3 uuid;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);
  select id into v_sales from public.accounts where org_id = v_org and code = '4100';
  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-03-06','description','Transfer in',
                       'reference','RCP-1','amount',1000),
    jsonb_build_object('transaction_date','2026-04-02','description','Cash sale',
                       'amount',250),
    jsonb_build_object('transaction_date','2026-04-05','description','Counter sale',
                       'amount',70)));
  select id into v_l1 from public.bank_transactions where bank_account_id = v_bank and amount = 1000;
  select id into v_l2 from public.bank_transactions where bank_account_id = v_bank and amount = 250;
  select id into v_l3 from public.bank_transactions where bank_account_id = v_bank and amount = 70;

  perform pg_temp.check_refused('unmatching a line that does not exist is said so',
    format('select public.unmatch_bank_transaction(%L)', gen_random_uuid()),
    'Statement line % not found', 'P0002');
  perform public.match_bank_transaction(v_l1, 'receipts', v_rcp);
  perform pg_temp.sign_in_as(pg_temp.another_user('unmatcher@bankrec.test'));
  perform pg_temp.check_refused('a stranger does not undo this company''s matches',
    format('select public.unmatch_bank_transaction(%L)', v_l1),
    'Insufficient privileges', '42501');
  perform pg_temp.sign_in_as(pg_temp.test_user());

  -- A receipt's posting is the receipt's. Letting go of the match lets
  -- go of the match; the money still came in.
  select gl_entry_id into v_rentry from public.bank_transactions where id = v_l1;
  perform public.unmatch_bank_transaction(v_l1);
  perform pg_temp.check_true('a matched receipt has a posting of its own',
    v_rentry is not null);
  perform pg_temp.check_eq('unmatching it does not reverse the receipt''s posting',
    (select count(*) from public.gl_entries where reversed_entry_id = v_rentry), 0);
  perform pg_temp.check_true('the line forgets which receipt it was',
    (select matched_id is null from public.bank_transactions where id = v_l1));
  perform pg_temp.check_true('and when it was ticked',
    (select reconciled_at is null from public.bank_transactions where id = v_l1));

  -- A line's own journal comes out on the line's own date: the bank
  -- moved the money then, and a reversal dated the day somebody clicked
  -- would leave the account wrong for every day in between.
  v_e2 := public.post_bank_transaction(v_l2, v_sales);
  perform public.unmatch_bank_transaction(v_l2);
  perform pg_temp.check_true('the journal a line made is reversed on the line''s date',
    (select entry_date from public.gl_entries
      where reversed_entry_id = v_e2 and status = 'posted') = date '2026-04-02');

  -- Already put right by hand: the unmatch detaches and leaves it,
  -- rather than refusing over something nobody needs to do again.
  v_e3 := public.post_bank_transaction(v_l3, v_sales);
  perform public.reverse_gl_entry(v_e3, date '2026-04-05');
  perform public.unmatch_bank_transaction(v_l3);
  perform pg_temp.check_eq('a journal reversed by hand is not reversed twice',
    (select count(*) from public.gl_entries where reversed_entry_id = v_e3), 1);
  perform pg_temp.check_true('and the line is let go all the same',
    (select matched_table is null and gl_entry_id is null
       from public.bank_transactions where id = v_l3));
end $$;

-- ---------------------------------------------------------------------
-- Reopening, rule by rule  (`reopen_bank_reconciliation`, 0157)
--
-- The file reopened the latest reconciliation of a company's only bank
-- account and refused an earlier one under a later. With one account,
-- "a later one on this account" and "a later one anywhere" were the
-- same row; and it never reopened a later one with an earlier one
-- standing. The guard that a later one must be COMPLETED is equivalent:
-- only `complete_bank_reconciliation` writes the table, always
-- completed, and production holds no reconciliation of any status.
-- Releasing the lines is equivalent too: the foreign key sets
-- `reconciliation_id` null when the reconciliation is deleted.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Reopen Rules Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_line uuid; v_cimb uuid;
  v_mar uuid; v_apr uuid;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);
  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-03-06','description','Transfer in',
                       'reference','RCP-1','amount',1000)));
  select id into v_line from public.bank_transactions where bank_account_id = v_bank;
  perform public.match_bank_transaction(v_line, 'receipts', v_rcp);
  v_mar := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);

  perform pg_temp.check_refused('reopening a reconciliation that does not exist is said so',
    format('select public.reopen_bank_reconciliation(%L)', gen_random_uuid()),
    'Reconciliation % not found', 'P0002');
  perform pg_temp.sign_in_as(pg_temp.another_user('reopener@bankrec.test'));
  perform pg_temp.check_refused('a stranger does not reopen this company''s reconciliation',
    format('select public.reopen_bank_reconciliation(%L)', v_mar),
    'Insufficient privileges', '42501');
  perform pg_temp.sign_in_as(pg_temp.test_user());

  -- Another account reconciled further does not hold this one back.
  v_cimb := pg_temp.test_bank_account(
    v_org, 'CIMB current', 'current', 'MYR', 0, 0, '5678');
  perform public.complete_bank_reconciliation(v_cimb, date '2026-04-30', 0);
  perform public.reopen_bank_reconciliation(v_mar);
  perform pg_temp.check_eq('another account''s later reconciliation does not block a reopen',
    (select count(*) from public.bank_reconciliations where id = v_mar), 0);

  -- And an earlier one never blocks a later: reopening the latest is
  -- the ordinary way back.
  v_mar := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);
  v_apr := public.complete_bank_reconciliation(v_bank, date '2026-04-30', 1000);
  perform public.reopen_bank_reconciliation(v_apr);
  perform pg_temp.check_eq('the latest is reopened with an earlier one standing',
    (select count(*) from public.bank_reconciliations where id = v_apr), 0);
  perform pg_temp.check_eq('and the earlier one stays',
    (select count(*) from public.bank_reconciliations where id = v_mar), 1);
end $$;

-- ---------------------------------------------------------------------
-- The lines are the functions' too  (0808)
--
-- `0761` closed the reconciliations; their lines stayed writable, and a
-- reconciled line with its `reconciliation_id` cleared by hand came
-- free of a reconciliation still 'completed' -- the silent reopen
-- `0761` was written against, by the other table. Asked as the owner,
-- with the role `authenticated`.
-- ---------------------------------------------------------------------
do $$
declare
  v_org uuid := pg_temp.br_org('Baris Bank Sdn Bhd');
  v_bank uuid; v_rcp uuid; v_line uuid; v_mar uuid; r jsonb;
begin
  select bank_id, receipt_id into v_bank, v_rcp
    from pg_temp.bank_with_receipt(v_org, 1000);
  perform public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-03-06','description','Transfer in',
                       'reference','RCP-1','amount',1000)));
  select id into v_line from public.bank_transactions where bank_account_id = v_bank;
  perform public.match_bank_transaction(v_line, 'receipts', v_rcp);
  v_mar := public.complete_bank_reconciliation(v_bank, date '2026-03-31', 1000);

  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
  set local role authenticated;
  perform pg_temp.check_eq('the owner asks as a client', current_user::text, 'authenticated');

  perform pg_temp.check_eq('a member still reads the lines',
    (select count(*)::integer from public.bank_transactions where bank_account_id = v_bank), 1);
  perform pg_temp.check_refused('a line is not written into the statement by hand',
    format($q$insert into public.bank_transactions
                (org_id, bank_account_id, transaction_date, amount)
              values (%L, %L, date '2026-03-07', 5000)$q$, v_org, v_bank),
    'permission denied for table bank_transactions', '42501');
  perform pg_temp.check_refused('nor a reconciled line freed of its reconciliation',
    format('update public.bank_transactions set reconciliation_id = null, is_reconciled = false where id = %L',
           v_line),
    'permission denied for table bank_transactions', '42501');
  perform pg_temp.check_refused('nor its amount rewritten',
    format('update public.bank_transactions set amount = 1 where id = %L', v_line),
    'permission denied for table bank_transactions', '42501');
  perform pg_temp.check_refused('nor deleted',
    format('delete from public.bank_transactions where id = %L', v_line),
    'permission denied for table bank_transactions', '42501');
  perform pg_temp.check_refused('so it still cannot be unmatched',
    format('select public.unmatch_bank_transaction(%L)', v_line),
    'That line belongs to a reconciliation that has been completed.', '23514');
  perform pg_temp.check_eq('and March still agrees',
    (public.bank_reconciliation_status(v_bank, date '2026-03-31', 1000)->>'difference')::numeric, 0);

  -- The functions are the road, and still run for a client.
  r := public.import_bank_transactions(v_bank, jsonb_build_array(
    jsonb_build_object('transaction_date','2026-04-02','description','Charges','amount',-12)));
  perform pg_temp.check_eq('a client imports a statement through the function',
    (r->>'imported')::numeric, 1);
  perform public.reopen_bank_reconciliation(v_mar);
  perform pg_temp.check_true('and reopens March through its function, which frees the line',
    (select reconciliation_id is null from public.bank_transactions where id = v_line));
  reset role;

  perform pg_temp.check_eq('no write policy is left on the lines',
    (select count(*)::integer from pg_policies
      where schemaname = 'public' and tablename = 'bank_transactions'
        and cmd <> 'SELECT'), 0);
end $$;

rollback;
