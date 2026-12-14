# Mutants for 0947 -- a revaluation is undone the next day, a rerun
# posts only the difference from what stands on its day, and the aged
# listings carry the revaluation on that day.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0947_a_revaluation_is_undone_the_next_day.sql \
#       supabase/tests/a_revaluation_is_undone_the_next_day.sql \
#       supabase/tests/mutants/a_revaluation_is_undone_the_next_day.py
#
# Not here: `e.status = 'posted'` in the three ledger reads. This schema
# has no function that unposts a journal -- the undo everywhere is
# another reversal -- so no row it could drop exists.

F = 'revalue_foreign_balances'
AR = 'report_ar_aging'
AP = 'report_ap_aging'

# -- the reversal ------------------------------------------------------
m('not undone at all',
  F, "  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at + 1);  -- 0947\n",
  "  -- not undone\n", '-- not undone')
m('undone on its own day',
  F, "  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at + 1);  -- 0947\n",
  "  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at);  -- same day\n", '-- same day')
m('undone two days later',
  F, "  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at + 1);  -- 0947\n",
  "  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at + 2);  -- two days\n", '-- two days')

# -- what already stands on the day ------------------------------------
m('a rerun ignores what stands',
  F, "       and l.contact_id is not null  -- 0947\n     group by l.account_id, l.contact_id  -- 0947\n",
  "       and false  -- ignored\n     group by l.account_id, l.contact_id  -- 0947\n", '-- ignored')
m('what stands is added, not taken off',
  F, "           -sum(l.debit - l.credit) as diff  -- 0947\n",
  "           sum(l.debit - l.credit) as diff  -- added\n", '-- added')
m('what stands is read on every day, not up to this one',
  F, "       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947\n       and l.contact_id is not null  -- 0947\n     group by l.account_id, l.contact_id  -- 0947\n",
  "       and e.status = 'posted'  -- any day\n       and l.contact_id is not null  -- 0947\n     group by l.account_id, l.contact_id  -- 0947\n", '-- any day')
m('the taking-off line is on the wrong side',
  F, "      'debit', greatest(r.diff, 0), 'credit', greatest(-r.diff, 0),  -- 0947\n",
  "      'debit', greatest(-r.diff, 0), 'credit', greatest(r.diff, 0),  -- wrong side\n", '-- wrong side')
m('a rerun at the same rates posts anyway',
  F, "  if not exists (  -- 0947\n    select 1 from jsonb_array_elements(v_entries) x  -- 0947\n",
  "  if false and not exists (  -- posts anyway\n    select 1 from jsonb_array_elements(v_entries) x  -- 0947\n", '-- posts anyway')

# -- the next day's period ---------------------------------------------
m('the next day is not asked about',
  F, "  if v_next is null or not exists (  -- 0947\n",
  "  if false and not exists (  -- not asked\n", '-- not asked')
m('a closed next day is good enough',
  F, "     where fp.id = v_next and fp.status = 'open')  -- 0947\n",
  "     where fp.id = v_next)  -- closed is fine\n", '-- closed is fine')

# -- the aged receivables ----------------------------------------------
m('the receivables listing has no revaluation line',
  AR, "       and a.account_subtype = 'accounts_receivable'  -- 0947\n",
  "       and false  -- no line\n", '-- no line')
m('the receivables line counts revaluations of every day',
  AR, "       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947\n",
  "       and e.status = 'posted'  -- any day\n", '-- any day')
m('the receivables line reads the payable',
  AR, "       and a.account_subtype = 'accounts_receivable'  -- 0947\n",
  "       and a.account_subtype = 'accounts_payable'  -- other side\n", '-- other side')
m('the receivables line has the wrong sign',
  AR, "           sum(l.debit - l.credit)  -- 0947\n",
  "           sum(l.credit - l.debit)  -- wrong sign\n", '-- wrong sign')
m('the receivables line reads every journal on the receivable',
  AR, "     where e.org_id = p_org_id and e.source = 'fx_revaluation'  -- 0947\n",
  "     where e.org_id = p_org_id  -- every journal\n", '-- every journal')

# -- the aged payables -------------------------------------------------
m('the payables listing has no revaluation line',
  AP, "       and a.account_subtype = 'accounts_payable'  -- 0947\n",
  "       and false  -- no line\n", '-- no line')
m('the payables line counts revaluations of every day',
  AP, "       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947\n",
  "       and e.status = 'posted'  -- any day\n", '-- any day')
m('the payables line has the wrong sign',
  AP, "           sum(l.credit - l.debit)  -- 0947\n",
  "           sum(l.debit - l.credit)  -- wrong sign\n", '-- wrong sign')

m('CONTROL: a comment in the revaluation',
  F, "  -- 0947. Undone the next day, so the day after this one is measured\n",
  "  -- 0947. Undone the next day, so the day after this one is measured (control)\n", '(control)')
