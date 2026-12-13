# Mutants for 0935 -- the cost of sales of a stock line is its quantity
# times the item's ringgit average cost, with no exchange rate, on
# invoices and credit notes alike.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0935_cost_of_sales_is_in_ringgit_as_bought.sql \
#       supabase/tests/cost_of_sales_is_in_ringgit_as_bought.sql \
#       supabase/tests/mutants/cost_of_sales_is_in_ringgit_as_bought.py

F = 'post_sales_document_internal'
OLD = "                * coalesce(v_line.average_cost, 0), 2);\n"

m('the sale\'s rate again, as before 0935',
  F, OLD,
  "                * coalesce(v_line.average_cost, 0) * v_rate, 2);  -- rate again\n",
  '-- rate again')

m('the rate on an invoice only',
  F, OLD,
  "                * coalesce(v_line.average_cost, 0) * case when v_sign = 1 then v_rate else 1 end, 2);  -- invoice rate\n",
  '-- invoice rate')

m('the rate on a credit note only',
  F, OLD,
  "                * coalesce(v_line.average_cost, 0) * case when v_sign = -1 then v_rate else 1 end, 2);  -- note rate\n",
  '-- note rate')

m('CONTROL: a comment in the cost',
  F,
  "      -- four and a half times what came off the shelf.\n",
  "      -- four and a half times what came off the shelf. (control)\n",
  '(control)')
