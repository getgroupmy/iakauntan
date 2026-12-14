# Mutants for 0948 -- the revaluation and its preview restate what the
# aged listings say was owed on their day.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0948_a_revaluation_restates_what_was_owed_on_its_day.sql \
#       supabase/tests/a_revaluation_restates_what_was_owed_on_its_day.sql \
#       supabase/tests/mutants/a_revaluation_restates_what_was_owed_on_its_day.py
#
# then `mutants/fx_revaluation.py` against fx_shapes.sql, which owns the
# currency filter: a ringgit invoice carrying a stray rate is the only
# row that filter keeps out with any effect, and that fixture is there.
#
# Which documents count, and what was settled by when, is the aged
# listings' business since 0948 and is swept in `report_ar_aging.py`
# and `report_ap_aging.py`.

F = 'revalue_foreign_balances'
P = 'fx_revaluation_preview'

AR_READ = "        from public.report_ar_aging(p_org_id, p_as_at) g  -- 0948\n"
AP_READ = "        from public.report_ap_aging(p_org_id, p_as_at) g  -- 0948\n"

m('the receivables are read as owed today',
  F, AR_READ, "        from public.report_ar_aging(p_org_id, app.today()) g  -- read on another day\n", '-- read on another day')
m('the payables are read as owed today',
  F, AP_READ, "        from public.report_ap_aging(p_org_id, app.today()) g  -- read on another day\n", '-- read on another day')
m('a payable is signed as a receivable',
  F, "             -g.outstanding, -g.base_outstanding  -- 0948\n",
  "             g.outstanding, g.base_outstanding  -- as receivable\n", '-- as receivable')
m('the booked figure is the foreign amount',
  F, "             g.outstanding as amount, g.base_outstanding as booked  -- 0948\n",
  "             g.outstanding as amount, g.outstanding as booked  -- foreign\n", '-- foreign')
m('the booked figure is added, not taken off',
  F, "             - sum(i.booked) as diff  -- 0948\n",
  "             + sum(i.booked) as diff  -- added\n", '-- added')

m('the preview reads the receivables as owed today',
  P, "      from public.report_ar_aging(p_org_id, p_as_at) g  -- 0948\n",
  "      from public.report_ar_aging(p_org_id, app.today()) g  -- read on another day\n", '-- read on another day')
m('the preview reads the payables as owed today',
  P, "      from public.report_ap_aging(p_org_id, p_as_at) g  -- 0948\n",
  "      from public.report_ap_aging(p_org_id, app.today()) g  -- read on another day\n", '-- read on another day')
m('the preview signs a payable as a receivable',
  P, "    select g.currency, -g.outstanding, -g.base_outstanding  -- 0948\n",
  "    select g.currency, g.outstanding, g.base_outstanding  -- as receivable\n", '-- as receivable')
m('the preview books the foreign amount',
  P, "    select g.currency, g.outstanding as amount, g.base_outstanding as booked  -- 0948\n",
  "    select g.currency, g.outstanding as amount, g.outstanding as booked  -- foreign\n", '-- foreign')

m('CONTROL: a comment in the preview',
  P, "  -- 0948. The same items the revaluation itself restates: what the aged\n",
  "  -- 0948. The same items the revaluation itself restates: what the aged (control)\n",
  '(control)')
