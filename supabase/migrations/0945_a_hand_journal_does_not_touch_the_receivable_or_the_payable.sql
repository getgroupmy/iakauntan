-- =====================================================================
-- iAkauntan :: 0945 a hand journal does not touch the receivable or the
-- payable
--
-- `post_manual_journal` -- the journal editor -- and a recurring
-- journal's template took any active postable account, the receivable
-- and payable control accounts included. What those hold is meant to be
-- what the invoices, bills, receipts and payments say: the aged
-- listings add up to them (`aged_balances.sql`), and a journal to one
-- leaves its listing no longer doing so. The contra (`0272`) was built
-- for the same reason: "a journal leaves both aged listings wrong".
--
-- Measured on 14 December 2026, locally, as the owner with the role
-- `authenticated`: an invoice of RM1000, then a manual journal Dr 1210
-- RM300 / Cr 4100 naming the customer -- allowed; the aged listing at
-- RM1000, 1210 at RM1300.
--
-- Production on 14 December: no manual or recurring journal on a
-- control account, and no recurring template at all.
--
-- Answered "refuse control accounts". A control account is one whose
-- subtype is `accounts_receivable` or `accounts_payable` -- what
-- `app.control_account_balance` foots the listings against, and what
-- `0912` already requires of any account a contact names as its own.
-- `app.control_account_in` names the first such account a set of lines
-- touches, with the refusal; `post_manual_journal` is restated from
-- `pg_get_functiondef` with only the lines marked 0945 added, and
-- `app.a_recurring_journal_keeps_off_control_accounts` refuses a
-- template that names one. Imports, opening balances, expenses and
-- client-account transactions have their own doors and are not
-- touched; a bad debt is written off with a credit note whose line is
-- on a bad-debt expense account.
-- =====================================================================

create or replace function app.control_account_in(p_org uuid, p_lines jsonb)
returns text
language sql
stable
security definer
set search_path = public, app, pg_temp
as $function$
  select a.code || ' ' || a.name || ' is a control account: what it holds is '
         || 'what the invoices, bills, receipts and payments say, and a journal '
         || 'to it leaves the aged listing no longer adding up to it. Use a '
         || 'document instead -- a credit note (a bad debt is written off with '
         || 'its line on a bad-debt expense account) or a debit note.'
    from jsonb_array_elements(case when jsonb_typeof(p_lines) = 'array'
                                   then p_lines else '[]'::jsonb end) l
    join public.accounts a
      on a.id = nullif(l ->> 'account_id', '')::uuid
     and a.org_id = p_org
   where a.account_subtype in ('accounts_receivable', 'accounts_payable')
   order by a.code
   limit 1
$function$;

revoke all on function app.control_account_in(uuid, jsonb)
  from public, anon, authenticated;

create or replace function app.a_recurring_journal_keeps_off_control_accounts()
returns trigger
language plpgsql
security definer
set search_path = public, app, pg_temp
as $function$
declare
  v_ctrl text;
begin
  v_ctrl := app.control_account_in(new.org_id, new.template -> 'lines');
  if v_ctrl is not null then
    raise exception '%', v_ctrl using errcode = '23514';
  end if;
  return new;
end;
$function$;

revoke all on function app.a_recurring_journal_keeps_off_control_accounts()
  from public, anon, authenticated;

create trigger a_recurring_journal_keeps_off_control_accounts
  before insert or update of template, org_id on public.recurring_journals
  for each row execute function app.a_recurring_journal_keeps_off_control_accounts();

CREATE OR REPLACE FUNCTION public.post_manual_journal(p_org_id uuid, p_entry_date date, p_lines jsonb, p_description text, p_reference text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_ctrl  text;  -- 0945
  v_line  jsonb;
  v_count integer := 0;
  v_bad   integer;
begin
  if not app.can_post(p_org_id) then
    raise exception 'Insufficient privileges to post to the ledger'
      using errcode = '42501';
  end if;

  if coalesce(btrim(p_description), '') = '' then
    raise exception 'A manual journal needs a description'
      using errcode = '23514';
  end if;

  if jsonb_typeof(p_lines) <> 'array' then
    raise exception 'Lines must be an array' using errcode = '22023';
  end if;

  -- Two lines is the floor for a journal: one line cannot balance
  -- against anything, and the internal function would reject it with a
  -- message about debits and credits rather than about the shape of
  -- what was sent.
  if jsonb_array_length(p_lines) < 2 then
    raise exception 'A journal needs at least two lines'
      using errcode = '23514';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_count := v_count + 1;

    if nullif(v_line ->> 'account_id', '') is null then
      raise exception 'Line % has no account', v_count using errcode = '23514';
    end if;

    if coalesce((v_line ->> 'debit')::numeric, 0) < 0
       or coalesce((v_line ->> 'credit')::numeric, 0) < 0 then
      raise exception
        'Line % has a negative amount; reverse it with the other column',
        v_count using errcode = '23514';
    end if;

    if coalesce((v_line ->> 'debit')::numeric, 0) > 0
       and coalesce((v_line ->> 'credit')::numeric, 0) > 0 then
      raise exception 'Line % is both a debit and a credit', v_count
        using errcode = '23514';
    end if;
  end loop;

  -- The account must be this organization's and must be one you can
  -- post to. `create_gl_entry_internal` stamps `org_id` from its own
  -- argument and never looks at where the account came from, so without
  -- this a crafted call could hang a line off another organization's
  -- account, or off a header that every report sums over its children.
  select count(*) into v_bad
    from jsonb_array_elements(p_lines) l
    left join public.accounts a
      on a.id = (l ->> 'account_id')::uuid and a.org_id = p_org_id
   where a.id is null or a.is_group or not a.is_active;

  if v_bad > 0 then
    raise exception 'A line names an account that is not an active postable account of this organization'
      using errcode = '23514';
  end if;

  -- 0945. Nor the receivable or the payable: what they hold is what the
  -- documents say, and the aged listings add up to them.
  v_ctrl := app.control_account_in(p_org_id, p_lines);
  if v_ctrl is not null then
    raise exception '%', v_ctrl using errcode = '23514';
  end if;

  -- Currency is deliberately not an argument. A manual journal is
  -- written in the books' own currency; a foreign entry belongs to the
  -- document that created the exposure, and revaluing it is
  -- `revalue_foreign_balances`, not something to retype by hand.
  return app.create_gl_entry_internal(
    p_org_id      => p_org_id,
    p_entry_date  => p_entry_date,
    p_source      => 'manual'::app.journal_source,
    p_lines       => p_lines,
    p_description => btrim(p_description),
    p_reference   => nullif(btrim(p_reference), ''),
    p_currency    => app.base_currency(p_org_id));
end;
$function$;
