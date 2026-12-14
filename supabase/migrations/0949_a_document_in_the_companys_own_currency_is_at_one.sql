-- =====================================================================
-- iAkauntan :: 0949 a document in the company's own currency is at one
--
-- Posting multiplies a document's figures by its `exchange_rate`
-- whatever its currency -- `app.post_sales_document_internal` takes
-- `coalesce(exchange_rate, 1)` and never asks whether the document is
-- foreign. Nothing kept a ringgit document's rate at 1: the columns
-- check only that a rate is above nought.
--
-- Measured on 14 December 2026, locally, as the owner with the role
-- `authenticated`: a ringgit invoice of RM1,000 saved at a rate of 4.50
-- and posted -- RM4,500 to the receivable and RM4,500 of revenue. And
-- the editor could make one: it asks for a foreign rate and landed the
-- answer whenever it came, so switching to dollars and back before the
-- lookup returned left the dollar rate on the ringgit document. Direct
-- writes and imports could set any rate at all.
--
-- Production on 14 December: no document in its company's own
-- currency with a rate other than 1, on sales, purchase, receipts or
-- payments.
--
-- Answered "refuse it, and fix the race". Every table whose rows post
-- at their own rate -- sales and purchase documents, receipts and
-- payments, deposits, expenses and withholding certificates -- refuses
-- a row in the company's base currency at any rate but 1, in words.
-- The editor drops a rate lookup answered after a newer question
-- (`document_editor.dart`).
-- =====================================================================

create or replace function app.a_base_currency_document_is_at_one()
returns trigger
language plpgsql
security definer
set search_path = public, app, pg_temp
as $$
declare
  v_row  jsonb := to_jsonb(new);
  v_base character(3);
  v_rate numeric;
begin
  v_base := app.base_currency((v_row ->> 'org_id')::uuid);
  v_rate := (v_row ->> 'exchange_rate')::numeric;
  if v_row ->> 'currency' = v_base and v_rate is distinct from 1 then
    raise exception
      'This is in %, the company''s own currency, so its exchange rate is 1 '
      'and not %. A rate converts another currency into %; posted at %, every '
      'figure on it would be multiplied by it.',
      v_base, trim(trailing '.' from trim(trailing '0' from v_rate::text)),
      v_base, trim(trailing '.' from trim(trailing '0' from v_rate::text))
      using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function app.a_base_currency_document_is_at_one()
  from public, anon, authenticated;

-- Named to fire LAST of each table's BEFORE triggers, which run in name
-- order: a posted document whose rate somebody tries to rewrite is
-- refused for being posted -- by `refuse_posted_change`,
-- `a_posted_expense_is_kept` and the rest -- before it is refused for
-- the rate. Named `a_base_currency_...` it answered first, and the two
-- tests that prove a posted rate is frozen heard the wrong refusal.

create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.sales_documents
  for each row execute function app.a_base_currency_document_is_at_one();
create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.purchase_documents
  for each row execute function app.a_base_currency_document_is_at_one();
create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.receipts
  for each row execute function app.a_base_currency_document_is_at_one();
create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.purchase_payments
  for each row execute function app.a_base_currency_document_is_at_one();
create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.deposit_notes
  for each row execute function app.a_base_currency_document_is_at_one();
create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.expenses
  for each row execute function app.a_base_currency_document_is_at_one();
create trigger within_its_own_currency_a_document_is_at_one
  before insert or update of currency, exchange_rate, org_id on public.withholding_certificates
  for each row execute function app.a_base_currency_document_is_at_one();
