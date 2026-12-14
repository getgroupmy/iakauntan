# Mutants for 0945 -- a manual journal and a recurring journal's
# template are refused a receivable or payable control account.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0945_a_hand_journal_does_not_touch_the_receivable_or_the_payable.sql \
#       supabase/tests/a_hand_journal_does_not_touch_the_receivable_or_the_payable.sql \
#       supabase/tests/mutants/a_hand_journal_does_not_touch_the_receivable_or_the_payable.py
#
# Not here: the `jsonb_typeof` guard in `app.control_account_in`. The
# manual journal refuses a non-array before it gets there, and a
# template with no lines has nothing to name either way.

H = 'control_account_in'

m('the receivable is not a control account',
  H, "   where a.account_subtype in ('accounts_receivable', 'accounts_payable')\n",
  "   where a.account_subtype in ('accounts_payable')  -- receivable open\n", '-- receivable open')
m('the payable is not a control account',
  H, "   where a.account_subtype in ('accounts_receivable', 'accounts_payable')\n",
  "   where a.account_subtype in ('accounts_receivable')  -- payable open\n", '-- payable open')
m('only 1210 and 2110 are control accounts',
  H, "   where a.account_subtype in ('accounts_receivable', 'accounts_payable')\n",
  "   where a.code in ('1210', '2110')  -- by number\n", '-- by number')
m('the manual journal does not ask',
  'post_manual_journal', "  if v_ctrl is not null then\n    raise exception '%', v_ctrl using errcode = '23514';\n  end if;\n\n",
  "  if false then  -- not asked\n    raise exception '%', v_ctrl using errcode = '23514';\n  end if;\n\n", '-- not asked')
m('the recurring template is not asked',
  'a_recurring_journal_keeps_off_control_accounts', "  if v_ctrl is not null then\n",
  "  if false then  -- not asked\n", '-- not asked')
m('CONTROL: a comment in the manual journal',
  'post_manual_journal', "  -- documents say, and the aged listings add up to them.\n",
  "  -- documents say, and the aged listings add up to them. (control)\n", '(control)')
