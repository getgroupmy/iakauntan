-- =====================================================================
-- iAkauntan :: 0940 a sale paid for is still a sale
--
-- `report_sales_by_person` -- sales, credits and commission by
-- salesperson -- counted a document only while its status was exactly
-- 'posted'. Paying an invoice moves it to 'partial' and then
-- 'completed', and a credit note set against an invoice moves the same
-- way; each then left the report.
--
-- Measured on 13 December 2026, locally, as the owner with the role
-- `authenticated`: RM1000 and RM500 invoiced for one salesperson at
-- 10%, the first paid in full and the second in part. The report gave
-- him RM0 of sales and RM0 of commission; the ledger held RM1500 of
-- revenue.
--
-- Production on 13 December: no salesperson yet, and 67 of 194 posted
-- sales documents already partial or completed.
--
-- Answered "count every posted state". The function is restated from
-- `pg_get_functiondef` with only the lines marked 0940 changed: posted,
-- partial and completed are all counted; a draft and a void are not.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.report_sales_by_person(p_org_id uuid, p_from date, p_to date DEFAULT app.today())
 RETURNS TABLE(salesperson_id uuid, code text, name text, is_active boolean, invoiced numeric, credited numeric, net_sales numeric, documents integer, commission_rate numeric, commission numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
begin
  if not app.can_read_ledger(p_org_id) then
    raise exception 'Not allowed to read the ledger of organization %', p_org_id
      using errcode = '42501';
  end if;

  return query
  with sold as (
    select d.salesperson_id as person,
           -- 0750. A debit note is an extra charge on a sale and posts
           -- revenue like one, so it is invoiced, and whoever made the
           -- sale is credited with it. Left out, the report stopped
           -- footing to the profit and loss the moment one was raised.
           sum(case when d.doc_type in ('invoice', 'debit_note')
                    then d.total_amount * d.exchange_rate else 0 end) as inv,
           sum(case when d.doc_type in ('credit_note', 'refund_note')
                    then d.total_amount * d.exchange_rate else 0 end) as crd,
           count(*)::integer as docs
      from public.sales_documents d
     where d.org_id = p_org_id
       and d.doc_date between p_from and p_to
       -- 0940. Every state a document reaches the ledger in, not only
       -- the first: paid, an invoice moves on to partial or completed,
       -- and was dropped from its salesperson's sales and commission.
       and d.status in ('posted', 'partial', 'completed')
       and d.deleted_at is null
       and d.doc_type in ('invoice', 'debit_note', 'credit_note', 'refund_note')
     group by d.salesperson_id)
  select s.id, s.code, s.name, s.is_active,
         coalesce(sold.inv, 0),
         coalesce(sold.crd, 0),
         coalesce(sold.inv, 0) - coalesce(sold.crd, 0),
         coalesce(sold.docs, 0),
         s.commission_rate,
         case when s.commission_rate is null then null
              else round((coalesce(sold.inv, 0) - coalesce(sold.crd, 0))
                         * s.commission_rate / 100, 2) end
    from public.salespeople s
    left join sold on sold.person = s.id
   where s.org_id = p_org_id

  union all

  -- The unattributed line, and it is the point of the report rather than
  -- a tidy-up. A business that thinks it is tracking commission needs to
  -- see the sales nobody was credited with, because that is the number
  -- an argument will be about.
  select null::uuid, null, 'Not attributed', true,
         coalesce(sold.inv, 0),
         coalesce(sold.crd, 0),
         coalesce(sold.inv, 0) - coalesce(sold.crd, 0),
         coalesce(sold.docs, 0),
         null::numeric, null::numeric
    from sold
   where sold.person is null

   order by 7 desc nulls last, 3;
end;
$function$;
