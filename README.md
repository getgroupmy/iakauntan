# iAkauntan

Accounting and CRM for Malaysian businesses, with LHDN e-Invoice (MyInvois)
built in. Flutter client for web, Android and iOS on a Supabase backend.

Modelled on what AutoCount and SQL Accounting do for the Malaysian SME
market — double-entry books, the full sales and purchase cycle, SST, and
inventory — with e-Invoice treated as part of the invoice lifecycle rather
than a bolt-on.

---

## What is here

```
app/                  Flutter client (web + mobile)
supabase/
  migrations/         Schema, RLS, business logic, reports  (numbered, append-only)
  tests/              SQL assertions, run in CI on a throwaway stack
  functions/          Deno edge functions (MyInvois, email, OCR, push, …)
docs/api/             The HTTP surface, generated from the catalog
```

**The API is described in `docs/api/`.** `openapi.json` and `llms.txt`
cover every function and table a tenant's own token can reach — 662 and
329 of them — and both are generated from `pg_proc` by
`scripts/generate_api_description.py` and checked against the schema in
CI, so neither can drift from what the database will actually do.
Do not edit them by hand.

**Supabase project:** `ewwcgtnniwqndrzukksm` (`iakauntan`, ap-northeast-2)
All migrations and the edge function are already deployed there.

---

## Accounting model

Everything posts through one entry point, `create_gl_entry()`, into
`gl_entries` / `gl_lines`. A deferred constraint trigger refuses to commit
an unbalanced journal, so the ledger cannot drift.

| Area | Covered |
| --- | --- |
| Sales | Quotation → Sales Order → Delivery Order → Invoice → Receipt, plus credit, debit and refund notes |
| Purchases | Purchase Request → PO → Goods Received → Bill → Payment |
| General ledger | Double entry, fiscal years and periods, period locking, journal reversal, recurring journals |
| Inventory | Weighted-average costing, multi-warehouse stock levels, stock takes, automatic COGS on posting |
| Banking | Bank accounts, statement lines, reconciliation, expense claims |
| CRM | Leads, pipelines, opportunities with stage history, activities |
| Reports | Trial balance, P&L, balance sheet, AR/AP ageing, stock valuation, SST summary |
| Point of sale | Five screens for five readers — till, floor plan, kitchen display, appointment diary, customer order board — over outlets, counted shifts, retail variants and barcodes, loyalty, tables and modifiers, bookings and memberships, offline capture and self-service kiosk — `docs/pos.md` |

Malaysian specifics: MPERS-aligned default chart of accounts, SST tax codes
(service tax 8% / 6%, sales tax 10% / 5%, exempt, zero-rated), and Bank
Negara 5-sen cash rounding applied to document totals.

### Verified end to end

A posted invoice of 2 lines (RM 17,900 net + 8% service tax) produced:

```
Dr  1210 Accounts Receivable   19,332.00
    Cr 4100 Sales                        17,900.00
    Cr 2130 SST Output Tax                1,432.00
```

A RM 10,000 part payment moved the invoice to `partial`, left a balance of
RM 9,332, and trial balance, balance sheet and P&L all agree.

Weighted-average costing was checked across a full cycle — buy 10 @ 1,200,
buy 10 @ 1,500 (average moves to 1,350), then sell 5, which posted:

```
Dr  5200 Cost of Goods Sold     6,750.00
    Cr 1310 Inventory                     6,750.00
```

leaving 15 units valued at RM 20,250. Supplier payments (with bank
charges) and expenses post correctly too.

### Fiscal years, and the day the books would have stopped

Every entry must land inside a fiscal period. `create_gl_entry` used to
check that only when it found one — a date outside every fiscal year
posted with a null `fiscal_period_id`, quietly beyond the reach of period
locking, so closing a period could not protect it and year-end had
nothing to close. Confirmed before the fix: an entry dated 15 January
2027 posted happily against a company whose periods stop at 31 December
2026. It is now refused, naming what to do:

```
No fiscal period covers 2027-01-15. Create the fiscal year before posting to it.
```

Creating that year had no caller either — the RPC existed, no screen used
it. **Settings → Fiscal years** now lists each year and its twelve
periods, warns when the last one is within three months of ending (and
again, in red, once it has), and creates the next year in one action.
With no date given it continues from the day the last year ends;
overlapping years are refused, because an overlap would give one date two
periods and the lookup would pick between them arbitrarily.

Periods can be closed and reopened from the same screen, owner or admin
only. **Locked is terminal** — it is what year-end sign-off means, so
nothing reopens it.

### Journals, and undoing one

There was no way to look at a journal at all. **Journals** lists the
ledger with its lines, filtered by source, so an invoice, a payroll run
and a hand-written correction can be compared side by side.

`reverse_gl_entry` was a working RPC with no caller. Reversing posts the
mirror image and marks the original void; nothing is deleted, because a
ledger you can erase is not a ledger. It carried the same hole
`create_gl_entry` did — it looked up the period for the reversal date
and used it without checking — so a reversal could be dated into a
closed month and quietly undo it. `0059` holds it to the same rules as
every other posting. Nor is a reversal dated before the journal it undoes:
that would leave a month carrying the undoing without the thing undone.
Voiding an invoice, a deposit or a contra dated ahead reverses it on its
own day rather than today. A foreign-exchange revaluation is undone
the day after its own (`0947`), so a receipt after it measures from
the booked rate and the difference is not counted twice; the exception
`0888` made for a rerun taking a standing revaluation back on an
earlier day now applies only to one posted before `0947`. A credit or
debit note that names its invoice or bill is held to the same order:
not posted dated before it, and "credit this" dates the note on the
original's own day when that is still to come (`0889`). And only "credit
this" ties a note to the invoice or bill it credits -- it is what holds
the credit to what is left uncredited on each line -- so a client cannot
write that link onto a note it typed (`0901`).
Withholding tax is the same again: a certificate is dated the day the
payment was made or credited, and its remittance to LHDN is not dated
before it (`0893`). A stock transfer dated ahead is received on its own day,
not today: it is sent on that day, and could otherwise arrive at the
shop before it left the kitchen (`0898`).

### A cheque dated next month

A post-dated cheque takes the receivable off the customer the day it is
handed over and holds it in cheques on hand; the bank has the money only
when it clears. So it is paid in and cleared on or after the date
written on it, never before, and it clears no earlier than the day it
was paid in -- "Pay it in" and "It cleared" on a cheque not yet due say
the date it can be banked. Handing it back stays open on any day.
Recording it returned unpaid is open even before its date -- a cheque
presented early comes back for exactly that reason -- but not before
the day it was received (or, for one the company wrote, issued), and
once paid in, not before that day (`0886`, `0892`). A deposit is
held to the same order: it may be dated ahead, and is then applied,
given back or kept on or after that day, never before it was taken
(`0887`).

### The jobs that run themselves

Leave carry-forward, recurring journals and the B2C consolidation all
had schema and **no runner** — `pg_cron` was not installed and there
were no accrual or rollup functions at all. `0058` writes them and
`0060` schedules a single daily job at 01:00 MYT.

- **Leave** rolls on 1 January: next year's entitlement opens and unused
  days carry, capped by the leave type's own limit. A type with no limit
  carries nothing — silently rolling everything forward is how leave
  liability grows unnoticed. Running it twice changes nothing.
- **Recurring journals** post on their due date and the schedule
  advances by its own frequency. One that cannot post — a closed period,
  a missing fiscal year — records the reason on the row and stays due, so
  it retries once the obstruction clears instead of vanishing from the
  run with no explanation.
- **The B2C consolidation** is gathered on the first of the month for
  the month just ended, with the due date seven days out.

A scheduled job has no `auth.uid()`, so it cannot pass `can_post` — and
the first attempt actually died inside `next_document_number`, which
checks membership too. Rather than let a runner write `gl_entries`
directly and skip the fiscal period and balance rules with it, `0056`
moves both bodies into `app.*_internal` and leaves the public functions
as the permission check plus a call. One implementation, two doors, and
the internal pair is revoked from `authenticated` — asserted in the
tests, because a permission check you can walk around is decoration.

---

## e-Invoice (LHDN MyInvois)

`prepare_einvoice()` freezes a posted document into `einvoice_documents` —
supplier and buyer snapshots, totals and lines — because LHDN validates
what was transmitted, not what the master data says today.

The `myinvois` edge function then handles the API side, routing on an
`action` field so the OAuth token cache stays warm:

| Action | Does |
| --- | --- |
| `submit` | Builds UBL 2.1 JSON, hashes it, submits the batch (≤100 docs) |
| `status` | Polls validation, stores the long ID and QR validation link |
| `cancel` | Cancels within LHDN's 72-hour window; refuses after it closes |
| `validate-tin` | Confirms a TIN matches a BRN/NRIC, cached 30 days |
| `certificate` | Reads a signing certificate, proves the key matches it, files it |
| `file-consolidations` | The scheduler's: files every consolidated e-Invoice coming due, for every company |

Supported document types: 01 Invoice, 02 Credit Note, 03 Debit Note,
04 Refund Note, and the 11–14 self-billed equivalents. Item lines carry
the mandatory MyInvois classification code; all 45 are seeded, along with
state codes, tax types, payment modes and UN/ECE units of measure.

Every API call is written to `einvoice_logs` for the 7-year audit trail.

### Before you can submit

1. Register for MyInvois API access in the **MyTax portal** and get a
   client ID and secret.
2. Enter them in the app under **Settings → LHDN e-Invoice**. They are
   written to `einvoice_credentials`, which has RLS enabled and **no
   policies** — only the edge function's service role can read it.
3. Start in `sandbox`, switch to `production` when you are satisfied.

### Signing, and version 1.1

A version `1.0` document is submitted as it stands. A version `1.1` one
carries a **XAdES signature** made with a certificate issued to the
taxpayer by a Malaysian certification authority, and LHDN recomputes
both digests and the signature before it will validate anything.
`0615` built it.

The key goes in `einvoice_credentials`, in the columns `0107` created
for it — the same table with no policies and no grants, whose only
reader is the edge function's service role. Nothing an organization can
call returns it: the status function says who ISSUED the certificate,
its serial number and when it expires, and a test asserts that its
declared output columns contain no certificate, no private key and no
client secret.

Deno has WebCrypto and no certificate parser, so
`_shared/der.ts` reads the four fields a signature needs off the DER —
serial, issuer as RFC 4514, validity, public key — and every expected
value in its tests was printed by `openssl x509 -nameopt RFC2253` rather
than reasoned out. A distinguished name written least-specific-first, or
a serial handed over in hex where LHDN wants decimal, is a string that
looks entirely plausible and matches nothing at the other end.

The order to set it up in is **credentials, then certificate, then
version**, and the database enforces each step: a certificate with no
credentials behind it is refused naming what to do first, and version
1.1 is refused without a certificate on the environment the company
submits to — a sandbox certificate does not make a production company
ready. A 1.1 document that cannot be signed is a submit button that
stops working, and that refusal belongs on the screen that caused it
rather than arriving later from LHDN.

**Press Check before Save.** A key that does not match its certificate
produces a structurally perfect document that LHDN rejects at
validation, hours later, with a code naming neither half; checked at
upload it is a sentence on the screen of the person holding both files.

**It is built and unproven.** The structure is written to LHDN's
published JSON binding and agrees with two independent implementations
of it, and it has never been submitted to MyInvois from this repository
— there is no sandbox credential here and `sdk.myinvois.hasil.gov.my` is
unreachable from the network this is built on. What the tests prove is
the arithmetic LHDN checks: both digests recompute from the emitted
document, the signature verifies against the certificate in it, the
version is raised before the digest is taken, the properties digest
covers the `Target` wrapper, and a tampered figure breaks exactly the
document digest while a back-dated signing time breaks exactly the
properties digest. What they cannot prove is that LHDN agrees about the
shape. `docs/einvoice-signing.md` names the two places the reference
implementations disagree, and says what closing the gap takes: a preprod
credential and one submission, not more code. **Leave production at
1.0 until somebody has made that submission.**

---

## AI SmartScan

Photograph a paper and the supplier, the date, the number and the
figures come back filled in. It reaches a bill through **Supplier
paperwork** in the document editor, and an expense through **Record
expense**, where the capture happens before the expense exists and the
file is moved onto it once it does.

**It knows what the paper is.** `0614` gave the reading a second
question beside "what does it say": *what is it*. The answer comes from
`scan_document_kinds` — a table, not an enum, edited in the console
under **Document scanning → Kinds of document** — and it shipped with
nine: a supplier's bill, a receipt, a quotation, a delivery order, a
bank statement, a name card, an SSM certificate, a statement of account,
and *something else*. Each one names where that kind of paper goes, and
three of them deliberately name nowhere: a statement of account is worth
filing even where nothing here turns one into a record.

The kind is offered on the scan result as a picker with the guess
already chosen, and the reason beside it in words — "Says TAX INVOICE"
rather than a percentage, because a percentage reads as a machine being
certain about something it cannot be certain about. It is written onto
`ocr_scans.document_kind` by `set_scan_document_kind`, so the question a
bookkeeper asks three months later — *what did it think this was* — has
an answer that outlived the dialog. That call is keyed on the
attachment, not the scan: the app has the file in its hand and the
scan's own id never leaves the database. It lands on the most recent
reading of that file, takes a kind that was switched off while somebody
was looking at it — refusing would lose the answer to a race nobody can
see — and answers null rather than raising where nothing was read.

**The rules that choose are in Dart, on purpose.**
`features/shared/document_classifier.dart` is a pure function over the
text the reader returned. They are string matching against letterheads,
they change every time a bank rewords its statement, and in SQL each of
those rewordings would be a migration. So a kind added in the console is
a kind somebody can PICK; it will not be suggested until the words to
look for are written. The console page says so on the page, because an
administrator who adds "Payslip" and waits for payslips to recognise
themselves has been misled by a screen.

What the classifier is careful about is the two documents that share a
word: a **bank statement** and a **statement of account** are not each
other, and each rules the other out. A name on the paper beats any
number of supporting words; several supporting words are as good as a
name; one is a guess and says so.

**It is off until an administrator turns it on**, per organization, under
Settings → *AI SmartScan*. There is no settings row until
somebody creates one and no row means off. A receipt carries a supplier,
an amount and sometimes a person's movements; sending that to a third
party is a decision, not a default to discover afterwards.

