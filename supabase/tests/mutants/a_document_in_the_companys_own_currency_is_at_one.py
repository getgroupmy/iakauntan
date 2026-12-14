# Mutants for 0949 -- a document in the company's own currency is at a
# rate of one, on every table whose rows post at their own rate.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0949_a_document_in_the_companys_own_currency_is_at_one.sql \
#       supabase/tests/a_document_in_the_companys_own_currency_is_at_one.sql \
#       supabase/tests/mutants/a_document_in_the_companys_own_currency_is_at_one.py
#
# The seven triggers are not mutants -- the harness mutates functions --
# but each table is asserted on its own in the test, so a trigger left
# off one of them fails that table's line.

F = 'a_base_currency_document_is_at_one'
RULE = "  if v_row ->> 'currency' = v_base and v_rate is distinct from 1 then\n"

m('never asks', F, RULE, "  if false then  -- never\n", '-- never')
m('every currency is held to one', F, RULE,
  "  if v_rate is distinct from 1 then  -- every currency\n", '-- every currency')
m('only a rate above one is wrong', F, RULE,
  "  if v_row ->> 'currency' = v_base and v_rate > 1 then  -- above only\n", '-- above only')
m('the ringgit is everybody\'s own currency', F,
  "  v_base := app.base_currency((v_row ->> 'org_id')::uuid);\n",
  "  v_base := 'MYR';  -- ringgit for all\n", '-- ringgit for all')
m('CONTROL: a comment', F,
  "  v_rate := (v_row ->> 'exchange_rate')::numeric;\n",
  "  v_rate := (v_row ->> 'exchange_rate')::numeric;  -- (control)\n", '(control)')
