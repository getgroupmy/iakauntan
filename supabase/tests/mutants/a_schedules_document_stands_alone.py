# Mutants for 0933 -- a schedule's document names no other document's
# line: the snapshot leaves the ties out, and each raise clears them.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0933_a_schedules_document_stands_alone.sql \
#       supabase/tests/a_schedules_document_stands_alone.sql \
#       supabase/tests/mutants/a_schedules_document_stands_alone.py

N = 'snapshot_document'
R = 'raise_recurring_document'

DROP = ("             - 'source_line_id' - 'forecast_line_id' - 'credits_line_id'\n"
        "             - 'quantity_billed' - 'quantity_received'\n"
        "             order by l.line_no)\n"
        "      into v_lines\n")
for tbl, side in (('sales_document_lines', 'sale'), ('purchase_document_lines', 'bill')):
    m(f'{side}: the snapshot keeps the ties',
      N,
      DROP + f"      from public.{tbl} l where l.document_id = p_document_id;\n",
      "             - 'quantity_received'  -- ties kept\n"
      "             order by l.line_no)\n"
      "      into v_lines\n"
      f"      from public.{tbl} l where l.document_id = p_document_id;\n",
      '-- ties kept')

CLEAR = ("                  'source_line_id', null,\n"
         "                  'forecast_line_id', null,\n"
         "                  'credits_line_id', null,\n"
         "                  'quantity_billed', 0,\n"
         "                  'quantity_received', 0,\n")
for tbl, side in (('sales_document_lines', 'sale'), ('purchase_document_lines', 'bill')):
    m(f'{side}: a raise keeps a tie an older template carries',
      R,
      f"                null::public.{tbl},\n"
      "                v_line || jsonb_build_object(\n"
      "                  'id', gen_random_uuid(),\n"
      "                  'org_id', r.org_id,\n"
      "                  'document_id', v_doc,\n"
      "                  'line_no', v_no,\n"
      "                  'quantity_fulfilled', 0,\n"
      "                  'quantity_invoiced', 0,\n"
      "                  'cost_amount', 0,\n"
      "                  -- 0933: a template snapshotted before 0933 may still\n"
      "                  -- carry these; a schedule's document stands alone.\n" + CLEAR,
      f"                null::public.{tbl},\n"
      "                v_line || jsonb_build_object(\n"
      "                  'id', gen_random_uuid(),\n"
      "                  'org_id', r.org_id,\n"
      "                  'document_id', v_doc,\n"
      "                  'line_no', v_no,\n"
      "                  'quantity_fulfilled', 0,\n"
      "                  'quantity_invoiced', 0,\n"
      "                  'cost_amount', 0,  -- tie kept on raise\n",
      '-- tie kept on raise')

m('CONTROL: a comment in the snapshot',
  N,
  "             -- has been billed or received against it. A schedule's\n             -- documents stand alone.\n             - 'source_line_id' - 'forecast_line_id' - 'credits_line_id'\n             - 'quantity_billed' - 'quantity_received'\n             order by l.line_no)\n      into v_lines\n      from public.sales_document_lines l",
  "             -- has been billed or received against it. A schedule's (control)\n             -- documents stand alone.\n             - 'source_line_id' - 'forecast_line_id' - 'credits_line_id'\n             - 'quantity_billed' - 'quantity_received'\n             order by l.line_no)\n      into v_lines\n      from public.sales_document_lines l",
  '(control)')