`0718` lets the PLATFORM move that starting position, under Console →
Document scanning → *Settings*, alongside four other switches: the Scan
and Upload buttons on AI SmartScan, the Upload button on Bank
statements, and whether a company may read on a key of its own. The
first three are presentation — they take a control off a screen and
stop nothing, which is said on the page itself, because an operator who
believes a hidden button is a safeguard has been misled by a screen.
The other two are rules and are enforced in the database:
`set_ocr_settings` refuses a company's own key when the platform has
withdrawn it, and the reader default is read by `ocr_status`,
`ocr_begin` **and** `ocr_record_local`, so a switch saying "on" can
never sit above a server refusing every document. A row is a choice and
its absence is not: a company that has answered — on or off — keeps its
answer whatever the platform default becomes. It ships off, which is
today's behaviour.

**Capture first.** Where the device has a document scanner — ML Kit on
Android, VisionKit on iOS — the **Scan** button opens it rather than the
plain shutter: edge detection, perspective correction and glare removal
before anything reads the page. That sits *upstream* of the reader, so a
deskewed, cropped receipt reads better whichever reader is in force, and
better still when nobody reads it at all and the file is simply the
evidence on a claim. Where there is no scanner — a browser, or an
Android device without Play services — it falls back to the camera
silently, because somebody holding a receipt does not need to be told
which of two camera implementations opened.

On Android the scanner hands back a `content://` URI rather than a file
path, and neither Dart nor ML Kit can open one: the grant that makes it
readable is attached to the URI and understood only by Android's
ContentResolver. `MainActivity.kt` carries the twenty lines that read it
and hand back bytes, and the bytes are copied somewhere this app owns
straight away — the grant does not outlive the screen it was issued for.

**The readers are a table, not a list in the code.** `ocr_providers`
carries a name, the protocol it speaks, an endpoint, a model and a
price, and a platform operator edits it in the console. Adding one that
speaks a protocol already known is a row and a secret: no migration, no
deploy, no app release. Seeded with:

| Reader | Protocol | Notes |
|---|---|---|
| Claude | `anthropic` | Reads the document rather than the printing. Best on a long bill. |
| ChatGPT | `openai` | Set the model in the console before use. |
| Grok | `openai` | xAI, same chat-completions shape as ChatGPT. |
| Document AI | `google_docai` | Google's invoice and expense parsers. |
| On this device | `device` | Free, offline, never leaves the phone. |

The edge function switches on **protocol**, not on brand — which is why
ChatGPT and Grok are two rows and one handler.

**No model is invented.** ChatGPT and Grok ship with `model` null and
cannot be switched on until an operator sets one, because guessing an
identifier produces a migration that looks finished and a 404 at the
first scan. Platform keys follow the catalog code: `OCR_KEY_OPENAI`,
`OCR_KEY_GROK`, and so on.

The on-device reader is different in kind. It costs nothing, holds no
key, and the server never sees it — so `ocr_begin` refuses it by name
and `ocr_record_local` writes the log instead, which is safe for an
ordinary user to call precisely because there is no money in it. It
returns printing rather than fields, so `receipt_text.dart` turns
"JUMLAH 45.90" into a total, asserted in `receipt_text_test.dart`
against four real receipt shapes.

And two ways to pay for the readers that charge:

- **Your own key.** Scans run on your account with the provider and cost
  nothing here. The key is stored the way LHDN client secrets are — RLS
  on with no policies, and the grants to `anon` and `authenticated`
  revoked outright, so both have to fail together before it is readable
  by anyone holding the publishable key that ships in the web bundle.
  Nothing returns it, including the administrator who set it.
- **The platform's key**, drawn against credit bought in advance.

**Credit is in ringgit, not in scans.** The price per scan is set in the
platform console and will move; a balance of "40 scans" bought at one
price and spent at another is an argument waiting to happen. The balance
is one row taken `FOR UPDATE` with an append-only ledger beside it, and
the charge is taken *before* the provider is called and given back if the
call fails — taking it afterwards makes a crashed function a free scan,
and not returning it makes a provider outage a paid-for nothing. Both
directions are ledger lines, so the statement shows what happened rather
than a balance that quietly healed.

**A top-up raises a real invoice**, from Kabeer Holdings Sdn Bhd
(registration `201901030189`, formerly `1339519K`), with both parties
snapshotted onto the document so a later rename does not rewrite it.
Deliberately not a `sales_documents` row: that would put the platform's
revenue inside a customer's trial balance.

Service tax is off. `platform_settings.platform_issuer` carries
`sst_registered`, `sst_no` and `sst_rate`, so the day the issuer
registers those go in the console and every invoice raised afterwards
carries them — nothing already issued changes. These invoices are issued
by the platform rather than by a tenant, so they sit outside every
MyInvois submitter this system holds credentials for; bringing them
within the e-Invoice mandate needs Kabeer Holdings' own credentials and
its own submission path, which is not built.

What is read is shown before it is applied, and a figure the reader could
not make out comes back as *absent* rather than as zero. The supplier is
never matched by name: two contacts called the same thing are ordinary,
and putting a bill against the wrong one surfaces months later in an aged
payables listing.

Secrets for the platform key live in **Edge Functions → Secrets**, never
in the repository or the database: `OCR_ANTHROPIC_API_KEY`, or
`OCR_GOOGLE_CREDENTIALS` with `OCR_GOOGLE_PROJECT`,
`OCR_GOOGLE_LOCATION` and `OCR_GOOGLE_PROCESSOR`.

The catalog decides where documents are sent, which makes it an
exfiltration path if a tenant could write it: readable by anyone signed
in, written by the platform alone. A reader an organization is using
cannot be deleted out from under them — retiring one is
`is_active = false`.

`supabase/tests/ocr_credit.sql` asserts the money: that an empty balance
refuses before the provider is called, that a failed scan returns exactly
what it took and does so once however often the callback arrives, that
the ledger and the balance agree after every move, and that a signed-in
user reaches neither the key table nor the function that refunds.

`supabase/tests/scan_document_kinds.sql` asserts the list: that an
absent argument leaves a field alone and an empty one clears it — the
difference between correcting a name and taking a destination away,
which a plain `coalesce` gets wrong while still reporting "Saved" —
that a kind this shipped with cannot be deleted and one a scan is filed
under is refused by a count rather than silently unfiled, that a kind
which IS removed leaves its scans standing, and that only a platform
administrator writes any of it.
`app/test/document_classifier_test.dart` asserts the choosing, in both
languages, and a nine-mutant sweep over it killed all nine.

---

## Legal firm accounting (add-on)

For law firms, where client money is not the firm's money. Built to the
Solicitors' Accounts Rules:

- **Matters** — the file, with client, fee earner, rate and deposit
- **Client account** — a designated bank account, separate from office
  money, with every movement analysed by matter
- **Time recording** and **disbursements**, tracked as unbilled work in
  progress until a bill is raised

Client money posts as an offsetting asset/liability pair — client bank
against *Client Monies Held* — so it never touches income. A deferred
constraint trigger refuses any movement that would overdraw a matter on
any day:

```
Client account for matter MAT-2026-00001 would be overdrawn by 7500.00
on 2026-10-04. Client money held for one matter cannot fund another,
and money that had not arrived yet cannot fund it either.
```

It reads the matter's client ledger day by day, each day's movements
summed first, and names the first day it would close in debit. Until
`0891` it added up the whole ledger and never asked when, so a payment
dated before the receipt that paid for it went through: the total came
right once the money arrived, and for every day in between another
client's money had paid. A receipt and a payment on the same day pass
in either order; a void or a move that leaves an earlier payment
unfunded is refused, though the total stays in credit.

That is enforced in the database, not the UI, so it holds however the
row is written.

---

## Corporate secretarial (add-on)

For a firm acting as company secretary. The tenant is the firm; the
companies it acts for are `corp_entities` — deliberately **not**
organizations, because a client company is a subject of record, not a
tenant with logins.

Built to the Companies Act 2016, which replaced the numbered forms of
the 1965 Act with sections. Practitioners still say "Form 49", so the
filing types carry both.

| Register | Section |
| --- | --- |
| Directors, managers and secretaries | s.57 |
| Members | s.50 |
| Beneficial owners | s.60B, in force since 1 April 2024 |
| Charges | s.357 |

### The dates are the product

A secretarial firm's whole risk is a missed date, so none of them are
typed in. Each is computed from the company's own dates against the
section that imposes it:

| Filing | Runs from | Days |
| --- | --- | --- |
| Annual Return (s.68) | **anniversary of incorporation** | 30 |
| Financial statements (s.258, s.259) | financial year end | 180 + 30 |
| Change of officers (s.58, "Form 49") | the change | 14 |
| Change of registered office (s.46(3)) | the change | 14 |
| Return of allotment (s.78) | the allotment | 14 |
| Registration of a charge (s.352) | creation of the charge | 30 |
| Beneficial ownership (s.60B) | obtaining the information | 14 |

The Annual Return running from the **incorporation anniversary and not
the year end** is the single most common reason a company is late, so it
is what the module is built around.

Two things the tests pin down, because both are easy to get wrong and
neither is visible until it matters:

- **The anniversary is interval arithmetic, not date rebuilding.** The
  first cut clamped the day to the 28th to dodge 29 February, which
  quietly moved every company incorporated after the 28th of a month two
  or three days early. A statutory date that is wrong in the safe
  direction is still wrong.
- **Only public companies hold an AGM.** The 2016 Act removed the
  requirement for private companies entirely. Opening an AGM filing
  against a Sdn Bhd is refused outright — telling a client to hold a
  meeting the Act does not require is teaching them the wrong law.

### The register of members is computed

Share movements are kept as events — allotment, transfer, transmission,
cancellation — and positions are derived from them, the way the ledger
derives balances from journals. A register you can edit directly is a
register that will drift from the returns already lodged. A transfer of
more shares than the holder holds is refused by the database:

```
Holder has 60 shares of that class on 2026-03-01, cannot move 1000
```

Anything over 20% is flagged against the s.60B tests rather than left
for the secretary to eyeball percentages.

A register records what has happened, so none of its dates is after
today: not a movement of shares, not an officer's appointment, consent,
declaration or cessation, not a charge's creation, lodgement or
satisfaction, not a beneficial owner's notification or cessation, and
not anybody's date of birth. The sheets would not pick such a day; since
`0896` the tables refuse one too, so the register of members never shows
an allottee whose shares are only due next month. And the dates run
forward: an officer ceases on or after the appointment, and a charge is
lodged and satisfied on or after its creation, its memorandum filed on
or after the satisfaction (`0897`).

A director -- or an alternate -- is a natural person who has attained
eighteen (Companies Act 2016, s.196(1)(a)): the register refuses a
company, and anybody whose recorded date of birth leaves them short of
eighteen on the day of appointment (`0899`). A secretary is held to s.235
the same way, and to one thing more: a person recorded as not resident
in Malaysia is refused (`0900`).

### Documents are built from the registers

A resolution that disagrees with the register is worse than no
resolution, because it looks authoritative. So `corp_generate_document`
reads the merge values out of the registers — company name, registration
number, directors, members, issued capital — and substitutes them into a
template. Six are shipped: appointment of a director, change of
registered office, allotment of shares, special resolution changing the
name, first board minutes, and a statutory particulars extract. A firm
that wants its own wording copies a template against its own `org_id`
and that version wins.

Before generating, `corp_template_placeholders` reports which fields the
register can answer and which it cannot — a new director's NRIC is not
in the register yet, by definition — so a gap is caught before signature
rather than after. Nothing is silently blanked: an unfilled placeholder
would stay visible as `{{director_name}}`, which is why the gaps are
collected up front instead.

Every generated document is kept — the **Documents** tab on a company
lists them, newest first, and each one can be read, amended, signed and
downloaded. They are stored, not regenerated on demand, because a
resolution is a record of what was circulated on a date, not a view over
today's register.

**Amending, and when you cannot.** A template cannot anticipate every
recital, so the body is editable. Once anybody has signed it, it is not.
The signature layer already *detects* an edit — the text is hashed when
signing opens and again as each person signs — but detecting is not
preventing, and a signed resolution whose words were later rewritten says
one thing while a signature attests to another. The rule is a trigger on
`corp_documents` rather than a check inside the RPC, because RLS grants
`can_write` full `ALL` on that table: a guard that only lives in one
function is not a guard, since a PATCH straight to PostgREST would walk
around it. `supabase/tests/secretarial.sql` asserts both paths are shut.

**Downloads come out as PDF**, on A4 with the company's typeface
embedded, page numbers and the generation date in the footer. The
Markdown is still available from the row's overflow menu, and it is the
copy to keep if the exact bytes matter: it is what the database stores
and what the signature hash covers. The PDF is a rendering of it.

### Signatures

A generated document can be circulated for signature. This is an
**electronic signature under the Electronic Commerce Act 2006** — a
recorded act of signing, attributable to a person — and **not a digital
signature under the Digital Signature Act 1997**, which requires a
certificate from a licensed certification authority. The screen says so
rather than letting anyone assume otherwise.

What makes it worth anything is the hash. The document body is
fingerprinted with SHA-256 when signing opens, and again as each person
signs. So:

- Signing a text that has changed since it was circulated is **refused**.
- A signature taken before an edit is shown as no longer covering the
  text on screen, in red, rather than carrying a tick that quietly
  stopped meaning anything.

The time, the hash, the caller and the request headers are written by the
database at the moment of signing — none of it comes from the client,
because a signature record the signer can write is not evidence of
anything.

### Signing without an account

A director will not sign up to an accounting system to sign one
resolution. So the secretary can issue a **signing link**: a URL at
`/sign/<token>` that opens one document, for one named signatory, and
grants exactly one action. No login, no session, no sight of anything
else in the company.

The token is 256 bits of randomness and is **stored only as a SHA-256
hash**. It is returned once, at the moment it is created, and cannot be
read back afterwards — if it is lost the secretary issues a new one,
which retires the old, so "I sent you a new link" never means two links
work. The link table itself is closed to `anon` at the privilege level as
well as by policy, so a future policy mistake cannot open it.

Two functions are the only things in the entire database reachable
without an account, and `supabase/tests/statutory.sql` asserts that by
name, so a third cannot appear by accident.

Every way a link can be unusable gets its own answer rather than being
flattened into "invalid" — `expired`, `used`, `revoked`, `withdrawn`,
`already_signed`, `changed` — because telling somebody their link expired
saves them hunting for a problem that is not there. The document text is
handed over **only** when the link can actually be signed; a stale or
spent link shows the company and the title and nothing else. Signing
through a link runs every check that signing while logged in does,
including the hash of the body, and `signed_by` is deliberately left
null: nobody was signed in, the link is the attribution, and it is
recorded beside the signature along with the time the link was opened.

