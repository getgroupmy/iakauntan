# Mutants for 0937 -- a void cancels the months its schedule has still
# to release and takes back, account by account, what it already has.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0937_a_void_stops_the_revenue_it_was_earning.sql \
#       supabase/tests/a_void_stops_the_revenue_it_was_earning.sql \
#       supabase/tests/mutants/a_void_stops_the_revenue_it_was_earning.py

F = 'void_sales_document'

m('nothing recognised is taken back',
  F,
  "    if v_back > 0 then\n",
  "    if false then  -- kept\n",
  '-- kept')

m('the months to come are taken back instead',
  F,
  "               and p.gl_entry_id is not null\n",
  "               and p.gl_entry_id is null  -- wrong months\n",
  '-- wrong months')

m('the months to come keep running',
  F,
  "       set cancelled_amount = p.amount,\n",
  "       set cancelled_amount = p.cancelled_amount,  -- still running\n",
  '-- still running')

m('the months recognised are marked cancelled too',
  F,
  "       and p.gl_entry_id is null\n       and p.amount > p.cancelled_amount;\n",
  "       and true  -- all months\n       and p.amount > p.cancelled_amount;\n",
  '-- all months')

m('the void is not named as what cancelled them',
  F,
  "           cancelled_by_id  = v_doc.id\n",
  "           cancelled_by_id  = null  -- unnamed\n",
  '-- unnamed')

m('taken back on the invoice\'s own day',
  F,
  "    v_on := greatest(app.today(),\n",
  "    v_on := least(app.today(),  -- invoice's day\n",
  "-- invoice's day")

m('taken back all to the first account',
  F,
  "             'account_id', x.revenue_account_id,\n",
  "             'account_id', (select p.revenue_account_id from public.revenue_schedule_periods p where p.document_id = v_doc.id order by p.revenue_account_id limit 1),  -- one account\n",
  '-- one account')

m('taken back the wrong way round',
  F,
  "          'debit', 0, 'credit', v_back)) || v_taken,\n",
  "          'debit', v_back, 'credit', 0)) || (select jsonb_agg(x - 'debit' - 'credit' || jsonb_build_object('debit', 0, 'credit', x->'debit')) from jsonb_array_elements(v_taken) x),  -- reversed\n",
  '-- reversed')

m('CONTROL: a comment in the schedule block',
  F,
  "  -- releasing a void sale into revenue every month.\n",
  "  -- releasing a void sale into revenue every month. (control)\n",
  '(control)')
