# Mutants for 0942 -- money is set only against a document that is
# owed, posted, not void and not deleted, by whichever writer.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0942_money_is_set_only_against_what_is_owed.sql \
#       supabase/tests/money_is_set_only_against_what_is_owed.sql \
#       supabase/tests/mutants/money_is_set_only_against_what_is_owed.py
#
# Not here: a void BILL. No door voids a bill, so the purchase side's
# void refusal has nothing to refuse today; it is there for the day one
# does. Nor the own-company lookup: another company's document is
# refused by the tenant key before this would matter.

F = 'money_is_set_against_what_is_owed'

m('a sales order takes money',
  F,
  "      if v_type not in ('invoice', 'debit_note') then\n",
  "      if false then  -- any sale\n",
  '-- any sale')

m('a debit note does not',
  F,
  "      if v_type not in ('invoice', 'debit_note') then\n",
  "      if v_type not in ('invoice') then  -- invoices only\n",
  '-- invoices only')

m('a deleted invoice takes money',
  F,
  "      if v_gone then\n        raise exception '% has been deleted, and is owed by nobody.', v_no\n",
  "      if false then  -- deleted sale\n        raise exception '% has been deleted, and is owed by nobody.', v_no\n",
  '-- deleted sale')

m('a void invoice takes money',
  F,
  "      if v_status = 'void' then\n        raise exception\n          '% has been voided, and is owed by nobody. Leave the money '\n",
  "      if false then  -- void sale\n        raise exception\n          '% has been voided, and is owed by nobody. Leave the money '\n",
  '-- void sale')

m('a draft invoice takes money',
  F,
  "      if not v_posted then\n        raise exception '% is not posted yet. Post it, then apply money to it.', v_no\n          using errcode = '23514';\n      end if;\n    end if;\n  end if;\n\n  if new.bill_id is not null then\n",
  "      if false then  -- draft sale\n        raise exception '% is not posted yet. Post it, then apply money to it.', v_no\n          using errcode = '23514';\n      end if;\n    end if;\n  end if;\n\n  if new.bill_id is not null then\n",
  '-- draft sale')

m('a purchase order takes money',
  F,
  "      if v_type not in ('bill', 'purchase_debit_note') then\n",
  "      if false then  -- any purchase\n",
  '-- any purchase')

m('a deleted bill takes money',
  F,
  "      if v_gone then\n        raise exception '% has been deleted, and is owed to nobody.', v_no\n",
  "      if false then  -- deleted bill\n        raise exception '% has been deleted, and is owed to nobody.', v_no\n",
  '-- deleted bill')

m('a draft bill takes money',
  F,
  "      if not v_posted then\n        raise exception '% is not posted yet. Post it, then apply money to it.', v_no\n          using errcode = '23514';\n      end if;\n    end if;\n  end if;\n\n  return new;\n",
  "      if false then  -- draft bill\n        raise exception '% is not posted yet. Post it, then apply money to it.', v_no\n          using errcode = '23514';\n      end if;\n    end if;\n  end if;\n\n  return new;\n",
  '-- draft bill')

m('an allocation moved to another document is not asked',
  F,
  "  if tg_op = 'UPDATE'\n     and new.invoice_id is not distinct from old.invoice_id\n",
  "  if tg_op = 'UPDATE'  -- updates waved through\n     or new.invoice_id is not distinct from old.invoice_id\n",
  '-- updates waved through')

m('every update is asked again',
  F,
  "  if tg_op = 'UPDATE'\n     and new.invoice_id is not distinct from old.invoice_id\n",
  "  if false  -- asked again\n     and new.invoice_id is not distinct from old.invoice_id\n",
  '-- asked again')

m('CONTROL: a comment in the guard',
  F,
  "  if new.bill_id is not null then\n",
  "  if new.bill_id is not null then  -- (control)\n",
  '(control)')
