# Mutants for public.revalue_foreign_balances -- the month-end
# retranslation of every foreign receivable and payable at the closing
# rate, with the standing adjustment reversed first and the gain and
# loss stated separately.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0739_thirty_nine_defaults_on_the_wrong_clock.sql \
#       supabase/tests/fx_shapes.sql \
#       supabase/tests/mutants/fx_revaluation.py
#
# AND SINCE 0949, "RINGGIT invoices are retranslated too" is EQUIVALENT:
# the one row it could ever move was a ringgit document carrying a stray
# rate, which 0949 refuses at the table; a ringgit row at one is
# restated at one. `fx_shapes.sql` section 7 asserts the refusal now.
#
# AGAIN, 14 December, against 0948 (the items are the aged listings'
# foreign rows on the day). Ten mutants of the old item query are gone
# from this file, each replaced by a line saying where it is swept now:
# which documents count, and what was settled by when, is the listings'
# business. Three were re-anchored on the new text -- the ringgit filter,
# the closing rate, the nil-difference `having`. Across fx_shapes.sql,
# fx_revaluation.sql, exchange_rate_feed.sql, reversal.sql and the 0947
# and 0948 files: 21 of 23 killed, the same two equivalent, the control
# alive.
#
# RE-RUN, 14 December, against 0947 (a revaluation is undone the next
# day; a run posts only the difference from what stands on its day):
# across fx_shapes.sql, fx_revaluation.sql, exchange_rate_feed.sql,
# reversal.sql and a_revaluation_is_undone_the_next_day.sql, 31 of 33
# killed and the control alive. Two equivalent: "the OLDEST is reversed",
# as below; and now "a run that found nothing to revalue posts an empty
# journal", because 0947's own check -- nothing left to move on any
# control-account line, so return -- comes after it and catches every
# empty run first. The two anchors on the standing-revaluation lookup
# carry their next line now, as 0947's ledger read has the same first
# one. That lookup only ever finds a revaluation posted before 0947,
# which `fx_shapes.sql` 5a and 7 now write by hand.
#
# then again against `fx_revaluation.sql`, `exchange_rate_feed.sql` and
# `reversal.sql`.
#
# RESULT, 5 October: 34 mutants (33 plus a control). 22 killed on
# `fx_shapes.sql` and 12 survived; 32 of 33 across all four files, with
# one proven EQUIVALENT. The control lived.
#
# AMENDED THE SAME EVENING. The harness's new pre-flight found that the
# mutant "ANOTHER COMPANY's invoices are retranslated" matched its
# anchor TWICE -- this function's sales and purchase blocks have
# character-for-character identical `where` clauses -- so it dropped the
# org scope from BOTH, and a double mutant's kill proves neither half on
# its own. Its anchor now carries `from public.sales_documents d`, which
# only the sales block has.
#
# THE PURCHASE SIDE ALREADY HAD ITS OWN MUTANT, further down: "ANOTHER
# COMPANY's bills are retranslated", whose anchor runs on through
# `and d.status <> 'void'` and so matches the purchase block alone. A
# first attempt at this amendment added a second purchase mutant
# alongside it, having asserted in a commit message that the purchase
# side had none -- which was simply untrue, and the duplicate has been
# removed. So the double anchor left the SALES scope resting on evidence
# the purchase block could have supplied; it did not leave the purchase
# scope unmeasured.
#
# RE-MEASURED against `fx_shapes.sql` with the anchors separated: both
# die on their own, so each side's org scope really is asserted. That
# file alone kills 28 of 33, and the six that survive it are the ones
# the other three files take -- the empty run and the netting in
# `fx_revaluation.sql`, and three about WHICH prior entry is undone in
# `reversal.sql`. THE UNION HAS NOT BEEN RE-RUN across all four; the
# figure at the top of this header predates the split and should be
# replaced by whoever next sweeps the whole set.
#
#   fx_shapes.sql         kills 22, then 32
#   fx_revaluation.sql    kills the empty run and the netting
#   reversal.sql          kills three about WHICH prior entry is undone
#   exchange_rate_feed.sql kills nothing new
#
# THE FINDING WORTH MORE THAN THE REST: a VOID SALES INVOICE is excluded
# and asserted; a VOID BILL is excluded and NOT. The two halves of the
# union have six conjuncts each and `fx_shapes.sql` had built the full
# set of negatives for the sales side only -- a ringgit invoice, a
# settled one, an unposted one, a voided one -- so the purchase side's
# `d.status <> 'void'` had nothing on the other side of it. Six rules
# asserted on one half of a symmetric query and one of them unasserted
# on the other is the commonest shape there is for a union, and the only
# way to see it is to mutate each half separately. A 9,000-dollar void
# bill is now in the fixture.
#
# The rest were the date boundary (every invoice in the file is dated
# the 15th and valued on the 31st, so nothing landed ON the valuation
# day -- and an invoice raised on the last day of the month is the
# ordinary close), a deleted invoice, the contact on each of the two
# revaluation legs, and the org scope on the lookup that picks which
# prior revaluation to reverse -- made observable by another company
# whose standing adjustment is dated LATER, so it sorts first the
# moment the scope is gone.
#
# Two things make this the densest function swept so far. The SELECTION
# is a union of two queries with six conjuncts each, and the sign of the
# payable half is inverted inside the select so that one rule downstream
# ("a positive difference is a gain") serves both -- which the function's
# own comment says in those words. A mutation to that inversion keeps
# the journal balanced and turns every payable gain into a loss.
#
# And it REVERSES ITS OWN PREVIOUS RUN before measuring, so there are
# two journals in play on every run after the first. A fixture that
# revalues once cannot see any of the five conjuncts that pick which
# prior entry to undo.

