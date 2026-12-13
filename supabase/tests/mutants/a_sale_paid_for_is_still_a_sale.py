# Mutants for 0940 -- sales by person counts every state a document
# reaches the ledger in: posted, partial and completed; not a draft and
# not a void.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0940_a_sale_paid_for_is_still_a_sale.sql \
#       supabase/tests/a_sale_paid_for_is_still_a_sale.sql \
#       supabase/tests/mutants/a_sale_paid_for_is_still_a_sale.py

# Re-run with it on 0940's text: `report_sales_by_person.py`, 18 of its
# 19 that still apply killed by `salespeople.sql`; its "a draft is
# commissioned" targets the line 0940 rewrote, and "a draft is
# counted" below is its successor. "A quotation is counted as a
# document" survives. It was written down here as EQUIVALENT by the
# writers -- wrongly, until 0942: `record_settlement` set money against
# an order and moved it to completed (handoff item 208's correction).
# The reasoning that follows holds from 0942 on: an order
# or a quotation never posts, and nothing moves an unposted document
# to partial or completed -- a receipt set against an approved sales
# order is refused, "SO-1 is not posted yet" (checked 13 December).

F = 'report_sales_by_person'
OLD = "       and d.status in ('posted', 'partial', 'completed')\n"

m('only posted, as before 0940', F, OLD,
  "       and d.status in ('posted')  -- posted only\n", '-- posted only')
m('a part-paid invoice is dropped', F, OLD,
  "       and d.status in ('posted', 'completed')  -- no partial\n", '-- no partial')
m('a paid invoice is dropped', F, OLD,
  "       and d.status in ('posted', 'partial')  -- no completed\n", '-- no completed')
m('a void is counted', F, OLD,
  "       and d.status in ('posted', 'partial', 'completed', 'void')  -- void counted\n", '-- void counted')
m('a draft is counted', F, OLD,
  "       and d.status in ('posted', 'partial', 'completed', 'draft')  -- draft counted\n", '-- draft counted')
m('CONTROL: a comment in the filter', F,
  "       -- and was dropped from its salesperson's sales and commission.\n",
  "       -- and was dropped from its salesperson's sales and commission. (control)\n", '(control)')
