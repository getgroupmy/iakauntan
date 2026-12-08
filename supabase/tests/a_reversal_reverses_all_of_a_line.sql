-- =====================================================================
-- iAkauntan :: a reversal reverses all of a line (0930)
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/a_reversal_reverses_all_of_a_line.sql
--
-- `reverse_gl_entry` swapped a line's ringgit and copied nothing else
-- that the line said. A USD bill with tax, a project, a department and
-- a matter, reversed, netted to nought in ringgit and in nothing else:
-- the foreign balances, the projects, the departments and the matter
-- ledger each kept half of a pair. As the owner with the role
-- `authenticated`.
--
-- Nothing is written; the file rolls back.
-- =====================================================================
\set ON_ERROR_STOP on

begin;

\i supabase/tests/_helpers.sql

create temporary table t_rv (org uuid, entry uuid, plain uuid, exp uuid, tax uuid, ap uuid, matter uuid);
grant select on t_rv to authenticated;

do $$
declare r t_rv; v_client uuid;
begin
  perform pg_temp.sign_in_as(pg_temp.test_user());
  r.org := pg_temp.test_org('Balik Semua Sdn Bhd');
  perform public.create_fiscal_year(r.org, date_trunc('year', pg_temp.today())::date);
  perform pg_temp.open_years(r.org, pg_temp.today() - 30, pg_temp.today() + 30);
  select id into r.exp from public.accounts where org_id = r.org and code = '6200';
  select id into r.tax from public.accounts where org_id = r.org and code = '1410';
  select id into r.ap  from public.accounts where org_id = r.org and code = '2120';

  insert into public.contacts (org_id, code, name, contact_type)
  values (r.org, 'CL1', 'Puan Aminah', 'customer') returning id into v_client;
  insert into public.matters (org_id, matter_no, name, client_id, fee_earner)
  values (r.org, 'M-1', 'Jual rumah', v_client, pg_temp.test_user())
  returning id into r.matter;

  -- A USD 1,000 bill at 4.20: the expense on a project, a department
  -- and a matter; RM252 of input tax; the payable in dollars.
  r.entry := app.create_gl_entry_internal(r.org, pg_temp.today(), 'purchase_bill'::app.journal_source,
    jsonb_build_array(
      jsonb_build_object('account_id', r.exp, 'debit', 4200, 'credit', 0,
                         'fc_debit', 1000, 'fc_credit', 0, 'project_code', 'P-1',
                         'department_code', 'D-1', 'matter_id', r.matter, 'description', 'Belanja'),
      jsonb_build_object('account_id', r.tax, 'debit', 252, 'credit', 0,
                         'fc_debit', 60, 'fc_credit', 0, 'tax_amount', 252, 'description', 'Cukai'),
      jsonb_build_object('account_id', r.ap, 'debit', 0, 'credit', 4452,
                         'fc_debit', 0, 'fc_credit', 1060, 'description', 'Hutang')),
    'Bil USD', null, null, null, 'USD', 4.2);

  -- And a journal in ringgit with none of them.
  r.plain := app.create_gl_entry_internal(r.org, pg_temp.today(), 'manual'::app.journal_source,
    jsonb_build_array(
      jsonb_build_object('account_id', r.exp, 'debit', 100, 'credit', 0),
      jsonb_build_object('account_id', r.ap, 'debit', 0, 'credit', 100)),
    'Biasa');

  insert into t_rv select r.*;
end $$;

select set_config('request.jwt.claims',
  json_build_object('sub', pg_temp.test_user(), 'role', 'authenticated')::text, true);
set local role authenticated;

do $$
declare d t_rv; v_rev uuid; v_rev2 uuid;
begin
  select * into d from t_rv;
  v_rev := public.reverse_gl_entry(d.entry);

  perform pg_temp.check_eq('the pair nets to nought in ringgit, as it always did',
    (select sum(debit - credit) from public.gl_lines where entry_id in (d.entry, v_rev)),
    0::numeric);

  -- In dollars, account by account.
  perform pg_temp.check_eq('the payable''s dollars are taken back',
    (select sum(fc_debit - fc_credit) from public.gl_lines where entry_id in (d.entry, v_rev) and account_id = d.ap),
    0::numeric);
  perform pg_temp.check_eq('and the expense''s',
    (select sum(fc_debit - fc_credit) from public.gl_lines where entry_id in (d.entry, v_rev) and account_id = d.exp),
    0::numeric);
  perform pg_temp.check_eq('the reversal of the payable is a dollar debit, as the original was a dollar credit',
    (select fc_debit::text || '/' || fc_credit::text from public.gl_lines where entry_id = v_rev and account_id = d.ap),
    '1060.00/0.00');

  -- The tax figure goes with its line, so the pair nets by side.
  perform pg_temp.check_eq('the tax figure is on the reversal too',
    (select tax_amount from public.gl_lines where entry_id = v_rev and account_id = d.tax),
    252::numeric);
  perform pg_temp.check_eq('and nets to nought by the side each line is on',
    (select sum(tax_amount * sign(debit - credit)) from public.gl_lines where entry_id in (d.entry, v_rev)),
    0::numeric);

  -- The dimensions.
  perform pg_temp.check_eq('project P-1 nets to nought',
    (select sum(debit - credit) from public.gl_lines where entry_id in (d.entry, v_rev) and project_code = 'P-1'),
    0::numeric);
  perform pg_temp.check_eq('department D-1 nets to nought',
    (select sum(debit - credit) from public.gl_lines where entry_id in (d.entry, v_rev) and department_code = 'D-1'),
    0::numeric);
  perform pg_temp.check_eq('and the matter''s ledger',
    (select sum(debit - credit) from public.gl_lines where entry_id in (d.entry, v_rev) and matter_id = d.matter),
    0::numeric);
  perform pg_temp.check_eq('nothing of it lands in no project',
    (select coalesce(sum(debit - credit), 0) from public.gl_lines where entry_id = v_rev and account_id = d.exp and project_code is null),
    0::numeric);

  -- A plain journal is reversed as it always was.
  v_rev2 := public.reverse_gl_entry(d.plain);
  perform pg_temp.check_eq('a journal with none of them is reversed as before',
    (select count(*) from public.gl_lines
      where entry_id = v_rev2 and fc_debit = 0 and fc_credit = 0 and tax_amount = 0
        and project_code is null and department_code is null and matter_id is null),
    2::bigint);
  perform pg_temp.check_eq('and nets',
    (select sum(debit - credit) from public.gl_lines where entry_id in (d.plain, v_rev2)),
    0::numeric);
end $$;

reset role;
rollback;
