# Mutants for 0941 -- a credit note names its invoice's salesperson,
# active or not.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0941_a_credit_note_carries_its_invoices_salesperson.sql \
#       supabase/tests/a_credit_note_carries_its_invoices_salesperson.sql \
#       supabase/tests/mutants/a_credit_note_carries_its_invoices_salesperson.py

F = 'credit_sales_invoice'

m('the note names nobody, as before 0941',
  F,
  "    v_doc.salesperson_id)\n  returning id into v_note;\n",
  "    null)  -- nobody\n  returning id into v_note;\n",
  '-- nobody')

m('only a salesperson still active is named',
  F,
  "    v_doc.salesperson_id)\n  returning id into v_note;\n",
  "    (select s.id from public.salespeople s where s.id = v_doc.salesperson_id and s.is_active))  -- active only\n  returning id into v_note;\n",
  '-- active only')

m('CONTROL: a comment by the salesperson',
  F,
  "    -- their commission, not off nobody's.\n",
  "    -- their commission, not off nobody's. (control)\n",
  '(control)')