**This is not a second factor.** The app sends no e-mail yet, so the link
is exactly as strong as the channel it is sent over. It is short-lived
(14 days by default, 90 at most), single-use, bound to one signature
line, and dies if the document moves — but anyone holding the URL can
sign. Send it to the person, not to a group.

The same primitive is what a client portal invitation needs, which is why
it is a table of scoped credentials rather than a column on the signature
row.

### Attachments

Files are filed against a record at `<org>/<table>/<record>/<file>`, and
that path is not decoration: the storage policies read the organization,
the table and the record straight out of the object name, and a trigger
refuses any row whose path disagrees with its own columns.

**An attachment inherits the sensitivity of what it hangs off.** Both the
table and the bucket previously let any member of the organization read
any file, which was harmless only while nothing could upload — a scan of
a payslip or a passport would otherwise have been readable by every
signed-in colleague, undoing the payslip access rules by the simple
expedient of attaching a photograph. Now an accounts clerk reads a bill
attachment and not a personnel one, and an employee reads their own and
nobody else's. Links are signed and expire in ten minutes; the bucket is
private, so there is no URL to leak.

### Not built

- **Direct SSM lodgement.** SSM publishes no general API for filing;
  MBRS submission goes through their own tool in XBRL. The module tracks
  what is due and produces the paperwork — a human still lodges it.
- **A full client portal** — a standing place for owners to sign in,
  upload identity documents and see their own company's file. The token
  layer it needs is built and in use (see *Signing without an account*);
  what is missing is the rest of the surface, and e-mail delivery so an
  invitation can be sent rather than copied out by hand.

---

## HRMS

Two add-on modules: **hr** and **payroll**.

| Area | Covered |
| --- | --- |
| Core HR | Employees with the statutory identifiers payroll needs (EPF, SOCSO, LHDN file number, TIN), dependants, departments, positions, document expiry |
| Time & attendance | Shifts and rosters, clock-ins recording method, GPS position, device and biometric terminal, overtime split by Employment Act multiplier |
| Leave | Types with entitlement and carry-forward, requests that hold against the balance while pending, approvals |
| Claims | Expense claims reimbursed through payroll or posted to the ledger |
| Payroll | EPF, SOCSO, EIS, PCB, HRD Corp levy, zakat; posting to the GL; year-to-date carried forward |
| Talent | Requisitions, applicants with stage history, interviews, onboarding checklists, appraisal cycles with goals |

### Statutory rates are data, not code

Every schedule in `statutory_schedules` carries an effective range, so
payroll picks the rules in force on the pay date — re-running an old
period keeps using the rules that applied then, and a gazetted change is
an insert rather than a deploy. Each payslip records which schedules
produced it.

**Read this before filing anything.** The seeded schedules are marked
`is_verified = false`. They carry the published statutory *percentages*
and thresholds, which is enough to compute correctly, but KWSP and
PERKESO also gazette contribution *tables* whose band amounts differ
from a straight percentage by a few sen. Load the authority's own table
and mark the schedule verified before submitting real returns. A payslip
produced from an unverified schedule says so on its face.

**Loading one is a paste now, not an afternoon.** `statutory_rates` has
held `employee_amount` and `employer_amount` since `0025` and the
console has had a band editor with gap and overlap checks — and no
gazetted table had ever been loaded, because KWSP's Third Schedule runs
to about ninety bands and PERKESO's to about seventy and typing them
four boxes at a time is why. **Paste a table** in the rates console
reads the authority's own printing: `RM`, thousands commas, en dashes,
*Melebihi* for the top band.

It supplies no figures. Every number comes from what was pasted, a line
it cannot read is listed in full rather than guessed at — a band quietly
dropped from the middle is a wage that lands in no band and a deduction
of nothing — and **which amount column comes first is chosen, never
inferred**. KWSP prints *Majikan* before *Pekerja* and most English
reproductions print the employee first; read the wrong way round, every
employee is deducted the employer's share, on every payslip, and nothing
downstream can tell because both figures are plausible. Where the pasted
headings contradict the choice, the preview says so and says what it
would cost.

What this does not do is make the figures right. Somebody still has to
compare them with the gazette and mark the schedule verified, which is
deliberately a second act by a second person.

### PCB

Computed by projecting the year at the current month's rate, applying
the reliefs the employee is entitled to, taxing the result and spreading
the balance over the months that remain. That is arithmetically what
LHDN's M/R/B table does — the table is a precomputed form of the same
sum. Non-residents are deducted at a flat rate with no reliefs.

### Starting mid-year

PCB projects the year from the month in hand, so an employee who joined
in July with nothing recorded has six months of pay projected as if it
were the whole year — and is deducted a fraction of what they owe. On
RM8,000 a month that is **RM 32.00 instead of RM 769.95**, and the
shortfall lands on the employee at filing.

`calc_pcb` has always read `employee_ytd_opening` and
`employee_tax_reliefs`; neither had a screen, so the figures could not be
entered. **Edit an employee → Tax year** now takes them: gross already
earned, EPF and PCB already deducted, zakat paid, and benefits in kind,
copied from the last payslip or the previous employer's EA form. Saved
separately from the rest of the form, so an accidental Save cannot
rewrite what a previous employer paid.

Declared reliefs — the employee's TP1 — go in the same place. Reliefs the
company can work out for itself (the individual allowance, EPF, SOCSO,
spouse, children on file) are applied automatically and are deliberately
absent from that list, so nothing gets claimed twice. Each entry is held
to the statutory ceiling: over-claiming here under-deducts, and the
employee pays for it later.

Benefits in kind were being stored and ignored. They are employment
income under section 13, so `0054` folds them into the projection.

### Verified end to end

Three employees, January 2026, hand-checked against the published rules:

| | RM 5,000, single | RM 12,000, married, 2 children | RM 4,500, aged 62 |
| --- | --- | --- | --- |
| EPF employee | 550.00 | 1,320.00 | 0.00 |
| EPF employer | 650.00 (13%) | 1,440.00 (12%) | 180.00 (4%) |
| SOCSO | 25.00 / 87.50 | 30.00 / 105.00 (capped at RM6,000) | 0.00 / 56.25 (Act 800) |
| EIS | 10.00 / 10.00 | 12.00 / 12.00 | nil — stops at 60 |
| PCB | 108.25 | 1,255.20 | 80.00 |
| Net pay | 4,306.75 | 9,382.80 | 4,420.00 |

A non-citizen is on different terms. From October 2025 wages EPF is
mandatory for non-Malaysian employees at 2% from the worker and 2% from
the employer, at every age, directly on the wage (Part F of the Third
Schedule: RM1,751 is RM36 a side); a member from before 1 August 1998
keeps 11% against a flat RM5 (`employees.epf_pre_august_1998`). Until
`0906` the schedule charged every non-citizen the pre-1998 terms on a
wage rounded up to RM20 -- RM220 from a foreign worker on RM2,000 where
the law asks RM40. Domestic servants are outside it, which is
`epf_eligible`.

Every figure matched. The payroll journal balanced at RM 24,255.75:

```
Dr  6100 Salaries and Wages       21,500.00
Dr  6110 EPF Contribution          2,270.00
Dr  6120 SOCSO Contribution          248.75
Dr  6130 EIS Contribution             22.00
Dr  6150 HRD Corp Levy               215.00
    Cr 2150 EPF Payable                        4,140.00
    Cr 2160 SOCSO Payable                        303.75
    Cr 2170 EIS Payable                           44.00
    Cr 2180 PCB / MTD Payable                  1,443.45
    Cr 2195 HRD Corp Levy Payable                215.00
    Cr 2145 Salaries Payable                  18,109.55
```

### Paying the run

Posting books the liability against **2145 Salaries Payable**; it does
not move a ringgit. A posted run grows a **Pay** card carrying one line
per employee — bank, account number, net pay and a reference of
`<period> <run no>` — which downloads as CSV.

It is a plain RFC 4180 CSV with six columns, every field quoted. Maybank
M2E, CIMB BizChannel and RHB Reflex each want their own layout and some
want fixed width, so rather than guess at one and be wrong for everyone,
this exports something every portal can map once and reuse. On a phone,
where there is nothing to download to, it goes to the clipboard instead
and says so.

Lines that cannot be paid — no bank account, no bank named, nothing
owing — are **shown but left out of the file**, and the card says how
many. An employee who quietly falls out of the export is an employee who
does not get paid and nobody notices; a bank will also reject the whole
batch over one bad row.

Marking the run **paid** is a separate action from producing the file,
because only a person can know whether the bank actually took it. A run
can be marked paid once: `mark_payroll_paid` refuses anything that is not
`posted`, so the second attempt fails rather than paying twice.

### Who sees what

An employee sees only their own record, payslips, leave and claims. A
manager sees their reporting line — but **not** what their reports are
paid. HR sees the company; payroll needs a finance role as well. The
company directory is a separate function returning name, department,
role and contact only, so colleagues can find each other without salary
travelling to the client.

Verified: an accounts clerk linked to an employee record could read
exactly one payslip and one employee row, no payroll runs at all, and
the full directory.

### An appraisal's goals

What somebody is measured on is set by their reviewer or by HR, and only
they redefine it or take a goal off it: the person appraised rates
themselves against the goals and cannot choose them, by adding, editing
or deleting one. Once HR completes an appraisal, its goals are part of
the record, and only HR changes them, as only HR changes the appraisal
itself. Reopening it (`reopen_appraisal`) returns them to the reviewer.
Deleting an appraisal, its cycle or its company still takes its goals
with it (`0379`, `0884`).

### A leaver's dates

`record_departure` takes the last working day, which is what takes
somebody off the payroll, and for a resignation the day notice was
given. Notice is given on or before the last day: a later date is
refused, and the employee row carries the same check for an edit made
directly. With no date given it is today, or the last working day if
that has already passed, so a departure recorded late does not read as
a resignation handed in after the person left (`0371`, `0885`).

Leave is taken while employed. A request may not start before the hire
date nor end after a recorded last working day -- refused however it is
written, including a draft typed straight into the table. Leave already
on the books when a departure or a corrected hire date moves the
boundary stays, and costs nothing: payroll counts unpaid leave only on
the days a payslip pays for. Until `0894` it counted the whole period
against basic already cut to those days, so a leaver gone on the
fifteenth with unpaid leave booked for the twentieth lost five days' pay
they were never paid. Overtime is held to the same days (`0895`): nobody clocks in
before their hire date or after a recorded last working day, and payroll
pays overtime only on the days the payslip pays for.

### Leave bands and shift assignments

A leave band covers years of service from a year that is not negative to
one no earlier, and grants nothing or more; a shift assignment ends on
or after the day it starts. The dialogs say so, and since `0890` so do
the tables -- a band that ran backwards never matched, and the employee
quietly got the leave type's default days instead.

### An auditor asking to see payslips

An auditor cannot audit payroll without seeing it, but standing access
to everyone's pay is not the answer either. So they ask, and a company
admin decides:

- The request carries a **reason** and a **period**, both on the record
- Only an **auditor** can ask; only a **company admin** can decide, and
  never their own request
- Approval is for a stated number of days. Access is **read-only** and
  **lapses on its own**, so nobody has to remember to take it away
- An admin can revoke early; a grant that has run out reads *expired*
- A grant opens the payslips and their run headers. It does **not** open
  the employee master — the auditor reads the frozen payslip, not live
  salary records

Verified end to end against the deployed database:

| Step | Payslips visible |
| --- | --- |
| Auditor before asking | 0 |
| Request submitted, still pending | 0 |
| Auditor tries to approve their own | refused, stays pending |
| Accounts clerk tries to approve | refused — admins only |
| Owner approves for 30 days | 3 payslips, 23 lines, 1 run, **0 employee rows** |
| Grant narrowed to a period the payslips fall outside | 0 |
| Grant past its expiry | 0 |
| Admin revokes | 0, and the auditor still sees their own request history |

### Every read is recorded

Postgres cannot fire a trigger on `SELECT`, so a log sitting beside an
open read path is a log you can walk around. The grant therefore does
**not** widen the table policies at all. A granted reader gets in only
through `audit_list_payslips()` and `audit_view_payslip()`, and those
write the log entry before they return the rows — there is no other
route, so there is no unlogged read.

`payslip_access_log` records who looked, what they opened (employee and
period, denormalised so the entry still reads correctly if the payslip
is later removed), which grant permitted it, and the caller's IP and
user agent where PostgREST supplied them. It has a select policy and
**no insert, update or delete policy** — the read functions write it and
nobody edits it afterwards.

Company admins and payroll see the whole log on Team & access. The
auditor sees their own entries: being watched is not the same as being
watched secretly.

Verified: with a live grant, a direct `select` on `payslips` returns **0**
rows while `audit_list_payslips()` returns 3 and writes one `list` entry;
opening one writes a `view` entry naming the employee and period; a
payslip outside the grant's period is refused and leaves **no** entry,
because nothing was disclosed; and an auditor's `delete` against the log
removed nothing.

Payroll staff reading the table directly are not tracked — they are the
data's custodians, and logging their every glance would bury the entries
that matter. Run headers also stay directly readable under a grant: they
are org-level totals that already appear in the payroll journal in the
general ledger.

### And every change is recorded too

`audit_logs` existed with a select policy, no write policy, and **no
writer at all** — zero rows, no `insert` anywhere in the schema. So the
system recorded every auditor's glance at a payslip and nothing at all
about who changed a salary. `0055` fixes the asymmetry.

A SECURITY DEFINER trigger writes it, the table still has no insert,
update or delete policy, and it covers the tables where a quiet change
would matter: employees and their salary components, opening year to
date and declared reliefs, payroll settings, bank accounts, the chart of
accounts, tax codes, fiscal periods, memberships, modules and the
company record. Deliberately not everything — an audit trail nobody reads
because it is mostly invoice lines is the same as no audit trail.

Only the fields that moved are stored, from and to, so a raise reads as
a raise:

```json
{ "from": { "basic_salary": 5000.00 }, "to": { "basic_salary": 6500.00 } }
```

An update that changes nothing is not written at all.

Reads are **owner and admin only**, tightened from `can_read_ledger`:
those diffs carry salaries, bank account numbers and statutory
identifiers, which is precisely what the payslip rules above keep away
from an auditor without an approved request. It appears on Team & access,
beside the read log — one records who looked, the other who changed it.