m("anybody can revalue the foreign balances",
  "revalue_foreign_balances",
  "  if not app.can_post(p_org_id) then",
  "  if false then  -- revalue post guard dropped",
  "-- revalue post guard dropped")

m("the previous revaluation is not reversed, so the estimates compound",
  "revalue_foreign_balances",
  "  if v_prior is not null then\n    perform public.reverse_gl_entry(v_prior, p_as_at);",
  "  if false then\n    perform public.reverse_gl_entry(v_prior, p_as_at);"
  "  -- prior revaluation not reversed",
  "-- prior revaluation not reversed")

m("the reversal is dated the day it was typed, not the valuation date",
  "revalue_foreign_balances",
  "    perform public.reverse_gl_entry(v_prior, p_as_at);",
  "    perform public.reverse_gl_entry(v_prior, app.today());"
  "  -- reversal date forced to today",
  "-- reversal date forced to today")

m("ANOTHER COMPANY's revaluation is the one reversed",
  "revalue_foreign_balances",
  "   where e.org_id = p_org_id and e.source = 'fx_revaluation'\n     and e.status = 'posted' and e.is_reversal = false",
  "   where e.source = 'fx_revaluation'  -- prior lookup org scope dropped\n     and e.status = 'posted' and e.is_reversal = false",
  "-- prior lookup org scope dropped")

m("any journal at all is taken for the previous revaluation",
  "revalue_foreign_balances",
  "   where e.org_id = p_org_id and e.source = 'fx_revaluation'\n     and e.status = 'posted' and e.is_reversal = false",
  "   where e.org_id = p_org_id  -- prior lookup source dropped\n     and e.status = 'posted' and e.is_reversal = false",
  "-- prior lookup source dropped")

m("a REVERSAL of a revaluation is itself reversed",
  "revalue_foreign_balances",
  "     and e.status = 'posted' and e.is_reversal = false",
  "     and e.status = 'posted'  -- is_reversal no longer checked",
  "-- is_reversal no longer checked")

m("a revaluation already reversed by hand is reversed a second time",
  "revalue_foreign_balances",
  "     and not exists (select 1 from public.gl_entries x\n"
  "                      where x.reversed_entry_id = e.id and x.status = 'posted')",
  "     and true  -- already-reversed check dropped",
  "-- already-reversed check dropped")

# EQUIVALENT, proven by the function's own invariant plus the absence of
# any unpost path. There can never be two rows for the ORDER BY to
# choose between: each run reverses the single candidate it finds before
# posting at most one new one, a reversal carries `is_reversal = true`
# and is excluded by the conjunct above, and a reversed entry is
# excluded by the `not exists`. The only state with two candidates needs
# a reversal that is no longer `posted`, and this schema has no function
# that unposts or voids a gl_entry -- checked, not assumed; the undo
# everywhere is another reversal. So the ORDER BY is right, would be
# load-bearing the day that invariant broke, and is unobservable today.
m("the OLDEST revaluation is reversed rather than the latest",
  "revalue_foreign_balances",
  "   order by e.entry_date desc, e.created_at desc",
  "   order by e.entry_date, e.created_at  -- prior order reversed",
  "-- prior order reversed")

