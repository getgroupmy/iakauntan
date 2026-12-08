# Mutants for 0930 -- a reversal copies the whole of each line it
# reverses, not only its ringgit.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0930_a_reversal_reverses_all_of_a_line.sql \
#       supabase/tests/a_reversal_reverses_all_of_a_line.sql \
#       supabase/tests/mutants/a_reversal_reverses_all_of_a_line.py

R = 'reverse_gl_entry'
LINE = "         fc_credit, fc_debit, tax_amount,                 -- 0930\n"
DIMS = "         project_code, department_code, matter_id         -- 0930\n"

m('the dollars are copied, not swapped',
  R, LINE, "         fc_debit, fc_credit, tax_amount,  -- not swapped\n", '-- not swapped')

m('the dollars are dropped',
  R, LINE, "         0, 0, tax_amount,  -- no dollars\n", '-- no dollars')

m('the tax figure is dropped',
  R, LINE, "         fc_credit, fc_debit, 0,  -- no tax\n", '-- no tax')

m('the tax figure is turned round',
  R, LINE, "         fc_credit, fc_debit, -tax_amount,  -- negated\n", '-- negated')

m('the project is dropped',
  R, DIMS, "         null, department_code, matter_id  -- no project\n", '-- no project')

m('the department is dropped',
  R, DIMS, "         project_code, null, matter_id  -- no department\n", '-- no department')

m('the matter is dropped',
  R, DIMS, "         project_code, department_code, null  -- no matter\n", '-- no matter')

m('the project and department change places',
  R, DIMS, "         department_code, project_code, matter_id  -- crossed\n", '-- crossed')

m('CONTROL: a comment in the line copy',
  R,
  "    -- 0930: and the rest of what the line says, so the pair nets in\n",
  "    -- 0930: and the rest of what the line says, so the pair nets in (control)\n",
  '(control)')
