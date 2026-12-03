# Mutants for 0929 -- a sales or purchase document is not posted while a
# line names a closed account, for every writer.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0929_a_document_is_not_posted_to_a_closed_account.sql \
#       supabase/tests/a_document_is_not_posted_to_a_closed_account.sql \
#       supabase/tests/mutants/a_document_is_not_posted_to_a_closed_account.py
#
# Not mutated, as equivalent: the company filter on the account, which
# each line's tenant key already holds; and asking on every update of
# the journal rather than only when it is first attached -- a posted
# document's journal is not re-attached by anything here, and
# `refuse_posted_change` keeps a posted document as it was.

T = 'a_document_is_not_posted_to_a_closed_account'

m('nothing is asked',
  T,
  "  if not (new.gl_entry_id is not null and old.gl_entry_id is null) then\n",
  "  if true then  -- never\n",
  '-- never')

m('a sale is not asked',
  T,
  "  if tg_table_name = 'sales_documents' then\n",
  "  if tg_table_name = 'sales_documents' then\n    return new;  -- sales free\n",
  '-- sales free')

m('a purchase is not asked',
  T,
  "  else\n    select l.line_no, a.code, a.name into v_line_no, v_code, v_name\n      from public.purchase_document_lines l\n",
  "  else\n    return new;  -- purchases free\n    select l.line_no, a.code, a.name into v_line_no, v_code, v_name\n      from public.purchase_document_lines l\n",
  '-- purchases free')

m('an account only switched off passes',
  T,
  "     where l.document_id = new.id\n       and (a.deleted_at is not null or not a.is_active)\n     order by l.line_no\n     limit 1;\n  end if;\n",
  "     where l.document_id = new.id\n       and (a.deleted_at is not null)  -- dormant passes\n     order by l.line_no\n     limit 1;\n  end if;\n",
  '-- dormant passes')

m('the last such line is named, not the first',
  T,
  "     order by l.line_no\n     limit 1;\n  end if;\n",
  "     order by l.line_no desc  -- last\n     limit 1;\n  end if;\n",
  '-- last')

m('an open account is refused too',
  T,
  "     where l.document_id = new.id\n       and (a.deleted_at is not null or not a.is_active)\n     order by l.line_no\n     limit 1;\n  end if;\n",
  "     where l.document_id = new.id\n       and (true)  -- any account\n     order by l.line_no\n     limit 1;\n  end if;\n",
  '-- any account')

m('the refusal is a permission error, not a rule',
  T,
  "      v_line_no, v_code, v_name\n      using errcode = '23514';\n",
  "      v_line_no, v_code, v_name\n      using errcode = '42501';  -- permission\n",
  '-- permission')

m('the refusal does not say which line',
  T,
  "      v_line_no, v_code, v_name\n",
  "      0, v_code, v_name  -- no line\n",
  '-- no line')

m('CONTROL: a comment inside the function',
  T,
  "  -- SECURITY DEFINER because it reads the chart, and a writer who may\n",
  "  -- SECURITY DEFINER because it reads the chart, and a writer who may (control)\n",
  '(control)')
