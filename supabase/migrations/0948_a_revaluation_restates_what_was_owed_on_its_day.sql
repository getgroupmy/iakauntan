-- =====================================================================
-- iAkauntan :: 0948 a revaluation restates what was owed on its day
--
-- `revalue_foreign_balances` and `fx_revaluation_preview` read each
-- foreign document's `balance_amount` -- what is owed TODAY -- and gave
-- every sales document the sign of an invoice. Three things followed:
--
--   * a month closed late was restated with the next month's balances:
--     an invoice paid on 15 April, March revalued on the 20th -- nothing
--     posted, though USD10,000 was owed on 31 March and the aged listing
--     for that day says so; March's balance sheet and P&L missed a
--     RM5,000 loss that April then booked as realised;
--   * a credit note was restated as more money owed, at its whole total
--     however much of it had been used: USD12,000 invoiced, USD2,000
--     credited, 4.70 -> 4.20 -- a revaluation of -RM7,000 where -RM5,000
--     was right;
--   * foreign cash received or paid and not yet applied to anything was
--     never restated at all.
--
-- Measured on 14 December 2026, locally, as the owner with the role
-- `authenticated`. Production on 14 December: no foreign-currency
-- document and no revaluation.
--
-- Answered "measure from the aged listing". `report_ar_aging` and
-- `report_ap_aging` already rebuild what was owed on a day from the
-- settlements dated by then, sign a credit note and unapplied cash as
-- credits, and foot to the control accounts with `base_outstanding` --
-- so both functions now restate exactly their foreign-currency rows,
-- booked at that figure. 0947's revaluation line is in the base
-- currency and drops out with the ringgit rows.
--
-- Both restated from `pg_get_functiondef` with only the lines marked
-- 0948 replacing the item queries.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.revalue_foreign_balances(p_org_id uuid, p_as_at date DEFAULT app.today())
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare
  v_base     character(3);
  v_prior    uuid;
  v_entries  jsonb := '[]'::jsonb;
  v_gain     numeric(18, 2) := 0;
  v_loss     numeric(18, 2) := 0;
  v_entry_id uuid;
  r          record;
  v_next     uuid;  -- 0947