Verified: an insert and a real update are recorded while a no-op update
is not, only the moved field is kept, and a caller without admin is
refused with `42501`.

---

## Access and administration

### Access types

Assigned per company and enforced by RLS:

| Access type | Can do |
| --- | --- |
| Owner | Everything, including ownership |
| Company Admin | Everything except ownership transfer |
| Accountant | Prepares **and posts** to the ledger; closing and reopening a period or a year is the owner's or an admin's (`set_fiscal_period_status`, `close_fiscal_year`) |
| Accounts Clerk | Prepares documents but **cannot post** — preparation and approval stay in different hands; nor take a deposit, set off a contra or record, clear or bounce a post-dated cheque, each of which posts as it is made (`0883`) |
| Auditor | Reads everything including journals and audit trail; writes nothing |
| HR Manager | Employee records, leave, claims, payroll and talent |
| Employee | Self-service only — their own record, payslips, leave and claims |
| Sales / Purchasing | Their own side's documents -- a salesperson raises no bill, a purchaser no invoice, by the table (`0878`) or by a function that raises one -- an import, a quotation, a transfer (`0881`) -- unless an access type says otherwise; both read both; no access to journals |
| View Only | Read-only on day-to-day records |

Verified: a clerk can write but not post, an auditor can read the ledger
but every write is refused by RLS.

The read-only rows are held the same way (`0882`): with no access
type, `app.module_access` answers View Only and Auditor `read` on every
module, and the HR Manager `write` on HR and payroll and `read` on the
rest. Until then it answered every one of them `write`, and the
functions that ask `can_write_module` and nothing else -- 114 of them:
the till, tickets, stock transfers, deposits -- let a View Only member
or an auditor write. `supabase/tests/read_only_roles_read.sql`.

An Employee with no access type is held to that row of the table by
`app.module_access` (`0871`): `write` in HR, where she files her own
leave and claims, `read` in payroll, where her payslips are, and `none`
in every other module -- so every module gate, and every menu the app
draws from `my_module_access`, is shut to her. An access type, where
the company gives her one, decides instead, as it does for anybody.
The tables no module gate stands in front of -- the chart of accounts,
projects, time, opportunities, stock, e-invoices, tax filings, the
member list and the rest -- refuse her by a restrictive read policy of
their own (`0872`); she keeps the company's frame (its name, modules,
departments, leave and claim types, holidays) and her own row of the
member list. `supabase/tests/employee_reads_her_own.sql` names what she
may read and fails on a table any member can read that is on neither
side of that line. A definer reads past all of that, so the functions
that answer with the company's records ask `app.is_staff_member` --
a member who is more than self-service -- rather than `is_org_member`
(`0873`-`0875`); `supabase/tests/employee_definers.sql` names the few
left open to her (her approvals and notifications, the claim's
exchange rate and number, the modules the shell draws) and those that
refuse her by something narrower before they read, and fails on any
other definer that asks `is_org_member` at all (`0876`: the dashboard
was one that asked something narrower for one figure only).

The reports built from the ledger -- the statements, the general ledger,
the group reports, the tax computation and the financial statements --
ask the same question of their reader as the journals do
(`app.can_read_ledger`, `0855`). They are definers, so the journals'
policies do not reach inside them; until `0855` a salesman was refused
`gl_lines` and handed every line of it by `report_general_ledger`.
The running balance on `accounts` is withheld from every client read
of the table (`0856`) -- a column grant cannot tell the accountant from
the salesman, so neither selects it -- and `account_balances` gives it
to a reader of the ledger. A `select *` on `accounts` is refused; name
the columns. The bank's balance is the same (`0858`): withheld from
every client read of `bank_accounts`, given by `bank_balances`, and on
the dashboard only to a reader of the ledger.

### Super admin

A platform tier *above* tenancy. `platform_admins` has RLS enabled with no
write policy, so membership is granted out of band by the service role —
a company admin can never escalate into it. Platform staff get
cross-tenant stats, an organization list, account suspension, module
toggles and backend service settings.

Verified: a company owner calling any platform function is refused.

### The console's register of people

`0721` adds Console → Platform → *Users*: everybody on the platform, what
they can open, and the four things an operator does to an account.
`platform_users` reads `auth.users`, which no tenant call can see, and
answers a name, an address, a phone number, when they last signed in,
how many companies they can open and whether they are suspended.
`banned_until` in the past is somebody whose suspension has run out,
which is not somebody suspended — the view says so rather than leaving a
lapsed ban showing as a live one.

Editing a name or a phone number is `platform_update_user`, ordinary SQL.
The other three are **not**: creating an account, setting a password and
suspending one live in `auth.users`, and the only supported way to write
them is the Admin API with the service role key. That key is in the
`platform-users` edge function and nowhere else — not in the schema, not
in the app, not in any payload a browser can read. The function checks
`am_i_platform_admin` **through the caller's own client** before it
touches the admin client, so a forged body cannot borrow the service
role; a password is never logged, never returned and never written into
`audit_logs`; and an operator cannot suspend themselves, which is the one
mistake that locks the platform's own staff out.

An account made here is created with a password the administrator sets
and confirmed straight away, so there is no e-mail to wait for. The
dialog says out loud that the administrator now knows somebody else's
password — a person typing another person's credentials should be aware
they are doing it.

### A company is made by its function

`create_organization` is the only door a signed-in user has: it asks
`app.can_add_company` -- the first company is free, every one after it
is the Multi-Company module, and none is added in maintenance -- and
stands up the chart of accounts, tax codes and fiscal year. A client
cannot insert a company row itself (`0879`); until then any user could,
past that question, and own a company with no books.
`supabase/tests/company_by_its_function.sql` asserts it.

### A company made for a customer, and who can open it

`platform_create_organization` composes the ordinary `create_organization`
with `app.hand_company_over`, so a company made in the console arrives
with the same chart of accounts, tax codes, payment terms and warehouse
as one somebody signs up for. Then it **deletes the operator's own
membership**: `hand_company_over` steps an admin down to `admin` rather
than out, and an operator who made a hundred companies for customers
would otherwise hold standing access to all hundred. `0719` is where that
delete lives, and `platform_org_access.sql` asserts it.

`platform_update_organization` edits the name and the contact details and
nothing else. Not the tax defaults, the fiscal year or the books start
date — those change what the ledger does, and a platform operator
changing them from outside is a company's numbers moving with nobody in
it having asked.

`0720` adds who can open which company, from both ends:
`platform_user_organizations` for one person, `platform_org_members` for
one company, and `platform_assign_org_access` /
`platform_remove_org_access` to change it. Assigning upserts, because
"give somebody access" and "change their role" are the same request
arriving twice. Both refuse to leave a company without an owner — a
company nobody can administer is a support ticket that cannot be
answered from inside it — and an unknown role name is answered with the
ten that exist rather than with a failed enum cast.

### Support access, which is not a membership

Platform staff could read cross-tenant statistics and could not open a
customer's actual screens, so "your bank reconciliation is out by
RM 11,008.23" had to be debugged by asking the customer what they could
see. `0719` adds `support_access`: a row naming who, whose books, why,
and until when.

Four things make it different from giving yourself a membership.

- **It expires.** Capped at eight hours, and `app.support_access_active`
  is what every read goes through, so a session that has run out stops
  working without anybody pressing anything.
- **It reads and does not write.** `app.org_role` returns `auditor` for
  a support session — real membership first, via `coalesce`, so it can
  never *reduce* what somebody already had — and `auditor` is listed by
  `can_read_ledger` and by none of `can_write`, `can_post` or
  `can_admin`. The refusals are the same RLS policies that refuse an
  auditor.
- **A reason is required**, by the database and not only by the dialog,
  and the customer can read it. It is the whole difference between
  support and a back door, and a reason nobody can read afterwards is a
  reason nobody gave.
- **Either side can end it.** `end_support_access` accepts the
  administrator who holds it, any platform administrator, **and**
  `app.can_admin(org_id)` — so a company's own admin can shut the door
  from the inside, on their own Security page, without asking us.

It is written into the company's own `audit_logs` rather than only the
platform's trail, so it appears where the customer already looks. And
while one is open the app says so on **every screen**, in a banner above
the shell: `auditor` reads everything the owner can read, so the sales
list, the ledger and the payslips all look exactly as they would to
somebody who belongs there. Nothing else on the screen says whose books
these are.

### Modules and add-ons

Core modules (sales, ledger, contacts) are always on. Purchasing,
Inventory, CRM, e-Invoice and Legal are add-ons granted per tenant, and
the entitlement is checked **in the RLS write policies** — not merely
hidden in the UI. Reads stay open, so switching an add-on off stops new
records without hiding a tenant's own history.

Property is sold as two: `property_strata` and `property_nonstrata`. A
building either has strata titles or it does not, and the Strata
Management Act 2013 governs only the first — share units, a sinking
fund, a management corporation. The two modules share the site and unit
tables and nothing else. See `docs/property.md`.

### Registration and invitations

Anyone can register and create a company. An admin invites colleagues by
e-mail with an access type; when the invited person registers, the
database claims the pending invitation and drops them into the right
company with the right role.

### The app opens at the form, not the front page

`/` is the landing page on the web, and that is deliberate: somebody who typed
`iakauntan.com` has not come to sign in, they have come to find out what this
is. Nobody installs an accounting system from an app store to read about
accounting systems, so on iOS and Android `/` and `/welcome` resolve to the
sign-in form instead — in one hop, by asking what `/signin` itself answers,
because returning `/signin` flat put a signed-in platform operator through
four screens' worth of router rebuilds and the loop-freedom sweep in
`router_redirect_test.dart` refused it.

`core/surface.dart` is the one place that decides which surface this is. The
`kIsWeb` test in it comes first and is load-bearing: Flutter web in Safari on
an iPhone answers `TargetPlatform.iOS` to `defaultTargetPlatform`, because
that getter is about which look and feel to adopt rather than how the code was
compiled — so a check on the platform alone would take the front page away
from most of the product's visitors.

### Three passkey switches and a mobile register veto

`0638`. Platform console → Site pages → Sign-in now carries five switches
where it carried two:

* **Offer a passkey** — the website (`signin_show_passkey`, `0579`).
* **Offer a passkey in the Android app** (`signin_show_passkey_android`).
* **Offer a passkey in the iOS app** (`signin_show_passkey_ios`).
* **Offer an account** — the website (`signin_show_register`).
* **Offer an account in the apps** (`signin_show_register_mobile`).

The three passkey switches are separate because the three surfaces need three
different things done to them before the button can work: all of them need
passkeys switched on for the project in the Supabase dashboard, Android
additionally needs an `assetlinks.json` served from the domain, and iOS
additionally needs an Associated Domains entitlement and an
`apple-app-site-association`. Those are finished on different days by
different people, and two of them can be wrong in a way nothing in the app can
detect until somebody presses the button. One switch would mean the first
surface to be ready turning the button on for the two that are not. All three
ship **off**; `docs/passkeys.md` is the list.

`signin_show_register_mobile` ships **on**, unlike the other two, because it
takes something away rather than offering something new — a switch that ships
in the state which changes behaviour is a migration that changes behaviour. It
is a *veto* over `signin_show_register` rather than a replacement: the app
draws the link when both are on, so an operator who wants strangers to sign up
on the website and not in the app turns this one off and leaves the other
alone.

None of the five is a security control. `signup_enabled` is, and `0563`
enforces it with a trigger on `auth.users`; these decide only what is drawn.

### Loading skeletons, and where they are the wrong answer

`core/skeletons.dart`, over the `skeletonizer` package. `AsyncView` takes an
optional `skeleton:`, and where a screen supplies one it draws a grey outline
of the rows on the way instead of a spinner on an empty page.

**Opt-in, not the default**, and the line is about honesty rather than taste.
`core/page_waiting.dart` argues the opposite case for the pages a visitor sees
before signing in, and it is still right: those are operator-edited, so how
many bullets sit beside the form and whether there is a panel at all are things
the payload is about to decide. A skeleton there is a *guess* at a shape, and a
guess that turns out wrong is the same flicker in fainter grey. A list of
invoices is not that — rows, in a list, each with a name and an amount — so
drawing the shape says something true. A skeleton belongs where the layout is
already decided and only the values are missing.

Spinners stay for anything a person has just pressed. A spinner in a button
means "your press is being dealt with": it is about time passing, not about a
shape, and a bone in its place would say nothing.

The one thing worth testing hard is the geometry. A skeleton grid that breaks
at different widths from the real grid reflows the instant the data lands —
which is exactly the flicker a skeleton exists to remove, and nothing would
ever report it, because the outline and the content are never on screen at the
same moment. So `tileColumns` is a single shared function that both the
dashboard's metric grids and `TilesSkeleton` call, and `skeletons_test.dart`
samples widths either side of both breakpoints. Sampling only 1200, 800 and
400 did not catch a hardcoded copy — every one of them falls on the same side
of almost any plausible pair of breakpoints.

### Forgetting and changing a password

Two different situations, and they are deliberately not the same screen.

**Forgotten.** "Forgot password?" sends a reset e-mail pointing at
`/#/reset-password`. Redeeming that link *signs the user in* — which is
the trap in the naive version of this flow, because they would otherwise
land on the dashboard with the password they had forgotten still in
force, having proved only that they can read their own e-mail. So the
router watches for the recovery event and holds them on the reset screen
until `updateUser` has actually returned. No current password is asked
for: they do not have one they can remember, and possession of the link
is the proof. There is a way out — "I did not ask for this" signs them
straight back out.

**Known, and being changed.** Settings → Your account → Change password
*does* ask for the current one, and verifies it by signing in with it
before changing anything. Supabase's `updateUser` will change a password
on the strength of the session alone, so without that step a borrowed
laptop is enough to lock the owner out of their own books.

For this to work on a deployment, the origin must be in Supabase's
**Authentication → URL Configuration → Redirect URLs**. Add
`https://*.vercel.app/**` too if you want reset links from preview
deployments to come back to that preview instead of production.

---

## Security

`docs/pre-deployment.md` is the checklist run before this went live —
environment variables, debug code, what an error is allowed to say,
security headers, rate limiting, CORS and the database — with what each
check found, what was changed, and the four things that can only be done
from a dashboard. `docs/personal-data.md` is the companion map of where
personal data is collected, where it goes and what closing an account
does.

### Where secrets live, and what is public

`.env.example` lists every value the system reads from its environment
and names the one place each really lives. The short version:

