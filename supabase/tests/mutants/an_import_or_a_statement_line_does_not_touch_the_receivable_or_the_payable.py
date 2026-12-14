# Mutants for 0946 -- the journal importer, a statement line and a
# bank rule are refused a receivable or payable control account.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0946_an_import_or_a_statement_line_does_not_touch_the_receivable_or_the_payable.sql \
#       supabase/tests/an_import_or_a_statement_line_does_not_touch_the_receivable_or_the_payable.sql \
#       supabase/tests/mutants/an_import_or_a_statement_line_does_not_touch_the_receivable_or_the_payable.py
#
# The "by number" mutants are why the file uses a receivable of the
# customer's own, 1215, on all three doors: with only 1210 and 2110 in
# play, a rule written against the two codes passes everything.

V = 'validate_journal_rows'
B = 'post_bank_transaction'
R = 'a_bank_rule_keeps_off_control_accounts'

V_RULE = ("    elsif v_acct.account_subtype in ('accounts_receivable',  -- 0946\n"
          "                                     'accounts_payable') then  -- 0946\n")
B_RULE = ("  if v_acct.account_subtype in ('accounts_receivable',  -- 0946\n"
          "                                'accounts_payable') then  -- 0946\n")
R_RULE = "  if v_acct.account_subtype in ('accounts_receivable', 'accounts_payable') then\n"

m('the importer: the receivable is not a control account',
  V, V_RULE, "    elsif v_acct.account_subtype in ('accounts_payable') then  -- receivable open\n",
  '-- receivable open')
m('the importer: the payable is not a control account',
  V, V_RULE, "    elsif v_acct.account_subtype in ('accounts_receivable') then  -- payable open\n",
  '-- payable open')
m('the importer: only 1210 and 2110',
  V, V_RULE, "    elsif v_account in ('1210', '2110') then  -- by number\n", '-- by number')
m('the importer does not ask',
  V, V_RULE, "    elsif false then  -- not asked\n", '-- not asked')

m('a statement line: the receivable is not a control account',
  B, B_RULE, "  if v_acct.account_subtype in ('accounts_payable') then  -- receivable open\n",
  '-- receivable open')
m('a statement line: the payable is not a control account',
  B, B_RULE, "  if v_acct.account_subtype in ('accounts_receivable') then  -- payable open\n",
  '-- payable open')
m('a statement line: only 1210 and 2110',
  B, B_RULE, "  if v_acct.code in ('1210', '2110') then  -- by number\n", '-- by number')
m('a statement line is not asked',
  B, B_RULE, "  if false then  -- not asked\n", '-- not asked')

m('a bank rule: the receivable is not a control account',
  R, R_RULE, "  if v_acct.account_subtype in ('accounts_payable') then  -- receivable open\n",
  '-- receivable open')
m('a bank rule: the payable is not a control account',
  R, R_RULE, "  if v_acct.account_subtype in ('accounts_receivable') then  -- payable open\n",
  '-- payable open')
m('a bank rule: only 1210 and 2110',
  R, R_RULE, "  if v_acct.code in ('1210', '2110') then  -- by number\n", '-- by number')
m('a bank rule is not asked',
  R, R_RULE, "  if false then  -- not asked\n", '-- not asked')
m('a bank rule the trigger lets through is dropped',
  R, "  return new;\n", "  return null;  -- dropped\n", '-- dropped')

m('CONTROL: a comment in the statement line',
  B, "  -- 0946. A customer's money is a receipt and a supplier's a payment;\n",
  "  -- 0946. A customer's money is a receipt and a supplier's a payment; (control)\n",
  '(control)')
