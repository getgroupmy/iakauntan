# Mutants for 0931 -- a credit note gives back the line's discount and
# keeps its project, department and matter; an order raised into a
# document keeps its matter.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0931_a_credit_gives_back_what_was_charged.sql \
#       supabase/tests/a_credit_gives_back_what_was_charged.sql \
#       supabase/tests/mutants/a_credit_gives_back_what_was_charged.py
#
# Not mutated, as equivalent: giving a percentage line a fixed share as
# well -- `app.calc_document_line` works a percentage out again and
# ignores the amount it was handed.

S = 'credit_sales_invoice'
B = 'credit_purchase_bill'
T = 'transfer_document'

for fn, qty, side in ((S, 'invoiced', 'sale'), (B, 'billed', 'bill')):
    m(f'{side}: the percentage is not copied',
      fn,
      "           l.discount_percent,                                   -- 0931\n",
      "           0,  -- no percentage\n",
      '-- no percentage')
    m(f'{side}: the fixed discount is not copied',
      fn,
      f"                else round(l.discount_amount * (v_row.credited + v_want) / v_row.{qty}, 2)\n"
      f"                   - round(l.discount_amount * v_row.credited / v_row.{qty}, 2) end,\n",
      "                else 0 end,  -- no fixed discount\n",
      '-- no fixed discount')
    m(f'{side}: each part is rounded on its own',
      fn,
      f"                else round(l.discount_amount * (v_row.credited + v_want) / v_row.{qty}, 2)\n"
      f"                   - round(l.discount_amount * v_row.credited / v_row.{qty}, 2) end,\n",
      f"                else round(l.discount_amount * v_want / v_row.{qty}, 2) end,  -- part alone\n",
      '-- part alone')
    m(f'{side}: the whole discount on every part',
      fn,
      f"                else round(l.discount_amount * (v_row.credited + v_want) / v_row.{qty}, 2)\n"
      f"                   - round(l.discount_amount * v_row.credited / v_row.{qty}, 2) end,\n",
      "                else l.discount_amount end,  -- whole discount each part\n",
      '-- whole discount each part')
    m(f'{side}: the project is not copied',
      fn,
      "           l.project_code, l.department_code, l.matter_id        -- 0931\n",
      "           null, l.department_code, l.matter_id  -- no project\n",
      '-- no project')
    m(f'{side}: the department is not copied',
      fn,
      "           l.project_code, l.department_code, l.matter_id        -- 0931\n",
      "           l.project_code, null, l.matter_id  -- no department\n",
      '-- no department')
    m(f'{side}: the matter is not copied',
      fn,
      "           l.project_code, l.department_code, l.matter_id        -- 0931\n",
      "           l.project_code, l.department_code, null  -- no matter\n",
      '-- no matter')

m('transfer: an invoice raised from an order loses its matter',
  T,
  "        r.service_start, r.service_end,\n        r.matter_id                                       -- 0931\n",
  "        r.service_start, r.service_end,\n        null  -- sales matter dropped\n",
  '-- sales matter dropped')

m('transfer: a bill raised from a purchase order loses its matter',
  T,
  "        r.account_id, r.project_code, r.department_code, r.id,\n        r.matter_id                                       -- 0931\n",
  "        r.account_id, r.project_code, r.department_code, r.id,\n        null  -- purchase matter dropped\n",
  '-- purchase matter dropped')

m('CONTROL: a comment in the credit',
  S,
  "      -- 0931: the line's own discount, and where it was booked.\n",
  "      -- 0931: the line's own discount, and where it was booked. (control)\n",
  '(control)')