| Class | Home | May it be in the repo or the bundle? |
|---|---|---|
| Publishable (anon) key, project URL, VAPID **public** key | `--dart-define`, defaults in `lib/src/core/env.dart` | Yes — public by design |
| Service role key, `SCHEDULER_SECRET`, `RESEND_API_KEY`, `WEB_PUSH_PRIVATE_KEY`, `FCM_SERVICE_ACCOUNT`, `CALL_SFU_SECRET`, `CALL_TURN_SECRET`, OCR provider keys | Supabase → **Edge Functions → Secrets** | Never |
| A company's own LHDN and OCR credentials | `einvoice_credentials`, `org_ocr_credentials` | Never — those tables are service-role-only |
| Deploy credentials, `SUPABASE_DB_PASSWORD` | GitHub → Actions **Secrets** | Never |

The publishable key being in the bundle is the design and not an
oversight: **row level security is the boundary, that key is not.** It is
safe for exactly as long as two things hold, and both are worth
re-checking after any schema change —

1. Every table in `public` has RLS enabled. All 177 do.
2. No SECURITY DEFINER function is granted to `anon` without a token
   check of its own. Three are: `open_shared_document`,
   `corp_open_signing_link` and `corp_sign_with_link`, each of which
   takes an unguessable token and is the whole point of the share and
   signing-link features.

`einvoice_credentials` and `org_ocr_credentials` carry RLS with **no
policies at all**, which denies everyone. Only the service role reaches
them, and it does so by bypassing RLS. That is deliberate: a company's
LHDN client secret should not be readable by that company's own owner
through the API.

### Rotate anything that was ever hardcoded

Git history keeps what the working tree has dropped. Removing a value
from a file does not remove it from the repository — anyone with a clone
still has every version of it.

At the time of writing, the values that have been committed to this
repository are the Supabase **publishable/anon** key (in
`lib/src/core/env.dart`, and formerly as a fallback in two workflow
files) and the **demo account password**. Both are public by design, so
neither is an incident. Nothing else — no service role key, no API key,
no connection string, no `.env` file — has ever been committed.

All the same, before this deployment carries real books:

- **Rotate the demo password and delete the demo users.** It is
  `Demo!Akaun2026` in the history and in every built bundle.
- **Do not set `DEMO_MODE`.** It defaults to off, so a build that forgets
  the flag ships a closed door — the demo password is not in the bundle at
  all. Since `0335` it is the outer of two gates: the sign-in screen also
  needs **Platform console → Sign in page → Offer the demo logins**, which
  is off until somebody turns it on. Leave both off.
- **Rotate any secret you believe may have been pasted anywhere** — a
  chat window, a ticket, a screenshot. Rotation is cheap; the assumption
  that it never leaked is not.

If a real secret is ever committed by accident, rotating it is the fix.
Rewriting history is not: the old object survives in every clone and
fork that already pulled.

### Row level security

Multi-tenant by `org_id` with row level security on every table. Policies
are generated in `0010_rls.sql` in tiers:

- **admin** (owner, admin) — numbering sequences, membership
- **post** (+ accountant) — ledger, accounts, tax codes, banking
- **write** (+ accounts clerk, sales, purchaser) — documents, contacts, items
- **read ledger** (+ auditor) — journals and audit trail

The helper functions RLS calls (`app.is_org_member` and friends) are
SECURITY DEFINER, which is what stops the `org_members` policies from
recursing into themselves.

Verified: a member sees their own org's rows; a non-member sees zero rows
across organizations, contacts, invoices and ledger lines, while shared
reference data stays readable to both.

### A guard that failed open

Found while testing the payment file, fixed in `0052`. `app.org_role`
returns null for someone who is not a member of the organization at all,
and in SQL `null = any (...)` is null rather than false — so
`app.has_org_role` handed a null to every `can_*` helper built on it.

RLS was never at risk: a policy whose `using` clause is null filters the
row out, which is the safe direction. The damage was in the twenty-six
SECURITY DEFINER functions guarded as `if not app.can_x(org) then raise`,
because `not null` is null and the branch never fired. Confirmed against
the live database: a signed-in user belonging to no organization could
read another company's payroll payment instruction — names, banks,
account numbers and net pay.

The fix is one `coalesce(..., false)` in `has_org_role`, which closes all
twenty-six call sites at once. Re-verified after the change: the outsider
is refused with `42501`, and the organization's owner still reads the
same three lines. `statutory.sql` now asserts that the predicate is a
hard `false` for a stranger organization, and exercises the refusal
through a real call, so this cannot come back quietly.

### What CI actually runs, and a day it was not running

`.github/workflows/ci.yml` analyzes and tests the Flutter app, then
starts a throwaway Supabase stack and runs every file in
`supabase/tests/` against the migrations *in that commit* rather than
against the hosted project. A third job, `edge`, type-checks every
function and runs seventeen `deno test` files over the logic worth
asserting: the whole LHDN path — the UBL document, the MyInvois client
and the credentials it picks — the CORS preflight, the VAPID keygen
checked against the code that consumes it, and the check that decides
whether a caller may act for every organization at once, where a mistake
in the permissive direction does not fail but hands the outbox to
whoever asks.

The Flutter side is held to the same standard, which is harder than it
sounds: a widget test can pass while asserting nothing at all, and
[docs/widget-tests.md](docs/widget-tests.md) lists ten specific ways it
does. `scripts/mutate.py` is how they were found — break the screen on
purpose and watch the test fail.

Two more jobs publish what those have passed, and wait on them: `deploy`
builds the web bundle and hands it to Vercel — see the Vercel pipeline
below for why that gate is there — and `functions` pushes every edge
function to Supabase. Every one, not a list: the job discovers them by
walking `supabase/functions` for a directory with an `index.ts` that is
not `_`-prefixed, which is sixteen today and was three when this
sentence first said three. `functions` additionally runs on the default
branch only, since there is one Supabase project and no such thing as a
preview of it; [docs/edge-functions.md](docs/edge-functions.md) has the
rest, including the drift it was written to end, and
[docs/schedulers.md](docs/schedulers.md) covers the three timers and the
credential they share.

Two things this pipeline cannot do are the DNS a company's own
subdomain and mailbox need — a wildcard certificate and a set of MX
records, neither of which a migration can arrange.
[docs/custom-domains.md](docs/custom-domains.md) is what to do about
that, in the order to do it, and the three settings that are invisible
until somebody tries to sign in at their own address.

`migrate` sits between the two, on the default branch only and before
either deploys, because a function or a screen that expects a column the
database does not have yet is the failure that ordering prevents. It
reports what is applied and what is pending once
`SUPABASE_DB_PASSWORD` is set, and applies it once the repository
variable `MIGRATIONS_AUTOPUSH` is `true` as well —
[docs/migrations.md](docs/migrations.md) explains why those are two
separate switches, and records the reconciliation of the hosted
project's migration history that had to happen before any of this could
be turned on.

