# Mutants for 0932 -- a credit names the line it credits, and a note
# counts once it has reached the ledger, allocated or not.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0932_a_credit_names_the_line_it_credits.sql \
#       supabase/tests/a_credit_names_the_line_it_credits.sql \
#       supabase/tests/mutants/a_credit_names_the_line_it_credits.py
#
# Not mutated, as equivalent: `c.deleted_at is null` in the counting --
# a note that has reached the ledger is not removed (`0802`, only a
# draft is discarded); and the guard's company filter on the line it
# reads, which the column's tenant key already holds.

G = 'a_credit_names_a_line_of_what_it_credits'

for fn, side in (('credit_sales_invoice', 'sale'), ('credit_purchase_bill', 'bill')):
    m(f'{side}: the note does not name the line it credits',
      fn,
      "           l.id,                                                 -- 0932\n",
      "           null,  -- unnamed\n",
      '-- unnamed')

for fn, side in (('invoice_credit_remaining', 'sale'), ('bill_credit_remaining', 'bill')):
    m(f'{side}: only a note still posted counts',
      fn,
      "       and c.status in ('posted', 'partial', 'completed')   -- 0932\n",
      "       and c.status = 'posted'  -- posted only\n",
      '-- posted only')
    m(f'{side}: a line naming its line is not counted against it',
      fn,
      "         coalesce(k.qty, 0) + coalesce(c.qty, 0),                -- 0932\n"
      "         greatest(l.quantity - coalesce(k.qty, 0) - coalesce(c.qty, 0), 0)\n",
      "         coalesce(c.qty, 0),  -- link ignored\n"
      "         greatest(l.quantity - coalesce(c.qty, 0), 0)\n",
      '-- link ignored')
    m(f'{side}: a line naming its line is counted by item and description as well',
      fn,
      "       and cl.credits_line_id is null                       -- 0932\n",
      "       and true  -- counted twice\n",
      '-- counted twice')

m('guard: nothing is asked',
  G,
  "  if new.credits_line_id is null then\n    return new;\n  end if;\n",
  "  if true then  -- never asked\n    return new;\n  end if;\n",
  '-- never asked')

m('guard: a line of any invoice will do',
  G,
  "  if v_original is null or v_line_doc is distinct from v_original then\n",
  "  if v_original is null then  -- any invoice\n",
  '-- any invoice')

m('guard: a sale that is not a credit note may name a line',
  G,
  "    if v_doc_type is distinct from 'credit_note' then\n      v_original := null;\n      v_orig_no  := null;\n    end if;\n",
  "    if false then  -- any sale\n      v_original := null;\n      v_orig_no  := null;\n    end if;\n",
  '-- any sale')

m('guard: a purchase that is not a credit note may name a line',
  G,
  "    if v_doc_type is distinct from 'purchase_credit_note' then\n      v_original := null;\n      v_orig_no  := null;\n    end if;\n",
  "    if false then  -- any purchase\n      v_original := null;\n      v_orig_no  := null;\n    end if;\n",
  '-- any purchase')

m('guard: the refusal is a permission error, not a rule',
  G,
  "      v_line_no\n      using errcode = '23514';\n",
  "      v_line_no\n      using errcode = '42501';  -- permission\n",
  '-- permission')

m('the link is not frozen once posted',
  'refuse_posted_document_change',
  "    'credits_line_id'];\n",
  "    'matter_id'];  -- link not frozen\n",
  '-- link not frozen')

m('CONTROL: a comment in the guard',
  G,
  "  -- Another company's line is the tenant key's to refuse, and is\n",
  "  -- Another company's line is the tenant key's to refuse, and is (control)\n",
  '(control)')