m("the contact's OWN receivable account is ignored for the chart's 1210",
  "revalue_foreign_balances",
  "      select coalesce(c.receivable_account_id,",
  "      select coalesce(null::uuid,  -- own receivable account ignored",
  "-- own receivable account ignored")

m("the contact's OWN payable account is ignored for the chart's 2110",
  "revalue_foreign_balances",
  "      select coalesce(c.payable_account_id,",
  "      select coalesce(null::uuid,  -- own payable account ignored",
  "-- own payable account ignored")

m("RINGGIT invoices are retranslated too",
  "revalue_foreign_balances",
  "        from public.report_ar_aging(p_org_id, p_as_at) g  -- 0948\n"
  "        join public.contacts c on c.id = g.contact_id  -- 0948\n"
  "       where g.currency <> v_base  -- 0948\n",
  "        from public.report_ar_aging(p_org_id, p_as_at) g  -- 0948\n"
  "        join public.contacts c on c.id = g.contact_id  -- 0948\n"
  "       where true  -- sales currency filter dropped\n",
  "-- sales currency filter dropped")

# TWO MUTANTS, and until 5 October there was one. This function has
# symmetric SALES and PURCHASE blocks whose `where` clauses are
# character-for-character identical, so the single anchor matched TWICE
# and `source.replace` dropped the org scope from BOTH. That is not the
# mutant the label named: it is a double mutant, and killing a double
# mutant proves neither half on its own -- the purchase side alone could
# have done it, leaving the sales scope unasserted and reported as
# covered. The purchase side meanwhile had no mutant at all.
#
# Found by the harness's own pre-flight once it learned to count
# matches, which is the whole argument for having one: the old run
# reported a kill and said nothing.
#
# The anchors now carry the line that distinguishes them -- the table
# each block reads.
# 0948 moved this one: "ANOTHER COMPANY's INVOICES are retranslated" -- which documents count and at what
# booked rate is the aged listings' business now; see another company's documents are listed (report_ar_aging.py).


# 0948 moved this one: "an invoice dated the valuation day ITSELF is left out" -- which documents count and at what
# booked rate is the aged listings' business now; see the as-at boundary (report_ar_aging.py).

# 0948 moved this one: "an invoice dated AFTER the valuation day is retranslated" -- which documents count and at what
# booked rate is the aged listings' business now; see a document dated after the as-at day (report_ar_aging.py).

# 0948 moved this one: "a DELETED invoice is retranslated" -- which documents count and at what
# booked rate is the aged listings' business now; see a deleted document is listed (report_ar_aging.py).

# 0948 moved this one: "an UNPOSTED invoice is retranslated, against a ledger it never reached" -- which documents count and at what
# booked rate is the aged listings' business now; see a document never posted is listed (report_ar_aging.py).

# 0948 moved this one: "a VOID invoice is retranslated" -- which documents count and at what
# booked rate is the aged listings' business now; see a void invoice is listed (report_ar_aging.py).

# 0948 moved this one: "a PAYABLE is signed like a receivable, so its gain reads as a loss" -- which documents count and at what
# booked rate is the aged listings' business now; see a payable signed as a receivable (a_revaluation_restates_what_was_owed_on_its_day.py).

# 0948 moved this one: "a VOID bill is retranslated" -- which documents count and at what
# booked rate is the aged listings' business now; see a void bill is listed (report_ap_aging.py).

# 0948 moved this one: "ANOTHER COMPANY's bills are retranslated" -- which documents count and at what
# booked rate is the aged listings' business now; see another company's documents are listed (report_ap_aging.py).

# 0948 moved this one: "the rate the document was BOOKED at is taken as one" -- which documents count and at what
# booked rate is the aged listings' business now; see the ringgit column ignores the exchange rate (report_ar_aging.py, report_ap_aging.py).

