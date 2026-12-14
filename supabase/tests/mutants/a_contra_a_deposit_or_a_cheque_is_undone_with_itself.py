# Mutants for 0944 -- reverse_gl_entry refuses a journal a contra, a
# deposit or a post-dated cheque posted; their own undo reverses through
# app.reverse_gl_entry_internal.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0944_a_contra_a_deposit_or_a_cheque_is_undone_with_itself.sql \
#       supabase/tests/a_contra_a_deposit_or_a_cheque_is_undone_with_itself.sql \
#       supabase/tests/mutants/a_contra_a_deposit_or_a_cheque_is_undone_with_itself.py

W = 'reverse_gl_entry'

m('a contra\'s journal is reversed by hand',
  W, "  elsif v_entry.source_table = 'contra_notes' then\n",
  "  elsif false then  -- contra open\n", '-- contra open')
m('a deposit\'s journal is reversed by hand',
  W, "  elsif v_entry.source_table = 'deposit_notes' then\n",
  "  elsif false then  -- deposit open\n", '-- deposit open')
m('a cheque\'s journal is reversed by hand',
  W, "  elsif v_entry.source_table = 'post_dated_cheques' then\n",
  "  elsif false then  -- cheque open\n", '-- cheque open')
m('voiding a contra reverses through the public door',
  'void_contra', "app.reverse_gl_entry_internal(v_note.gl_entry_id,", "public.reverse_gl_entry(v_note.gl_entry_id,  /* public again */", 'public again')
m('voiding a deposit reverses through the public door',
  'void_deposit', "app.reverse_gl_entry_internal(v_note.gl_entry_id,", "public.reverse_gl_entry(v_note.gl_entry_id,  /* public again */", 'public again')
m('cancelling a cheque reverses through the public door',
  'cancel_pdc', "app.reverse_gl_entry_internal(v_c.gl_entry_id, app.today());", "public.reverse_gl_entry(v_c.gl_entry_id, app.today());  /* public again */", 'public again')
m('CONTROL: a comment in the refusal',
  W, "  -- each sets money against documents, and has its own undo.\n",
  "  -- each sets money against documents, and has its own undo. (control)\n", '(control)')
