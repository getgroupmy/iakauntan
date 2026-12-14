# Mutants for 0943 -- reverse_gl_entry refuses a journal an invoice,
# bill, credit or debit note, receipt or payment posted, naming it, and
# hands the rest to app.reverse_gl_entry_internal; the void reverses
# through the internal one.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0943_a_documents_journal_is_undone_with_the_document.sql \
#       supabase/tests/a_documents_journal_is_undone_with_the_document.sql \
#       supabase/tests/mutants/a_documents_journal_is_undone_with_the_document.py

W = 'reverse_gl_entry'
V = 'void_sales_document'

m('a sales document\'s journal is reversed by hand',
  W, "  if v_entry.source_table = 'sales_documents' then\n",
  "  if false then  -- sales open\n", '-- sales open')
m('a purchase document\'s journal is reversed by hand',
  W, "  elsif v_entry.source_table = 'purchase_documents' then\n",
  "  elsif false then  -- purchases open\n", '-- purchases open')
m('a receipt\'s journal is reversed by hand',
  W, "  elsif v_entry.source_table = 'receipts' then\n",
  "  elsif false then  -- receipts open\n", '-- receipts open')
m('a payment\'s journal is reversed by hand',
  W, "  elsif v_entry.source_table = 'purchase_payments' then\n",
  "  elsif false then  -- payments open\n", '-- payments open')
m('the refusal does not name the document',
  W, "      v_entry.entry_no, coalesce(v_no, 'a sales document'),\n",
  "      v_entry.entry_no, 'a sales document',  -- unnamed\n", '-- unnamed')
m('a journal no document posted is refused too',
  W, "  return app.reverse_gl_entry_internal(p_entry_id, p_date);\n",
  "  raise exception 'refused' using errcode = '23514';  -- all refused\n  return app.reverse_gl_entry_internal(p_entry_id, p_date);\n", '-- all refused')
m('the void reverses through the public one',
  V, "    perform app.reverse_gl_entry_internal(v_doc.gl_entry_id,  -- 0943\n",
  "    perform public.reverse_gl_entry(v_doc.gl_entry_id,  -- public again\n", '-- public again')
m('CONTROL: a comment in the refusal',
  W, "  -- receivable owes again. A document is undone with the document.\n",
  "  -- receivable owes again. A document is undone with the document. (control)\n", '(control)')
