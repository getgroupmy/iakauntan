# Mutants for 0936 -- a void undoes every movement its document made and
# reverses every journal they were posted under; a bundle's batch part
# comes back to the batch its sale took.
#
#     python3 scripts/mutate_sql.py \
#       supabase/migrations/0936_a_void_puts_the_goods_back.sql \
#       supabase/tests/a_void_puts_the_goods_back.sql \
#       supabase/tests/mutants/a_void_puts_the_goods_back.py

F = 'void_sales_document'
G = 'materialise_movement_lots'

m('nothing comes back',
  F,
  "     and m.source_id = v_doc.id\n     and m.movement_type in",
  "     and false  -- nothing back\n     and m.movement_type in",
  '-- nothing back')

m('a bundle\'s parts do not come back',
  F,
  "     and m.source_table in ('sales_documents', 'sales_bundles')\n     and m.source_id = v_doc.id\n     and m.movement_type in",
  "     and m.source_table in ('sales_documents')  -- no parts\n     and m.source_id = v_doc.id\n     and m.movement_type in",
  '-- no parts')

m('a bundle\'s own journal is not reversed',
  F,
  "       and e.id is distinct from v_doc.gl_entry_id\n",
  "       and false  -- parts' journal kept\n",
  "-- parts' journal kept")

m('the document\'s own journal is reversed twice',
  F,
  "       and e.id is distinct from v_doc.gl_entry_id\n",
  "       and true  -- twice\n",
  '-- twice')

m('the goods come back at today\'s cost',
  F,
  "         m.item_id, m.warehouse_id, -m.quantity, m.unit_cost,\n",
  "         m.item_id, m.warehouse_id, -m.quantity, (select i.average_cost from public.items i where i.id = m.item_id),  -- cost now\n",
  '-- cost now')

m('the goods go out again instead',
  F,
  "         m.item_id, m.warehouse_id, -m.quantity, m.unit_cost,\n",
  "         m.item_id, m.warehouse_id, m.quantity, m.unit_cost,  -- out again\n",
  '-- out again')

m('dated with the sale',
  F,
  "         greatest(app.today(), m.movement_date),\n",
  "         m.movement_date,  -- sale's day\n",
  "-- sale's day")

m('dated today, though the sale is ahead',
  F,
  "         greatest(app.today(), m.movement_date),\n",
  "         app.today(),  -- today regardless\n",
  '-- today regardless')

m('a delivery undone is called a delivery',
  F,
  "           when 'sales_delivery' then 'sales_return'\n",
  "           when 'sales_delivery' then 'sales_delivery'  -- same name\n",
  '-- same name')

m('a return undone is called a return',
  F,
  "           when 'sales_return'   then 'sales_delivery'\n",
  "           when 'sales_return'   then 'sales_return'  -- same name\n",
  '-- same name')

m('a part assembled out is called out again',
  F,
  "           when 'assembly_out'   then 'assembly_in'\n",
  "           when 'assembly_out'   then 'assembly_out'  -- same name\n",
  '-- same name')

m('not tied to the reversal',
  F,
  "         (select r.id from public.gl_entries r\n           where r.reversed_entry_id = m.gl_entry_id\n",
  "         (select null::uuid from public.gl_entries r  -- untied\n           where r.reversed_entry_id = m.gl_entry_id\n",
  '-- untied')

m('not on the line',
  F,
  "         m.source_table, m.source_id, m.source_line_id,\n",
  "         m.source_table, m.source_id, null,  -- no line\n",
  '-- no line')

m('a bundle\'s batch part has no batch to go back to',
  G,
  "  if new.source_table in ('pos_sales', 'sales_bundles') and new.quantity > 0 then\n",
  "  if new.source_table in ('pos_sales') and new.quantity > 0 then  -- POS only\n",
  '-- POS only')

m('a bundle\'s batch part looks for a POS sale\'s batches',
  G,
  "         where m.source_table = new.source_table  -- 0936\n",
  "         where m.source_table = 'pos_sales'  -- POS batches\n",
  '-- POS batches')

m('CONTROL: a comment in the void',
  F,
  "  -- of the reversal and tied to it, so the shelf moves by what 1310\n",
  "  -- of the reversal and tied to it, so the shelf moves by what 1310 (control)\n",
  '(control)')