begin
  if not app.can_post(p_org_id) then
    raise exception 'Insufficient privileges to post' using errcode = '42501';
  end if;

  v_base := app.base_currency(p_org_id);

  -- Undo the standing revaluation first, dated the same day, so this run
  -- measures from the booked rates rather than from the last estimate.
  -- 0947. Since every revaluation is undone the next day, the only one
  -- this can find is one posted before 0947, with no reversal at all.
  select e.id into v_prior
    from public.gl_entries e
   where e.org_id = p_org_id and e.source = 'fx_revaluation'
     and e.status = 'posted' and e.is_reversal = false
     and not exists (select 1 from public.gl_entries x
                      where x.reversed_entry_id = e.id and x.status = 'posted')
   order by e.entry_date desc, e.created_at desc
   limit 1;

  if v_prior is not null then
    perform public.reverse_gl_entry(v_prior, p_as_at);
  end if;

  -- Receivables, then payables, grouped by the account and contact they
  -- sit against so the subledger still agrees with the nominal after
  -- the adjustment.
  for r in
    -- 0948. What was owed ON THE DAY, as the aged listings work it out:
    -- rebuilt from the settlements dated by then rather than read off
    -- today's `balance_amount`, so a month closed late after the money
    -- came in is still restated; a credit note at minus what is left of
    -- it, not plus its whole total; and cash received or paid and not
    -- yet applied restated too. Booked at what the listing books it at,
    -- which is what it foots to the control account with. A revaluation
    -- line in the listing is in the base currency and falls out with it.
    with items as (
      select coalesce(c.receivable_account_id,
               (select id from public.accounts
                 where org_id = p_org_id and code = '1210')) as account_id,
             g.contact_id, g.currency,  -- 0948
             g.outstanding as amount, g.base_outstanding as booked  -- 0948
        from public.report_ar_aging(p_org_id, p_as_at) g  -- 0948
        join public.contacts c on c.id = g.contact_id  -- 0948
       where g.currency <> v_base  -- 0948
      union all
      select coalesce(c.payable_account_id,
               (select id from public.accounts
                 where org_id = p_org_id and code = '2110')),
             g.contact_id, g.currency,  -- 0948
             -g.outstanding, -g.base_outstanding  -- 0948
        from public.report_ap_aging(p_org_id, p_as_at) g  -- 0948
        join public.contacts c on c.id = g.contact_id  -- 0948
       where g.currency <> v_base  -- 0948
    )
    select i.account_id, i.contact_id, i.currency,
           round(sum(i.amount * app.exchange_rate_for(p_org_id, i.currency, p_as_at)), 2)  -- 0948
             - sum(i.booked) as diff  -- 0948
      from items i
     group by i.account_id, i.contact_id, i.currency
    having round(sum(i.amount * app.exchange_rate_for(p_org_id, i.currency, p_as_at)), 2)  -- 0948
             - sum(i.booked) <> 0  -- 0948
  loop
    -- The sign carries the meaning and does not need a second rule:
    -- amounts were signed positive for receivables and negative for
    -- payables above, so a positive difference is always more asset or
    -- less liability, which is always a gain.
    if r.diff > 0 then
      v_entries := v_entries || jsonb_build_object(
        'account_id', r.account_id,
        'description', 'Revaluation of ' || r.currency || ' balance',
        'debit', r.diff, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0,
        'contact_id', r.contact_id);
      v_gain := v_gain + r.diff;
    else
      v_entries := v_entries || jsonb_build_object(
        'account_id', r.account_id,
        'description', 'Revaluation of ' || r.currency || ' balance',
        'debit', 0, 'credit', -r.diff, 'fc_debit', 0, 'fc_credit', 0,
        'contact_id', r.contact_id);
      v_loss := v_loss + (-r.diff);
    end if;
  end loop;

  -- 0947. And less what is already in effect on this day: a run earlier
  -- today for the same date, still standing until tomorrow's reversal.
  -- Without this a rerun -- a rate corrected, say -- would count the day
  -- twice. Taken from the ledger, by account and contact, which is how
  -- the lines above are posted.
  for r in  -- 0947
    select l.account_id, l.contact_id,  -- 0947
           -sum(l.debit - l.credit) as diff  -- 0947
      from public.gl_lines l  -- 0947
      join public.gl_entries e on e.id = l.entry_id  -- 0947
     where e.org_id = p_org_id and e.source = 'fx_revaluation'  -- 0947
       and e.status = 'posted' and e.entry_date <= p_as_at  -- 0947
       and l.contact_id is not null  -- 0947
     group by l.account_id, l.contact_id  -- 0947
    having sum(l.debit - l.credit) <> 0  -- 0947
  loop  -- 0947
    v_entries := v_entries || jsonb_build_object(  -- 0947
      'account_id', r.account_id,  -- 0947
      'description', 'Less the revaluation already in effect at ' || p_as_at,  -- 0947
      'debit', greatest(r.diff, 0), 'credit', greatest(-r.diff, 0),  -- 0947
      'fc_debit', 0, 'fc_credit', 0, 'contact_id', r.contact_id);  -- 0947
    if r.diff > 0 then  -- 0947
      v_gain := v_gain + r.diff;  -- 0947
    else  -- 0947
      v_loss := v_loss - r.diff;  -- 0947
    end if;  -- 0947
  end loop;  -- 0947

  if v_gain = 0 and v_loss = 0 then
    return null;
  end if;

  -- 0947. A rerun at the same rates moves nothing: what is in effect
  -- already is what this run would put there.
  if not exists (  -- 0947
    select 1 from jsonb_array_elements(v_entries) x  -- 0947
     where x ->> 'contact_id' is not null  -- 0947
     group by x ->> 'account_id', x ->> 'contact_id'  -- 0947
    having sum((x ->> 'debit')::numeric - (x ->> 'credit')::numeric) <> 0)  -- 0947
  then  -- 0947
    return null;  -- 0947
  end if;  -- 0947

  -- 0947. Undone the next day, so the day after this one is measured
  -- from the booked rates again: a receipt books its exchange
  -- difference against the rate its invoice was posted at, and with
  -- the revaluation still standing that difference was counted twice.
  -- Asked before anything is posted, in words, rather than left to the
  -- reverser's own refusal at the end.
  v_next := app.period_for_date(p_org_id, p_as_at + 1);  -- 0947
  if v_next is null or not exists (  -- 0947
    select 1 from public.fiscal_periods fp  -- 0947
     where fp.id = v_next and fp.status = 'open')  -- 0947
  then  -- 0947
    raise exception  -- 0947
      'A revaluation at % is undone the next day, %, and no open period '  -- 0947
      'covers that day. Open it, or create the next fiscal year, and run '  -- 0947
      'the revaluation again.',  -- 0947
      to_char(p_as_at, 'DD Mon YYYY'), to_char(p_as_at + 1, 'DD Mon YYYY')  -- 0947
      using errcode = '23514';  -- 0947
  end if;  -- 0947

  -- Gains and losses are stated separately rather than netted. A year
  -- with RM 80,000 of each is not the same year as one with neither,
  -- and netting to zero would say it was.
  if v_gain <> 0 then
    v_entries := v_entries || jsonb_build_object(
      'account_id', app.fx_account(p_org_id, true),
      'description', 'Unrealised exchange gain at ' || p_as_at,
      'debit', 0, 'credit', v_gain, 'fc_debit', 0, 'fc_credit', 0);
  end if;
  if v_loss <> 0 then
    v_entries := v_entries || jsonb_build_object(
      'account_id', app.fx_account(p_org_id, false),
      'description', 'Unrealised exchange loss at ' || p_as_at,
      'debit', v_loss, 'credit', 0, 'fc_debit', 0, 'fc_credit', 0);
  end if;

  v_entry_id := app.create_gl_entry_internal(
    p_org_id, p_as_at, 'fx_revaluation'::app.journal_source, v_entries,
    'Revaluation of foreign balances at ' || p_as_at,
    null, null, null, v_base, 1);

  perform app.reverse_gl_entry_internal(v_entry_id, p_as_at + 1);  -- 0947

  return v_entry_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.fx_revaluation_preview(p_org_id uuid, p_as_at date DEFAULT app.today())
 RETURNS TABLE(currency character, closing_rate numeric, documents integer, booked numeric, restated numeric, difference numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
declare v_base character(3);
begin
  if not app.is_staff_member(p_org_id) then
    raise exception 'Not a member of organization %', p_org_id
      using errcode = '42501';
  end if;
  v_base := app.base_currency(p_org_id);

  return query
  -- 0948. The same items the revaluation itself restates: what the aged
  -- listings say was owed on the day, booked as they book it.
  with open_items as (
    select g.currency, g.outstanding as amount, g.base_outstanding as booked  -- 0948
      from public.report_ar_aging(p_org_id, p_as_at) g  -- 0948
     where g.currency <> v_base  -- 0948
    union all
    select g.currency, -g.outstanding, -g.base_outstanding  -- 0948
      from public.report_ap_aging(p_org_id, p_as_at) g  -- 0948
     where g.currency <> v_base  -- 0948
  )
  select o.currency,
         app.exchange_rate_for(p_org_id, o.currency, p_as_at),
         count(*)::integer,
         sum(o.booked),  -- 0948
         round(sum(o.amount * app.exchange_rate_for(p_org_id, o.currency, p_as_at)), 2),
         round(sum(o.amount * app.exchange_rate_for(p_org_id, o.currency, p_as_at)), 2)  -- 0948
           - sum(o.booked)  -- 0948
    from open_items o
   group by o.currency
   order by o.currency;
end;
$function$;