[docs/ruflo.md](docs/ruflo.md) is a separate question about the same
machinery: what it would take to add [Ruflo](https://github.com/ruvnet/ruflo),
the agent harness, to the way this repository is worked on -- the two
install paths, which one writes over `CLAUDE.md`, and the three things
about this project (it deploys on green, its migrations are
append-only, it already has a knowledge graph) that decide which of
them is safe here. Nothing depends on it and nothing installs it.

That second job had been failing, unnoticed, since the suite grew a
second fixture organization. `app.seed_chart_of_accounts` creates a temp
table `on commit drop`, which only drops at COMMIT — and the whole suite
runs inside one transaction that is rolled back, so the second call died
on `relation "_coa" already exists`. The hosted project had been given
the one-line fix directly and the repository never received it, so the
assertions passed by hand and failed from a clean build. `0071` writes
that fix down. **A clean build from the migrations is the only thing that
tests the migrations**, which is the whole reason that job exists.

Every job that touches Flutter pins `flutter-version: 3.47.4` rather than
tracking `channel: stable`. A newer stable deprecated `DropdownButtonFormField`'s
`value` argument; with `--fatal-infos` that turned into 37 errors in code
nobody had touched. Bump the pin deliberately, with the deprecations
fixed in the same commit — which is exactly what the 3.32.0 → 3.47.4 bump
was: 137 analyzer issues, 109 of them that same `value` → `initialValue`
rename, ten `Radio.groupValue` uses that now want a `RadioGroup` ancestor,
and eight `experimental_member_use` warnings on GoTrue's passkey API.

The bump was forced by the `android` job rather than chosen. Flutter 3.32.0's
own Gradle plugin sets `fileMode` on a `Copy` task; Gradle 8.3 deprecated that
property and Gradle 9 removed it. `app/android` pins Gradle 9.3.1 and AGP
9.1.0, so Flutter 3.32.0 could not compile its own plugin and `assembleDebug`
died on `Unresolved reference 'fileMode'`. That was not a CI problem — the
Android build was broken for anybody on the pinned SDK, and the Android job
is the first thing that ever said so. 3.35.0 is the first stable whose plugin
drops `fileMode`; 3.47.4 is taken because it is the newest stable and because
`record: ^7.1.1` names it.

Supabase's linter reports no errors. Two warnings remain and are expected:
`citext` and `pg_trgm` living in `public` (moving them would break the
`citext` columns already in use), and signed-in users being able to call
the SECURITY DEFINER RPCs — which is the point, since each one checks
membership and role itself.

---

## Running it

The Flutter client defaults to the deployed project, so it runs with no
configuration:

```bash
cd app
flutter pub get
flutter run -d chrome          # web
flutter run                    # connected device or emulator
```

Point it elsewhere with:

```bash
flutter build web --release \
  --dart-define=SUPABASE_URL=https://<ref>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<publishable key>
```

Only the **publishable** key belongs in the client — RLS is what protects
the data. The service role key must never appear in the app or the repo.

### Deploying the web app

The build is a folder of static files. There is no server to run: any
static host will do, and the app talks to Supabase straight from the
browser.

```bash
cd app
flutter build web --release --no-web-resources-cdn
# → app/build/web/  (~26 MB on disk; the browser fetches far less)
```

**`--no-web-resources-cdn` is not optional.** Without it the bundle
fetches the CanvasKit renderer from `www.gstatic.com` at run time. That
request happens *before* `main()` runs, so if the CDN is blocked — a
corporate firewall, a filtered network, a captive portal — the user gets
a blank white page and the "Cannot reach iAkauntan" screen never gets a
chance to explain itself. Verified: with the flag off and gstatic blocked
the page renders nothing; with it on, the same environment boots to the
sign-in screen. The renderer is 20 MB of the build output, and it is why
the flag costs nothing but a slightly larger upload.

Routing is Flutter's default hash strategy, so `/#/sign/<token>` and
every other deep link resolve client-side — **no rewrite rules, no
`try_files`, no SPA fallback configuration**. Serving `index.html` at the
root is the whole requirement.

Under a sub-path (a GitHub Pages project site, say) add
`--base-href=/<repo>/`.

Then, in the Supabase dashboard under **Authentication → URL
Configuration**, set **Site URL** to the deployed origin and add it to
**Redirect URLs**. Sign-up confirmation uses Site URL; password reset
links are aimed explicitly at `<origin>/#/reset-password` and are refused
unless that origin is allowed. Left at the defaults, both send your users
to `localhost`.

Two things to do before real users arrive:

- Delete the demo logins and the demo organization (below).
- Replace the seeded statutory schedules, which are `is_verified = false`
  on purpose.

#### GET.host

From December 2026 the web app moves to GET.host on the office Mac mini
(<https://host.getcdn.link>), as getride.my did: Vercel answers every
request with `402 DEPLOYMENT_DISABLED`. `deploy/web/Dockerfile` builds the
same bundle into an nginx image whose configuration is generated from
`deploy/vercel-output-config.json`, the `gethost` job in `ci.yml` asks
GET.host to deploy each commit once the tests and migrations pass, and the
repository variable `WEB_HOST=gethost` says which host serves
iakauntan.com. The setup, the DNS switch and the way back are in
`deploy/web/README.md`.

#### The Vercel pipeline

The `deploy` job in `.github/workflows/ci.yml` builds the bundle and
uploads it to Vercel **prebuilt**. Vercel has no Flutter build image, and
teaching its build container to install one on every deploy is slow and
brittle — so Vercel never sees Dart, it serves a folder.

Pushes to the default branch go to production. Every other branch gets a
preview URL. A pull request gets neither: it is somebody else's commit by
definition, so it gets the checks and not the deploy credentials.

**It waits on the tests, and that is not how it started.** Publishing
used to live in its own `deploy.yml`, which repeated the Flutter checks
rather than trusting CI — sound reasoning about a separate workflow,
since green last time is not green now. What it could not repeat was the
database job, and nothing connected the two: a red ledger suite and a
green deploy on the same commit were not a contradiction. Three commits
published to production while `ledger.sql` was failing. Nothing harmful
got out, because the failure was a test asserting behaviour that had been
deliberately removed — but the same arrangement would have shipped wrong
EPF arithmetic or a period control that had stopped holding, just as
quietly.

So the deploy is now a job in this workflow with `needs: [flutter,
database]`. Inside one workflow the dependency is real — the same commit,
the same checkout, the same pinned SDK, and the job does not start unless
both passed — which is why the repeated `flutter analyze` and `flutter
test` have gone with it. The concurrency group that supersedes an
in-flight deploy sits on the job rather than the workflow, so a newer
commit cancels the older one's *deploy* without cancelling its tests;
those are the record of whether that commit was sound and are worth
keeping even once it has been passed.

**Do not import the repository into Vercel as a Git project.** If you do,
Vercel runs its own build, finds no Flutter and no output directory, and
publishes an empty deployment — which is what a bare `404: NOT_FOUND` on
your Vercel URL means. The root `vercel.json` sets
`git.deploymentEnabled: false` to stop that happening; if a Git
integration was already connected, disconnect it under Project Settings →
Git, because deployments it already made will otherwise stay as
production. Create the project instead with one `vercel link` from a
local checkout, and let the workflow do every deploy.

**One repository secret is needed**: `VERCEL_TOKEN`, from Vercel →
Account Settings → Tokens. Until it is set, **nothing is deployed** — the
job emits a warning and a "Nothing was deployed" run summary saying so,
and passes rather than painting every push red. A green tick on this
workflow is not proof that anything shipped; read the summary.

`VERCEL_ORG_ID` and `VERCEL_PROJECT_ID` are written into the workflow
rather than stored as secrets. They are identifiers, not credentials:
they name the project and grant nothing without the token. Setting a
secret or a repository **variable** of either name overrides them, which
is what to do if this repo ever deploys to a different project.

Optionally set the repository **variables** `SUPABASE_URL` and
`SUPABASE_ANON_KEY` to point a deployment at a different project; unset,
the build uses the defaults compiled into `lib/src/core/env.dart`. Only
ever the publishable key.

`deploy/vercel-output-config.json` carries the response headers. Two
things in it were established by testing the real bundle in a browser
rather than copied from a template:

- **`Cache-Control: public, max-age=0, must-revalidate` on everything.**
  Flutter's web output has no content hashes in its filenames —
  `main.dart.js` is `main.dart.js` in every build — so caching anything
  for long would serve stale code after a deploy. Revalidation still
  returns 304s, and the service worker does the real offline caching from
  its own hashed resource map.
- **A Content-Security-Policy that the app actually runs under.** It needs
  `'wasm-unsafe-eval'` for CanvasKit and `'unsafe-inline'` styles because
  Flutter injects them. It also has to allow `fonts.gstatic.com`: the
  Flutter engine fetches its fallback Roboto at start-up. The app does not
  need that font — it bundles Plus Jakarta Sans and renders identically
  with the request blocked, which I checked — but without the exception
  every page load logs a violation, and a real one would be lost in the
  noise. Verified: the app boots with zero CSP violations under this
  policy. If you point the app at a different Supabase project, change
  `connect-src` and `img-src` to name it or every request will be refused.

### Backend changes

```bash
supabase link --project-ref ewwcgtnniwqndrzukksm
supabase db push
```

The edge functions are **not** in that list. All three are redeployed by
CI on every push to the default branch, so a hand deploy is only ever a
way for the hosted copy to stop matching the repository — which is what
it did, undetected, until the `functions` job existed. See
[docs/edge-functions.md](docs/edge-functions.md), which is also where the
one repository secret it needs is written down.

### The knowledge graph

[graphify](https://github.com/Graphify-Labs/graphify) maps the repository
into a queryable graph — 2,946 nodes and 4,409 edges across the Dart app,
the SQL migrations and the edge functions — so a question can be answered
by traversal instead of grep. `graphify-out/graph.json` and
`GRAPH_REPORT.md` are committed, so a fresh checkout starts with the map
already built.

```bash
uv tool install "graphifyy[sql]"   # the [sql] extra is not optional here
graphify claude install --project  # your machine's hooks (git-ignored)
```

The `[sql]` extra matters: without `tree-sitter-sql` every one of the
six hundred-odd migrations contributes nothing, and in this codebase the
migrations *are* the business logic — the graph goes from 25,212 nodes
to 30,688 with it. Those two figures are the ones `CLAUDE.md` carries,
and this paragraph is where they are kept in step; the pair it used to
quote were measured when there were seventy-four migrations.

```bash
graphify explain "public.corp_sign_with_link"  # a symbol and its neighbours
graphify god-nodes --top 12                    # what everything hangs off
graphify update .                              # after code changes, no API cost
```

Everything above is local tree-sitter parsing — deterministic, no model
involved, nothing leaves the machine. Community names in `GRAPH_REPORT.md`
are file-name placeholders because no LLM key is configured; `graphify
label .` with a key set will name them properly. Rebuild the clickable
`graph.html` (git-ignored, 2.3 MB) with `graphify cluster-only .`.

**Two things to know before you trust an answer from it**, both caused by
this schema being a stack of `create or replace` migrations rather than one
file:

- A function replaced across several migrations is several nodes.
  `graphify explain "public.post_payroll_run"` reports the ambiguity and
  lists all three definitions with their ids — which is useful in itself,
  but you must then ask about the id of the *latest* one to see what the
  function actually does today.
- A table is minted once by the migration that created it and again as a
  bare node carrying references from every other migration. So "what
  touches this table" means looking at both nodes, and `affected` needs
  the SQL edge kinds spelled out, since it traverses call and import edges
  by default:

  ```bash
  graphify affected "supabase_migrations_0069_document_signatures_public_corp_signatures" \
    --relation reads_from --relation writes_to
  ```

The graph is a fast index, not a source of truth. For anything statutory,
read the migration.

`graphify extract . --postgres <dsn>` can also map the live schema
directly, which would pick up what the migrations describe only
cumulatively. It has not been run here — it needs a database password,
and that does not belong in this repo.

---

## Demo data

Six worked companies are loaded in the project, rebuilt together by
`app.demo_rebuild()`: **Sinar Teknologi Sdn Bhd** (a trading company with
a full financial year, payroll, a helpdesk and a trade counter),
**Amanah Setiausaha Sdn Bhd** (a corp-sec practice), **Harta Prima
Management Sdn Bhd** (a strata scheme and a commercial block), and three
shops that between them cover every kind of till the POS module sells —
**Warung Sedap Enterprise** (a café mid-service, with the kiosk by its
door), **Seri Ayu Salon & Spa Sdn Bhd** (a day of appointments) and
**Roti Warisan Enterprise** (a van whose morning takings landed after
the signal came back). See `docs/pos.md`.

All eight logins share the password `Demo!Akaun2026`:

| Login | Sees |
| --- | --- |
| `demo@iakauntan.com` | Owner — the whole company |
| `clerk@iakauntan.com` | Accounts Clerk — can prepare, cannot post |
| `auditor@iakauntan.com` | Auditor — reads the ledger, writes nothing |
| `secretary@iakauntan.com` | Company secretary — a practice and its clients |
| `property@iakauntan.com` | Property manager — a strata scheme and a commercial block |
| `warung@iakauntan.com` | Café owner — tables, kitchen screen and a kiosk |
| `salon@iakauntan.com` | Salon owner — two chairs, a day of bookings, a monthly package |
| `stall@iakauntan.com` | Stall owner — one phone, and sales that landed offline |

### A practice on a real account

The demo companies above stand on their own. A practice does not: an
accounting or company secretarial firm holds *other people's* books, and
`0450`'s firm layer sat unused because no seed had ever built one.

`app.demo_practice_rebuild('someone@example.com')` does, on a login that
already exists:

```
select app.demo_practice_rebuild('accountant@iakauntan.com');
```

It makes the firm **Accountant & Co.**, puts the real account in it as a
partner, and builds four demo companies into its portfolio — the
practice's own books (with the statutory registers of three client
companies on them) and those same three companies as tenants of their
own, each with a year of invoices, the older ones settled and the last
two months still owed.

The real account owns none of it. It holds a `firm_members` row and
reaches all four companies through `firm_id`, which is what a practice
actually is, and what lets the whole portfolio be removed again.

Three things to know before running it:

- **The address must already have signed up.** It refuses one that has
  not, and creates nothing. A practice whose only partner is an
  unaccepted invitation is a practice nobody can open.
- **Run it after `app.demo_rebuild()`, not before.** The global rebuild
  removes every company marked demo, and these are marked demo so that
  they can be removed at all.
- **It only tears down its own.** A second run replaces the four
  companies attached to that firm and the `@geswant.demo` logins it made,
  and touches nothing else — including a company the practice keeps that
  is *not* flagged demo, which it refuses to delete and says so.

A practice built under the earlier name is renamed rather than joined by
a second firm; see `0468`.

See `0463`, and `supabase/tests/demo_practice.sql` for what is asserted.

**None of that needs typing.** The sign-in page lists those eight accounts
under *or look around a demo*, each described by what it will show rather
than by the name of its role, and a tap signs straight in.

**`superadmin@iakauntan.com` is deliberately not among them.** Every other
demo login is scoped to a demo company, so the worst a visitor can do is
scribble on invented books. The platform operator console is scoped to
nothing — it lists every tenant on the deployment and can change their
status, which would include a real company the day one signs up.

Leaving it off the list is not the same as closing it: the account still
signs in if somebody types the password above, which this file publishes.
**Rotate it.** `0077` has already taken the credential lock off that one
account, which is what makes the password changeable — so the only step
left is setting a new one, in **Supabase → Authentication → Users →
superadmin@iakauntan.com → Reset password**.

Until that is done the account is at its least protected: the published
password works *and* can now be changed by anybody who uses it. That is
the unavoidable shape of the fix — a password cannot be rotated while it
is frozen — but it is a reason to do it now rather than later. To put the
freeze back instead, reverse `0077`. It is the same
`signInWithPassword` call the form makes, not a side door — a visitor
should reach the app the way everybody else does, or the demo is
demonstrating something other than the product.

**Turn it off before this project holds a real ledger.** The panel ships
the demo password inside the bundle, which is harmless only while those
eight accounts are the only thing it opens. Two things to do, together:

- set the repository variable `DEMO_MODE` to `false` (or build with
  `--dart-define=DEMO_MODE=false`), which takes the demo password out of
  the bundle; and
- delete the demo users and every demo organization — `app.demo_teardown()`
  does both, and is what `app.demo_rebuild()` calls first.

**There are two gates, and they are different kinds of thing.** `0335`
added the second: `demo_accounts_enabled` on `landing_page`, switched
from **Platform console → Sign in page**, and off by default. It decides
whether the sign-in screen *offers* the list, which is a decision about
what the platform is doing this week and belongs where the operator is
looking.

It does not replace the compile-time flag, and could not: a row cannot
un-ship a password that is already in the JavaScript. So the flag stays
the outer gate and stays the one that matters for the paragraph above —
turning the console switch off hides the panel, but only a build without
`DEMO_MODE` stops shipping the credential. A door that can be reopened by
editing a row is not closed; a door that is only ever opened by a rebuild
is one nobody can close on a Tuesday afternoon. Hence both.

**The demo credentials are frozen in the database.** Handing a stranger a
session on a shared account means handing them the ability to change its
password and lock out every visitor after them — or move its email and
take the account. `0076` puts a trigger on `auth.users` that refuses any
change to the password, email or phone of an account flagged
`app_metadata.demo`, and the eight seeded logins carry that flag.

It is a trigger rather than a hidden button because the change is an
ordinary POST to GoTrue's `/auth/v1/user`, which never passes through
this app: anyone with a demo session and the publishable key can make it
with curl. Settings hides the button and the sign-in page refuses to
e-mail a reset link, but neither is the rule.

Signing in still writes `last_sign_in_at`, and a reset link can still be
requested — only the columns that would take the account away are
frozen. To rotate the demo password later, clear the flag first, which
needs the service role:

```sql
update auth.users set raw_app_meta_data = raw_app_meta_data - 'demo'
 where email = 'demo@iakauntan.com';
```

### Printing what a customer or an employee receives

Six things render to PDF and download: the **invoice** (from its
editor), the **payslip** (from the payslip screen), any **secretarial
document** (from the company's Documents tab), the four **reports**
(Profit & Loss, Balance Sheet, Trial Balance, SST Summary — the icon in
the Reports app bar exports whichever tab you are on), and a customer
**statement of account** (from the customer's own screen). They share one
letterhead and one embedded typeface, so an invoice and a report cannot
disagree about the company's own address.

**The letterhead carries the company logo**, uploaded under Settings →
Company (administrators only, matching the storage policy — the bucket
refuses a write whose first path segment is not an organization the
caller administers). It prints top left, wherever the letterhead appears,
at a fixed size with the aspect ratio preserved, so a tall logo cannot
push the identity block down the page. A company without one still prints a
proper letterhead: the mark is an addition to the registered name and
numbers, never a replacement, because a tax invoice has to carry those
whatever it looks like.

**A company that prints onto its own letterhead paper turns the block
off** — Settings → Company → *Printed stationery*. It is a company
setting rather than a choice on every download, because owning headed
paper is a fact about the business, not about one invoice. With it on,
invoices and payslips start 42 mm down the first page
(`PdfKit.stationeryReserve`, a guess about somebody else's stationery and
therefore written down where it can be changed) so nothing lands on top
of the printed header, and the logo is not embedded at all.

What the setting does **not** do is drop the registration, TIN and SST
numbers. Those move down the page in small type instead. Printed
stationery routinely carries a company's name and address but not its SST
registration, and the Sales Tax Act asks for those on the invoice rather
than on the paper — so suppressing them to tidy the layout would quietly
produce invalid tax invoices. The default is off, which is the only safe
assumption for a PDF that gets e-mailed: nothing outside the file
supplies the company's details.

**On a secretarial document the letterhead is an option, never the
default.** The PDF button gives a bare copy; "Download PDF on your
letterhead" is a separate entry in the row's overflow menu, and it saves
under a different filename so the two are distinguishable on disk. The
distinction is not cosmetic: a board resolution belongs to the client
company whose board passed it — its name is already the first line of the
text — so a practice's mark at the top could be read as though the
practice resolved something. When the letterhead is used, the identity
block is followed by **"Prepared by …"** and a rule, and the document
proper starts below the line still announcing its own company in its own
first words.

**A report and a statement carry the letterhead too**, for the same
reason an invoice does: once the PDF leaves the app nothing else says
whose numbers these are, and a balance sheet with no name on it is not
evidence of anything. Both honour the printed-stationery setting.

Two structural decisions there are worth knowing about:

- **The screen and the PDF render the same spec.** `report_spec.dart`
  turns the rows the database returns into sections, grids and
  highlights; `reports_screen.dart` draws that on screen and
  `report_pdf.dart` draws it on a page. Neither computes a figure of its
  own. A printed profit and loss that disagrees with the one on screen is
  worse than having no PDF at all, and the way that happens is two copies
  of the same filter drifting apart — so there is only one copy, and the
  arithmetic is tested without a widget tree.
- **The statement is an open-item statement and says so.** It lists what
  is still unpaid as at a date, with an ageing summary; it is not a
  transaction history and carries no balance brought forward. A customer
  reconciling against their own ledger needs to know which of the two
  they are holding. The bands are inclusive at the top — 30 days overdue
  is in *1–30*, not *31–60* — because that is what the customer's own
  aged listing will assume, and a document with no due date is counted as
  not yet due rather than as maximally overdue.

Two things the layouts get right on purpose:

- **Tax is a column on the invoice, not a line at the bottom.** A bill
  carrying two tax rates has to show which line bore which, and the
  discount and tax columns only appear when some line actually uses them.
  An unposted document prints `DRAFT — not yet posted to the ledger`,
  because a draft that looks like a tax invoice is a document somebody
  pays against.
- **The payslip itemises from the payslip lines, never the summary
  fields.** Basic salary is an earning line and EPF, SOCSO, EIS and PCB
  are deduction lines, so printing the scalar columns beside them would
  list every statutory figure twice — and the totals would still foot,
  which is exactly what would make it hard to notice. Employer
  contributions sit below the net pay, outside it, labelled as not
  deducted. If the contribution schedules are unverified, the payslip
  says so on its face, because the payslip is what the employee keeps.

### The secretarial practice

`secretary@iakauntan.com` owns a second organization, **Amanah Setiausaha
Sdn Bhd**, with the secretarial add-on enabled — a separate company
rather than a role inside Sinar Teknologi, because the module is about
managing *other people's* companies. Nurul Aina is the named s.236
secretary on all three client boards.

| Client | Incorporated | FYE | Why it is there |
| --- | --- | --- | --- |
| Kilang Lestari Sdn Bhd | 14 Mar 2019 | 31 Dec | Two directors and a share transfer |
| Bayu Digital Sdn Bhd | 30 Sep 2022 | 30 Jun | A 30 September anniversary, and a June year end |
| Pinang Holdings Berhad | 20 Jan 2015 | 31 Mar | Public, so the AGM obligation applies |

The clients differ on purpose, so the deadline list exercises the
arithmetic rather than repeating one date:

- Annual Returns fall 30 days after the **incorporation anniversary**, not
  the year end — 30 Sep 2025 gives 30 Oct 2025, 14 Mar 2026 gives
  13 Apr 2026.
- Financial statements are 180 days from the year end plus 30 to lodge, so
  a 30 June year end is due 26 Jan and a 31 December one 29 July.
- **Only Pinang Holdings gets an AGM.** s.340 binds public companies; the
  two Sdn Bhds are absent from that line, which is the rule working rather
  than data missing.

Kilang Lestari also carries a share transfer — 10,000 of Lim Wei Ming's
70,000 to Siti Zubaidah on 19 Feb 2024 — so the register of members shows
60/40 computed from the event stream rather than stored, with the
movement date against both holders.

There is also a worked legal matter (`MAT-2026-00001`) with RM 5,500 held
in the client account and unbilled time against it.

Delete these logins and **both** organizations before going anywhere near
real books.

None of this is in a migration. The demo users and their companies were
made directly against the hosted project, so a fresh `supabase db push`
gives you an empty system rather than somebody else's fictional clients —
which is the right default, and the reason there is nothing here to
delete from the repository.

### `Database error querying schema`

If sign-in fails with

```json
{"code":"unexpected_failure","message":"Database error querying schema"}
```

the password is not the problem and neither is the deployment. GoTrue
reads `auth.users` into Go structs where the token columns are
non-nullable strings, so a user whose `confirmation_token`,
`recovery_token`, `email_change_token_new`, `email_change_token_current`,
`phone_change_token`, `reauthentication_token`, `email_change` or
`phone_change` is **NULL** cannot be scanned at all. The API answers 500
before it ever looks at the password, which is why the message points
nowhere near the cause. The auth log says it plainly:

```
error finding user: sql: Scan error on column index 3,
name "confirmation_token": converting NULL to string is unsupported
```

It happens to any user inserted with plain SQL rather than created
through the Auth API, which writes `''`. The demo logins were made that
way and hit it. The fix is NULL → empty string on those columns, and it
touches no credentials:

```sql
update auth.users set
  confirmation_token         = coalesce(confirmation_token, ''),
  recovery_token             = coalesce(recovery_token, ''),
  email_change_token_new     = coalesce(email_change_token_new, ''),
  email_change_token_current = coalesce(email_change_token_current, ''),
  phone_change_token         = coalesce(phone_change_token, ''),
  reauthentication_token     = coalesce(reauthentication_token, ''),
  email_change               = coalesce(email_change, ''),
  phone_change               = coalesce(phone_change, '');
```

Make users through the Auth API where you can. `supabase/tests/_helpers.sql`
writes the empty strings explicitly, because that is the fixture anyone
will copy.

---

## Not built yet

Stated plainly so nothing here is mistaken for finished:

- ~~XAdES digital signature for e-Invoice version 1.1.~~ Built, `0615`,
  and **unproven**: the signature is made, both digests are asserted to
  recompute and the certificate's key is proved to match it before
  anything is stored, but nothing here has ever been submitted to
  MyInvois. `docs/einvoice-signing.md` says what is unverified and what
  closing it takes — a preprod credential and one submission, not code.
- ~~Consolidated B2C e-Invoice: the monthly rollup now runs and starts the
  7-day clock, but **submitting** the consolidation is still manual — the
  scheduler does not hold MyInvois credentials.~~ Built, `0616`. That line
  was too kind to itself: submitting was not manual, it was impossible.
  `einvoice_consolidations.einvoice_id` has been nullable and null since
  `0007` and nothing in this product ever wrote it, so the clock started
  and ran out against nothing.
  `prepare_consolidated_einvoice` builds the document LHDN asks for —
  general public buyer, one line per receipt, classification `004` — and
  `.github/workflows/file-consolidations.yml` files every company's,
  daily, through the same `SCHEDULER_SECRET` the other timers use. A
  company that cannot submit is **reported rather than attempted**, with
  the setup step it is missing named
- ~~Self-billed e-Invoice for foreign suppliers: schema supports it, no
  UI.~~ Built, `0611`. The schema half was real — codes 11 to 14 in
  `ref_einvoice_types` since `0011`, `requires_self_billed` since `0006`
  — and unreachable, because the only thing that ever built an
  `einvoice_documents` row took a SALES document. A bill from a supplier
  outside Malaysia is now marked as owing one when it is created,
  `prepare_self_billed_einvoice` builds it, and the same MyInvois
  submission sends it. The one thing worth knowing: the supplier block
  still holds the supplier. On a self-billed invoice we are the buyer,
  so our company goes in the BUYER block — the opposite way round from
  a sale, and a document with it backwards validates, balances and
  reports us as the vendor of a supply we bought
- ~~Goods Received and Purchase Request screens.~~ Both are reachable —
  they are rows in `docTypes` and the router builds their addresses from
  the same table. What that made reachable was a defect: a goods received
  note received no goods. Ten units bought through one arrived nowhere,
  silently, because the bill skipped receiving on the grounds that the
  note had already done it and nothing ever had. `0609` makes the note
  post — Dr Inventory, Cr 2118 Goods Received Not Invoiced, cleared by
  the bill — and **does not backfill**: a company that has used that path
  has a stock count to do, and `docs/goods-received.md` has the query
  that says how much is at stake. The sales side carried the same
  sentence until `0902`: an invoice raised from a delivery order skipped
  its stock movement because the delivery order had sent the goods, and
  no delivery order ever had -- one does not post. The cost of sales
  still left 1310, so the ledger and the shelf parted, and crediting
  the invoice put back goods that had never gone. The invoice now moves
  its own stock, whatever it was raised from; a delivery order stays the
  paper that travels with the goods. And a purchase order could go both
  ways at once -- received on a note and billed straight from the order,
  each receiving the goods -- until `0903` made the two draw on the one
  quantity: goods received on a note are billed from the note. The
  counters that hold all of this -- what each line has had invoiced,
  delivered, billed and received, and the order's fulfilment -- are the
  database's alone since `0904`; a client that zeroed one could take the
  same quantity forward again. So, since `0905`, are a document's
  subtotal, tax and total: posting reads them off the header, and an
  invoice whose line charged 80 of tax could be given a header that
  said none. And since `0907` so is an invoice's applied amount, which
  nothing ever wrote but the balance subtracted: typed in by hand it
  left an invoice of RM1,080 owing RM80 to the credit limit, the portal
  and the reminders, the receivable still holding all of it. An
  approval, since `0908`, covers what was approved: no more than its
  amount, in ringgit, and made out to the same customer or supplier. An
  invoice approved at RM6,000 could be raised to RM600,000 and posted,
  past the director a RM100,000 rule names, and a rule's ringgit amount
  was compared with a foreign document's own-currency total. And a
  draft's discount, shipping or rate changed on its header alone works
  its totals out again (`0909`): until then the totals waited for a
  line to move, so shipping left the journal unbalanced, a percentage
  was never taken off, and a new rate reached the ledger but not the
  ringgit total the dashboard adds up
- An import is rolled back by deleting what it tagged, so since `0910`
  only an import tags a row. Until then anybody who could edit a contact
  could set its `import_batch_id` to an open import, and the owner's
  rollback deleted a customer the company had typed itself
- What a document was raised from is set by transferring or crediting it,
  since `0911`, and not by hand. A bill raised from a goods received note
  clears what the note accrued instead of receiving the goods again, and
  it decides that from its parent; cut from its note by one update, a
  bill for ten took ten more onto the shelf and doubled the inventory
- An account fits where it is used, since `0912`, for every writer: a
  customer's receivable account is an active receivables account that
  is not a heading, and a supplier's payable the same for payables; a
  document line's account and an item's four are not a heading, a bank,
  a till, a receivable or a payable. Until then a customer whose
  receivable was the bank posted RM1,000 of invoice as money in the
  bank, and the invoice still said it was owed
- A line carries forward a line of the document its own was raised
  from, and nothing else, since `0913`. The progress counters and what
  can still be transferred are counted from those links; until then a
  bill typed by hand could name a goods received note's line, mark the
  note billed so that billing it was refused, and receive the goods a
  second time itself
- An item holding stock keeps tracking it, since `0914`, for every
  writer: it may not stop tracking inventory, nor stop being a stock
  item, while any warehouse holds some. Posting moves stock and books its
  cost only for a tracked item; until then one switch let ten units sell
  with no cost of sales and stay on the shelf
- Stock is kept in 1310, since `0915`, for every writer: an item's stock
  account, when it names one, is the company's 1310. Receiving and
  adjusting honoured an item's own account and the eight other stock
  paths post to 1310 by number, so an item given 1320 took goods in on
  1320 and out of 1310
- How an item is tracked -- not at all, by batch, by serial number --
  changes only with none on hand, since `0916`, for every writer. Turned
  on with ten on the shelf, the ten could not be sold, named or unnamed;
  turned off with ten in a batch, they sold unnamed and the batch went on
  saying they were there. Adjust the stock out, change it, adjust it
  back in
- An item's unit changes only with nothing counted in it, since `0917`,
  for every writer: no stock on hand in any warehouse and no pack size
  set. Stock, its cost and the pack sizes are all counted in the unit;
  ten litres at RM25 relabelled millilitres let one litre sold take a
  thousand of them and book RM25,000 of cost
- A hidden item holds no stock, since `0918`, for every writer. The stock
  listing leaves out an item that is switched off or soft-deleted, so an
  item holding stock may not be hidden, and a hidden one takes no stock
  -- what it already holds can still leave. Until then either road left
  the listing short of what account 1310 held
- A payroll account fits its line, since `0919`, for every writer.
  `payroll_settings` may name an account for each of payroll's five
  expense lines and six payable lines; each is now an active account of
  its line's kind -- expense or liability -- that is not a heading,
  asked when it is set or changed. Until then EPF owed could be the
  bank and net salaries owed a revenue account, and a payroll posted
  there. Unset still means the chart's numbered account
- The chart is shaped by `upsert_account`, since `0920`. A client's own
  statement no longer inserts an account, or changes one's number,
  kind, subtype, heading flag or parent: `upsert_account` holds the
  rules for all of those, and a direct write by the same person stepped
  round every one -- an account holding revenue became a liability by
  one update. Its name, description and tax treatment are written as
  before; the functions and the importers pass. `0829` did the same
  for closing an account
- An account still named is not closed, since `0921`. `retire_account`
  refuses an account that payroll settings, a contact, an item, a
  claim type, a fixed asset, a payment method, a recurring journal or
  document, or revenue still to recognise names for a posting, and
  says which: those are read every time something posts through them,
  and a payroll, an invoice, a claim, a month's depreciation, a
  recurring journal and a year of deferred revenue were each measured
  landing in an account closed under them. Not asked, because no
  posting reads them: an item's cost of sales account, a tax code's
  two accounts and a salary component's
- An account a draft still names is not closed, since `0922`. A
  line's account is fixed when the line is written and read when the
  document posts, so `retire_account` also refuses an account that a
  sales or purchase document not yet posted, an expense or its split,
  or a stock adjustment still names, and says which. An order counts
  until its lines have all been carried on into the invoice or bill;
  one voided, rejected, cancelled or removed does not
- A closed account takes no new name, since `0923`, for every writer.
  An item, a document line, an expense or its split, a claim type, a
  payment method, a fixed asset, a stock adjustment and a recurring
  journal or document each refuse an account that is closed already,
  asked when the account is set or changed -- the other door to
  `0921` and `0922`. A line carried on from the line it came from
  keeps that line's account, so a document already in train can still
  be finished
- A credit note goes back where the sale was booked, since `0924`.
  `credit_sales_invoice` wrote its credit lines with no account, so a
  credit posted to Sales whatever the invoice's line had named: an
  invoice on 4150 credited in full left 4150 -100 and 4100 +100. It
  now carries each line's account, as `credit_purchase_bill` always
  did. On both, a line whose account has been closed since names none
  and posts as a line without one does -- `0923` would otherwise
  refuse the whole credit
- An account is described only to its own company, since `0925`.
  `0912`'s refusal says what kind of account it found, and looked the
  account up by id alone: given another company's account of the wrong
  kind, it named that company's account in the message. It now reads
  only the row's own company's accounts and leaves the rest to the
  tenant key, which names none, as `0919` and `0923` already did
- Every account fits where it is used, since `0926`. `0912`'s rule --
  no heading, bank, till, receivable or payable -- now asks an
  expense and its split, a claim type, a payment method's charge, a
  fixed asset's three accounts, a stock adjustment and a landed cost
  charge, for every writer. An expense on receivables posted a
  receivable with no customer; a landed cost charge took anything,
  1310 itself included, which moved the stock with nothing in the
  ledger. A landed cost charge now also refuses a closed account, and
  neither it nor a stock adjustment may be 1310, the stock they post
  the other side of; 1320 Goods in Transit is still a charge's account
- An account a landed cost run names is not closed, since `0927`.
  `retire_account` closed an account a draft run's charge named, and
  the run, posted after, credited the closed account. It now refuses
  while a draft run names it, as it does for a draft invoice, bill,
  expense or stock adjustment since `0922`
- A landed cost run follows its goods, since `0928`. A run took any
  date and posted its journal and its stock movement on it: one dated
  sixty days before its bill put freight onto stock that was not there
  yet. It may now not be dated before the goods on any bill it spreads
  over arrived -- the bill's receipt, or the goods received note's it
  was raised from -- asked when it is saved and again when it posts
- A document is not posted to a closed account, since `0929`. A goods
  received note posted and not yet billed did not hold its line's
  account open, and the bill raised from it carried that account on
  and posted into it after it had closed. A sales or purchase document
  is now not posted while a line names a closed account; the refusal
  names the line, to be coded to an open one
- A reversal reverses all of a line, since `0930`. `reverse_gl_entry`,
  which every void goes through, swapped a line's ringgit and copied
  nothing else it said: a reversed foreign bill left its dollars on the
  payable, and its project, department and matter kept half of the
  pair. It now swaps the foreign amounts too and copies the tax figure,
  the project, the department and the matter
- A credit gives back what was charged, since `0931`. A credit note
  copied a line's price and not its own discount: an invoice of RM900,
  RM1,000 less 10%, credited in full gave back RM1,000, and receivables
  and sales both went RM100 below nothing. It now carries the line's
  discount -- a fixed one shared by the quantity credited so part-credits
  give back exactly the whole -- with its project, department and
  matter; and an order raised into an invoice or bill keeps its matter
- A credit names the line it credits, since `0932`. What was left to
  credit was counted by item and description, and only from notes still
  `posted`: of two lines alike, crediting one refused the other, and a
  note allocated to its invoice stopped counting, so the same line could
  be credited twice. Each credit line now names the line it credits, and
  a note counts once it has reached the ledger, allocated or not
- A schedule's document stands alone, since `0933`. A schedule is a
  snapshot of an invoice or a bill, and it kept the line's tie to the
  order it was raised from: every month it ran counted against that
  order, past the order's own quantity. The snapshot now leaves out what
  ties a line to another document, and each raise clears it
- A credited invoice is not voided as well, since `0934`. A credit note
  takes a sale back, and voiding the invoice it credits took the sale
  back a second time, leaving the note open to be paid out. Voiding
  such an invoice is refused, naming the note: void the note first, or
  leave the invoice credited, which already undoes it
- Cost of sales is in ringgit, as bought, since `0935`. A stock item's
  average cost is already ringgit, and a sale in another currency
  multiplied it by the sale's exchange rate again: a dollar sale at
  4.5 cost four and a half times what left the shelf
- A void puts the goods back, since `0936`. Voiding an invoice reversed
  its journal, putting the goods' cost back on the stock account, and
  left the goods off the shelf; a bundle's parts kept their cost in cost
  of sales as well. Each movement the document made is now undone at the
  cost it went out at, on the day of the reversal, a batch back to the
  batch it came from
- A void stops the revenue it was earning, since `0937`. Voiding an
  invoice whose revenue is earned month by month left its schedule
  running: what had been recognised stayed in revenue and the months
  to come went on releasing a void sale. The months to come are now
  cancelled and what was recognised is taken back
- A voided credit note gives back the months it cancelled, since
  `0938`. A credit note against revenue earned month by month cancels
  its share of the months to come; voiding the note left that
  standing. Each cancellation is now written down note by note and
  month by month, and a voided note gives back exactly its own share
- A credit note cancels the months of the line it credits, since
  `0939`. A note's share of the months to come was its share of the
  whole invoice, taken of what was left of each month: a second note
  took too little, and a note crediting goods cancelled the service
  beside them. Each line's months now go by that line's share, of the
  month as it was
- A sale paid for is still a sale, since `0940`. Sales and commission
  by salesperson counted an invoice only until it was paid; paid in
  part or in full, it left the report. Every state a document reaches
  the ledger in is counted now
- A credit note carries its invoice's salesperson, since `0941`. A
  return was credited to nobody, and the salesperson kept the
  commission on what was given back
- Money is set only against what is owed, since `0942`. Recording a
  receipt or payment could set it against a void invoice -- which
  went back to completed -- a draft, a sales order, a draft bill or
  a purchase order. Every writer is now refused that, on the
  allocation itself
- A document's journal is undone with the document, since `0943`.
  Reversing an invoice's, bill's, receipt's or payment's journal from
  the journal screen moved the ledger and left the document as it
  was. Those journals are refused there now, naming the document and
  how to undo it
- A contra, a deposit or a post-dated cheque is undone with itself,
  since `0944`: their journals are refused on the journal screen as
  well, each naming its own undo
- A hand journal does not touch the receivable or the payable, since
  `0945`. A manual or recurring journal to a control account moved
  the ledger with no document behind it, and the aged listing stopped
  adding up to it; use a credit or debit note instead
- Nor does a journal file or a bank statement line, since `0946`: the
  journal importer reports a row on a control account as a problem,
  a statement line is refused one (record the receipt or payment and
  match the line to it), and a bank rule may not name one
- A foreign-exchange revaluation is undone the next day, since `0947`.
  It stood until the next run took it back, and a receipt in between
  booked the same exchange difference again; a rerun now posts only the
  difference from its own day, and the aged listings carry the
  revaluation on that day, so they still add up to the control accounts
- And it restates what was owed on its day, since `0948`: what the aged
  listings say, rather than today's balances -- so a month closed late
  after the money came in is still restated, a credit note is a credit,
  and foreign cash not yet applied is restated too
- A document in the company's own currency is at a rate of one, since
  `0949`: posting multiplies by the rate whatever the currency, so a
  ringgit invoice of RM1,000 saved at 4.50 posted RM4,500; every table
  that posts at its own rate now refuses it, and the editor no longer
  lands a late dollar rate on a document switched back to ringgit
- ~~E-mail delivery of anything.~~ Built and deployed: documents send
  through Resend, overdue invoices are chased on a schedule, and every
  send is logged per document. What is left is not code — a provider
  account, two secrets and a DNS record. See `docs/email-setup.md`
- ~~Bank statement import and auto-matching.~~ Built, and the line was
  stale: `import_bank_transactions`, `suggest_bank_matches`,
  `match_bank_transaction` and a reconciliation screen have all been
  there, with a CSV parser that reads columns by header name and checks
  the balance chain so a clipped paste fails on the line after the hole
  rather than a month later. What was genuinely missing is **MT940** —
  the SWIFT format a corporate account gets and no amount of CSV parsing
  will read — and opening a file rather than pasting one. Both are in
  now; `parseStatement` works out which format arrived from the content,
  because the extension is `.csv`, `.txt`, `.sta` or `.940` depending on
  the bank and is missing entirely from a paste. And `0717` added the
  half that was genuinely absent: **posting a line that was never
  entered**. `suggest_bank_matches` can only offer documents that are
  ALREADY posted, so a statement imported into a ledger with nothing in
  it had no way forward at all — every line answered "record the
  receipt first" and no screen would record one.
  `post_bank_transaction` enters the line against one chosen account,
  with the sign of `amount` deciding which way round it goes, and
  unmatching REVERSES a journal that came from the line so an undo and
  a redo cannot double the figure
- Statutory submission files. The **EA form is built** — `0608` computes
  C.P.8A from this employer's posted payslips, by the year of the pay
  date, with what a previous employer paid reported separately and in no
  total; Payroll → EA forms produces one per employee and names what is
  missing before it does. CP39, KWSP's Form A and PERKESO's Lampiran 1
  are **not**, and are a different kind of problem: all three are
  fixed-width files uploaded to a portal, right or rejected, and the
  layouts are published by the bodies themselves in documents the build
  machine cannot reach. Writing one from memory produces a file that
  looks correct in a diff and is refused at the counter. What is needed
  is the layout specification for each, not more code
- The gazetted KWSP and PERKESO contribution tables. This is a **data**
  gap and not a code one: the schema has held band amounts since `0025`,
  the console can now read a table off a paste (see HRMS above), and
  nothing here will invent a contribution figure. Somebody has to paste
  the authority's own schedule and mark it verified
- ~~Biometric terminal integration: attendance records carry a terminal
  identifier, but nothing pushes punches in from a device yet.~~ Built,
  `0612`. A terminal registers under HR, gets a secret once (bcrypt on
  the way in, unreadable afterwards) and posts batches to the `punch`
  edge function. The point of the exercise is that **the punch carries
  its own time**: `clock_in` stamps `now()`, and a terminal that lost
  its network at 08:55 and reconnected at 17:30 would have every one of
  the morning's punches filed at half past five. Enrolment numbers are
  per terminal, because the front door's user 1 and the warehouse's are
  two different people. A reconnecting device's replay writes nothing,
  and out of order the earliest in and the latest out win
- Sign-in with anything other than a password. **Passkeys** have been
  built since `0579` — console switch, WebAuthn on the web, saving and
  revoking under Settings — and `0613` adds a **sign-in link by email**:
  Platform console → Site pages → "Offer a link by email", with
  `docs/magic-link.md` for what the Supabase dashboard needs first. Both
  ship OFF and for the same kind of reason: a button that fails silently
  is worse than no button. `0613` also adds **two-factor**: a TOTP
  authenticator under Settings → Your account, challenged at sign-in
  inside the vetting hold so the app never opens on a session that has
  not finished proving itself. Read `docs/two-factor.md` before relying
  on it — the database does not require `aal2` on anything, so it stops
  somebody with the password and not the phone and would not stop a
  client that never drew the dialog, and that page says what closing
  the gap would take. **OAuth** was the last of these, and the line
  that stood here said it "needs a provider's credentials in the
  dashboard" — which implied code waiting on a secret. Checked rather
  than re-read, like the three entries below: there was no OAuth code
  at all. Nothing called `signInWithOAuth`, named an `OAuthProvider` or
  drew a provider button, so the credentials would have had nothing to
  arrive at.

  `0645` writes it: **Continue with Google**, Platform console → Site
  pages, off by default like every other way in. Google alone, because
  that is the account a Malaysian business has; a second provider is a
  column, a switch and a button when somebody asks for one.

  Two walls rather than the usual one, and the console says both. The
  provider needs a client ID and secret in the Supabase dashboard, or
  the button lands on an error page — the same argument the magic link
  makes about SMTP. And **the button is drawn on the web only, however
  the switch is set**: `signInWithOAuth` returns through a `redirectTo`
  and neither platform registers a URL scheme — `AndroidManifest.xml`
  has none in its intent filters, `Info.plist` has no
  `CFBundleURLSchemes` — so on a phone a provider would have nowhere
  to send the visitor back to, and the button would be a way out of
  the app with no way back in. That is a platform file rather than a
  line of Dart, the same class of blocker as the two passkey
  association files, and `googleButtonShown` is the one place that
  changes when a scheme exists
- Migration from another accounting system. `docs/migrating-from-autocount.md`
  plans one from AutoCount Cloud and named what had to be built first —
  that **no table recorded where a row came from**, so no import could be
  re-run, reconciled or rolled back. `0610` built it: `import_source`,
  `import_ref`, `import_batch_id` and `imported_at` on all nineteen
  tables an import can write to, unique per company so a second run
  collides on exactly the rows it already wrote; staging tables that keep
  the raw payload a disputed figure is settled against; and a rollback
  that refuses rather than cascades. **The importer itself is still
  unbuilt** — no AutoCount client, no mapping, no reconciliation report —
  and those are stages two and three of that document, which now have
  somewhere to stand

### Built, but not reachable from the app

Worse than unbuilt, because the schema suggests otherwise.
`docs/gaps-against-autocount.md` has the detail.

**This list is empty.** All three entries are closed, and two of them
were not closed by building anything — they were closed by *checking*.
Multi-currency and price levels had both been built and the list never
caught up; the dimensions entry was half true, and `0639`/`0640` built
the other half.

The sentence that stood here said the list "was four items and is now
one". Both halves were wrong, and neither was checked: the section has
had three bullets in every commit it appears in, and by the time that
sentence was written all three were struck through. It is the exact
failure this section is about — a claim about the code, believed rather
than read — made in the paragraph introducing a list whose own rule is
that each entry says what was *verified*. It is worth leaving the
correction visible rather than quietly fixing the number.

Each entry below says what was verified rather than what was believed:

- ~~**Multi-currency.**~~ Stale on both counts, and checked rather than
  re-read: the document editor's header carries an
  `onCurrencyChanged: _changeCurrency`, so a foreign-currency document
  can be raised; and `revalue_foreign_balances` exists, reachable from
  Settings → "Post revaluation". `_changeCurrency` drops any typed rate
  when the currency moves, which is the part worth knowing — a rate
  typed for dollars is not a rate for euros, and carrying it across
  would be the same silent mis-statement as defaulting to 1
- ~~**Project and department dimensions.**~~ Both are written from the
  document header and read by the P&L's dimension filter. See
  `docs/departmental-accounting.md`.

  **Manual journals** now carry a department too, per line rather than
  per journal — the entry that moves a cost from Sales to Marketing
  touches both, and a header field could not say so. That needed no
  schema change at all: `gl_lines.department_code` has existed as long
  as the dimensions have and `app.create_gl_entry_internal` has always
  read `department_code` off each line's JSON. Nothing sent it. Which is
  why it is asserted in two places — `supabase/tests/pricing_and_dimensions.sql`
  and `app/test/journal_problem_test.dart` — because nothing in the
  database changed, so nothing in the database would notice if the app
  stopped sending it again.

  **Expenses now do too**, `0639`, at both levels — the header's for a
  whole claim and `expense_lines.department_code` for one line of a
  split, coalesced the line over the header exactly as `project_code`
  already was. `expenses.project_code` had existed since the dimensions
  did with nothing in the app setting it, so the expense editor gained
  both pickers in the same change.

  Two legs deliberately carry NEITHER dimension: reclaimed input tax
  and the payment out of the bank account. Neither is a departmental
  cost, and putting one on them would make every department's figures
  include the SST it reclaimed and the cash it spent on top of the
  expense that is the actual cost. Both are asserted separately, and the
  tax one matters most — it is a DEBIT, so a rule written as "only
  debits carry a department" passes the bank assertion and still
  double-counts
- ~~**Price levels.**~~ Stale, and wired end to end: `item_price()`
  (`0088`) resolves a named price, then a quantity break, then the
  level's percentage adjustment, then the list price; `Repo.itemPrice`
  calls it; the document editor passes it to the line editor as
  `priceFor` on sales documents where a contact is known; and the line
  editor applies the list price first and corrects it after, so a line
  is never briefly priced at nothing. `item_prices_dialog.dart` is where
  the prices and the levels themselves are maintained.

  Purchase documents deliberately get no `priceFor`: a price level is
  what we charge a customer, not what a supplier charges us