m("the balance is retranslated at the rate it was booked at",
  "revalue_foreign_balances",
  "           round(sum(i.amount * app.exchange_rate_for(p_org_id, i.currency, p_as_at)), 2)  -- 0948\n"
  "             - sum(i.booked) as diff  -- 0948\n",
  "           sum(i.booked)  -- closing rate ignored\n"
  "             - sum(i.booked) as diff  -- 0948\n",
  "-- closing rate ignored")

m("the balances of two CONTACTS are netted into one line",
  "revalue_foreign_balances",
  "     group by i.account_id, i.contact_id, i.currency",
  "     group by i.account_id, i.currency  -- contact no longer grouped",
  "-- contact no longer grouped")

m("two CURRENCIES are netted into one line",
  "revalue_foreign_balances",
  "     group by i.account_id, i.contact_id, i.currency",
  "     group by i.account_id, i.contact_id  -- currency no longer grouped",
  "-- currency no longer grouped")

m("a balance whose rate has not moved gets a line of nothing",
  "revalue_foreign_balances",
  "    having round(sum(i.amount * app.exchange_rate_for(p_org_id, i.currency, p_as_at)), 2)  -- 0948\n"
  "             - sum(i.booked) <> 0  -- 0948\n",
  "    having true  -- nil difference lines kept\n",
  "-- nil difference lines kept")

m("a gain is CREDITED to the receivable, so the debtor shrinks",
  "revalue_foreign_balances",
  "        'debit', r.diff, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0,",
  "        'debit', 0, 'credit', r.diff, 'fc_debit', 0, 'fc_credit', 0,"
  "  -- gain side swapped",
  "-- gain side swapped")

m("the revaluation is not recorded against the contact it belongs to",
  "revalue_foreign_balances",
  "        'debit', r.diff, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0,\n"
  "        'contact_id', r.contact_id);",
  "        'debit', r.diff, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0,\n"
  "        'contact_id', null);  -- gain leg contact dropped",
  "-- gain leg contact dropped")

m("a LOSS is not recorded against its contact either",
  "revalue_foreign_balances",
  "        'debit', 0, 'credit', -r.diff, 'fc_debit', 0, 'fc_credit', 0,\n"
  "        'contact_id', r.contact_id);",
  "        'debit', 0, 'credit', -r.diff, 'fc_debit', 0, 'fc_credit', 0,\n"
  "        'contact_id', null);  -- loss leg contact dropped",
  "-- loss leg contact dropped")

m("a run that found nothing to revalue posts an empty journal",
  "revalue_foreign_balances",
  "  if v_gain = 0 and v_loss = 0 then\n    return null;",
  "  if false then\n    return null;  -- empty run still posts",
  "-- empty run still posts")

m("the gain and the loss are NETTED instead of stated separately",
  "revalue_foreign_balances",
  "  if v_gain <> 0 then\n"
  "    v_entries := v_entries || jsonb_build_object(\n"
  "      'account_id', app.fx_account(p_org_id, true),",
  "  if v_gain - v_loss > 0 then\n"
  "    v_entries := v_entries || jsonb_build_object(\n"
  "      'account_id', app.fx_account(p_org_id, true),  -- gain netted",
  "-- gain netted")

m("the GAIN is posted to the LOSS account",
  "revalue_foreign_balances",
  "      'account_id', app.fx_account(p_org_id, true),",
  "      'account_id', app.fx_account(p_org_id, false),  -- gain account swapped",
  "-- gain account swapped")

m("the LOSS is posted to the GAIN account",
  "revalue_foreign_balances",
  "      'account_id', app.fx_account(p_org_id, false),",
  "      'account_id', app.fx_account(p_org_id, true),  -- loss account swapped",
  "-- loss account swapped")

m("the revaluation journal is dated the day it was typed",
  "revalue_foreign_balances",
  "    p_org_id, p_as_at, 'fx_revaluation'::app.journal_source, v_entries,",
  "    p_org_id, app.today(), 'fx_revaluation'::app.journal_source, v_entries,"
  "  -- revaluation date forced to today",
  "-- revaluation date forced to today")

m("CONTROL -- a comment beside the base currency",
  "revalue_foreign_balances",
  "  v_base := app.base_currency(p_org_id);",
  "  v_base := app.base_currency(p_org_id);"
  "  -- CONTROL: this cannot change a currency.",
  "-- CONTROL: this cannot change a currency.")
