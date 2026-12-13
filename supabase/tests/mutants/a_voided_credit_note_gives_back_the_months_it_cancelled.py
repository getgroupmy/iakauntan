# Mutants for 0938 -- a voided credit note reverses its cancellation,
# gives each month back exactly its own share, releases its share of
# the months recognised since, and every cancellation is written down.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0938_a_voided_credit_note_gives_back_the_months_it_cancelled.sql \
#       supabase/tests/a_voided_credit_note_gives_back_the_months_it_cancelled.sql \
#       supabase/tests/mutants/a_voided_credit_note_gives_back_the_months_it_cancelled.py

F = 'void_sales_document'
C = 'cancel_revenue_schedule'

m('a voided note gives nothing back',
  F,
  "  if v_doc.doc_type = 'credit_note'\n     and exists",
  "  if false  -- nothing back\n     and exists",
  '-- nothing back')

m('the cancellation journal stands',
  F,
  "         and e.source_id = v_doc.id\n         and not e.is_reversal\n",
  "         and e.source_id = v_doc.id\n         and false  -- journal stands\n",
  '-- journal stands')

m('the months recognised since are not released',
  F,
  "               and c.undone_at is null\n               and p.gl_entry_id is not null\n",
  "               and c.undone_at is null\n               and p.gl_entry_id is null  -- wrong months\n",
  '-- wrong months')

m('every month\'s share is released, recognised or not',
  F,
  "               and c.undone_at is null\n               and p.gl_entry_id is not null\n",
  "               and c.undone_at is null\n               and true  -- every month\n",
  '-- every month')

m('the months are not given back',
  F,
  "       set cancelled_amount = p.cancelled_amount - c.amount\n",
  "       set cancelled_amount = p.cancelled_amount - 0  -- kept\n",
  '-- kept')

m('every note\'s share is given back',
  F,
  "             where c.org_id = v_doc.org_id\n               and c.cancelled_by_id = v_doc.id\n               and c.undone_at is null\n             group by c.period_id) c\n",
  "             where c.org_id = v_doc.org_id\n               and true  -- every note\n               and c.undone_at is null\n             group by c.period_id) c\n",
  '-- every note')

m('the rows are not marked undone',
  F,
  "       set undone_at = now()\n",
  "       set undone_at = null  -- not undone\n",
  '-- not undone')

m('the month keeps naming the voided note',
  F,
  "     where p.org_id = v_doc.org_id\n       and p.id in (select c.period_id from public.revenue_schedule_cancellations c\n",
  "     where false  -- stale name\n       and p.id in (select c.period_id from public.revenue_schedule_cancellations c\n",
  '-- stale name')

m('a void\'s own cancellation is not written down',
  F,
  "    select p.org_id, p.id, v_doc.id, p.amount - p.cancelled_amount\n      from public.revenue_schedule_periods p\n     where p.org_id = v_doc.org_id\n",
  "    select p.org_id, p.id, v_doc.id, p.amount - p.cancelled_amount\n      from public.revenue_schedule_periods p\n     where false and p.org_id = v_doc.org_id  -- unrecorded\n",
  '-- unrecorded')

m('a note\'s cancellation is not written down',
  C,
  "    values (v_cn.org_id, v_row.id, p_credit_note_id, v_take);\n",
  "    select v_cn.org_id, v_row.id, p_credit_note_id, v_take where false;  -- unrecorded\n",
  '-- unrecorded')

m('CONTROL: a comment in the note block',
  F,
  "  -- is released now, on the day of the reversal.\n",
  "  -- is released now, on the day of the reversal. (control)\n",
  '(control)')
