# Mutants for 0939 -- a credit note cancels the months of the lines it
# credits, each by that line's share of the month as it was, never more
# than is left; what it credits naming no line is shared across the
# whole document.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0939_a_credit_note_cancels_the_months_of_the_line_it_credits.sql \
#       supabase/tests/a_credit_note_cancels_the_months_of_the_line_it_credits.sql \
#       supabase/tests/mutants/a_credit_note_cancels_the_months_of_the_line_it_credits.py

C = 'cancel_revenue_schedule'

m('the share is of what is left, as before 0939',
  C,
  "    v_take := least(round(v_row.amount * v_row.ratio, 2), v_row.remaining);\n",
  "    v_take := least(round(v_row.remaining * v_row.ratio, 2), v_row.remaining);  -- of what is left\n",
  '-- of what is left')

m('more than is left is taken',
  C,
  "    v_take := least(round(v_row.amount * v_row.ratio, 2), v_row.remaining);\n",
  "    v_take := round(v_row.amount * v_row.ratio, 2);  -- uncapped\n",
  '-- uncapped')

m('every line credited counts against every month, as before 0939',
  C,
  "                        where cl.document_id = v_cn.id\n                          and cl.credits_line_id is null), 0)\n",
  "                        where cl.document_id = v_cn.id\n                          and true), 0)  -- whole note\n",
  '-- whole note')

m('a line credited counts only against the document',
  C,
  "                                        and cl.credits_line_id = il.id), 0),\n",
  "                                        and false), 0),  -- line ignored\n",
  '-- line ignored')

m('what names no line is not shared',
  C,
  "             / v_inv.subtotal;\n",
  "             * 0;  -- unshared\n",
  '-- unshared')

m('CONTROL: a comment in the share',
  C,
  "    -- note left of it, and never more than is left.\n",
  "    -- note left of it, and never more than is left. (control)\n",
  '(control)')
