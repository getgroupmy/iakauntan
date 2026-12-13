# Mutants for 0934 -- `void_sales_document` refuses an invoice a credit
# note credits, allocated or not, and names the note.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0934_a_credited_invoice_is_not_voided_as_well.sql \
#       supabase/tests/a_credited_invoice_is_not_voided_as_well.sql \
#       supabase/tests/mutants/a_credited_invoice_is_not_voided_as_well.py
#
# Not here: dropping `c.doc_type = 'credit_note'`. No door writes a
# debit note that names an invoice in `original_invoice_id`, and whether
# one should hold up the invoice's void is its own question, not this
# one's.

F = 'void_sales_document'

m('the credit note is not asked about',
  F,
  "  if v_note is not null then\n",
  "  if false then  -- not asked\n",
  '-- not asked')

m('any note in the company holds every void',
  F,
  "   where c.original_invoice_id = v_doc.id\n",
  "   where c.org_id = v_doc.org_id  -- any note\n",
  '-- any note')

m('a void note still holds the void',
  F,
  "     and c.status in ('posted', 'partial', 'completed')\n",
  "     and c.status in ('posted', 'partial', 'completed', 'void')  -- void counts\n",
  '-- void counts')

m('a note set wholly against another invoice is forgotten',
  F,
  "     and c.status in ('posted', 'partial', 'completed')\n",
  "     and c.status in ('posted', 'partial')  -- completed forgotten\n",
  '-- completed forgotten')

m('a note set partly against another invoice is forgotten',
  F,
  "     and c.status in ('posted', 'partial', 'completed')\n",
  "     and c.status in ('posted', 'completed')  -- partial forgotten\n",
  '-- partial forgotten')

m('a note marked deleted some other way is forgotten',
  F,
  "     and c.status in ('posted', 'partial', 'completed')\n",
  "     and c.status in ('posted', 'partial', 'completed') and c.deleted_at is null  -- deleted forgotten\n",
  '-- deleted forgotten')

m('the refusal names the invoice twice, not the note',
  F,
  "      'invoice credited, which already undoes it.', v_doc.doc_no, v_note\n",
  "      'invoice credited, which already undoes it.', v_doc.doc_no, v_doc.doc_no  -- note unnamed\n",
  '-- note unnamed')

m('the refusal is not a check violation',
  F,
  "      'invoice credited, which already undoes it.', v_doc.doc_no, v_note\n      using errcode = '23514';\n",
  "      'invoice credited, which already undoes it.', v_doc.doc_no, v_note\n      using errcode = 'P0001';  -- any code\n",
  '-- any code')

m('CONTROL: a comment in the guard',
  F,
  "  -- allocated did not. Whatever its `deleted_at`: no door discards a\n",
  "  -- allocated did not. Whatever its `deleted_at`: no door discards a (control)\n",
  '(control)')
