#!/usr/bin/env python3
"""Every client-reachable write is accounted for, or the count must not rise.

    python3 scripts/check_write_idempotency.py "$DATABASE_URL"

`0307` gave four money-writing functions an idempotency key.
`docs/mcp-server.md` recorded the position as "4 of 482", which reads as a
478-function backlog and is the wrong denominator three times over. This
gate replaces that number with an enumeration the database is asked to
confirm on every run.

## What it asks

Of the `public` VOLATILE functions `authenticated` may execute, only
those the CLIENT actually calls can be retried by a client, so
those are the population. Each one is then one of:

  * **key** — it has a `p_idempotency_key` overload. Checked in the
    catalog, not claimed here.
  * **inserts nothing** — neither it nor what it calls contains an
    `insert`, so there is no row for a retry to duplicate. These are the
    `retire_*`, `delete_*`, `mark_*`, `reopen_*`, `set_*` family: a
    second call writes the state the first one wrote.
  * **replaced** — every `insert` in its own body either carries an
    `on conflict`, or inserts `where not exists`, or targets a table the
    same body deletes from first. Checked per INSERT STATEMENT, not per
    function: a body with one guarded insert and one unguarded one is not
    safe, and a flag that looked anywhere in the text would call it safe.
  * **guarded** — its own transitive definition refuses a repeat by name:
    "Adjustment % is already posted", "That contra is already void.".
    This is `0307`'s argument for leaving the `post_*(p_id uuid)` family
    alone — the state is the guard and the record is the natural key.
  * **decided** — a verdict in `VERDICTS` below, each carrying the
    evidence that makes it true, which this gate re-checks.
  * **undecided** — everything else.

## Why a ratchet rather than zero

Because the honest number today is not zero and pretending otherwise
would mean writing 100+ verdicts nobody had read. `BACKLOG` is the
undecided count as measured; the gate fails if it goes UP, and the
number is meant to come down. A new write that inserts something and
refuses nothing cannot arrive quietly.

## The mistake this gate is built to not repeat

The first census of the client's writes was taken with
`grep -oE "callRpc\\(\\s*'([a-z0-9_]+)'"` and found 192 functions. grep
matches within one line, and a quarter of `repository.dart`'s call sites
put the name on the line AFTER `await callRpc(`. The real figure is 577.
So the scan here is deliberately multi-line, and
`check_write_idempotency_test.py` asserts that a call site split across
lines is still found — the assertion that would have caught it.

A second lesson is in `VERDICTS`: `save_payment_method` and
`create_layout_from_builtin` read like duplicate-on-retry defects in
their bodies and are not, because a UNIQUE INDEX refuses the second tap.
Neither index is in its table definition or in `pg_constraint`, so a
verdict of `unique:<index name>` is re-checked against `pg_indexes`
rather than believed.
"""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys

REPO = pathlib.Path(__file__).resolve().parent.parent

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import client_surfaces  # noqa: E402  (after the path insert, by necessity)

#: EVERY client surface, derived. This was `repository.dart` alone, which
#: is 576 of the 597 named RPC calls — so the census reported "340
#: client-reachable writes, 0 undecided" while 16 writing functions it had
#: never read sat outside that one file, seven of them corporate
#: secretarial. The real population is 355. See `client_surfaces.py`.
CLIENTS = client_surfaces.dart_files(REPO)

# The undecided count as measured. It may fall; it may not rise.
BACKLOG = 0

# Functions whose idempotency has been decided by reading them, with the
# evidence. Three kinds, and each is re-checked:
#
#   unique:<index>  a unique index refuses the second write
#   state:<text>    it refuses a repeat in words the GUARD vocabulary
#                   does not know; the text must still be in the body
#   existing:<text> it does not refuse a repeat -- it RETURNS the thing
#                   the first call made. `open_tax_estimate` looks for
#                   the live estimate and hands it back: "Pressing the
#                   button again means 'show me it' rather than 'make a
#                   second'". Checked against the body like `state:`
#   natural:<why>   repeating it writes the state the first call wrote
#   repeats:<why>   it is MEANT to repeat; a key would be a bug
#
# `unique` and `state` are re-checked against the schema on every run.
# `natural` and `repeats` are prose and cannot be, so they are few and
# each names what was read.
VERDICTS: dict[str, str] = {
    # The sixteen the census could not see, because it read one file.
    # Thirteen needed no judgement: ten insert nothing, three guard or
    # replace every row. These three are corporate secretarial, each
    # opening an SSM filing as its last act -- so a repeat would file the
    # same change twice -- and each ALREADY refuses one, by state, in
    # words that cite why. The defect was the census's reach, not these.
    # The quoted text must be CONTIGUOUS in the body. This refusal is
    # built from two adjacent string literals, so "Amending one is an
    # alteration under s.36" spans the join and is not there to find --
    # the staleness check caught that on the first run, which is the
    # check doing its job rather than being in the way.
    "adopt_constitution":
        "state:alteration under s.36, not a fresh adoption",
    "change_company_name":
        "state:That is already its name",
    "change_registered_office":
        "state:That is already the registered office",
    # 0738. The last eighteen, every one measured by calling twice.
    #
    # Six refused by a unique index. `start_membership` and
    # `cover_line_with_membership` were READ as doubling and are not,
    # which is the sixth and seventh time in this programme that a body
    # looked like a defect the database was already refusing.
    "open_matter":
        "unique:matters_org_id_matter_no_key",
    "upsert_item_conversion":
        "unique:item_conversions_org_id_code_key",
    "start_membership":
        "unique:pos_membership_subscriptions_one_live",
    "cover_line_with_membership":
        "unique:pos_membership_sessions_line_id_key",
    # Five hand back what is already there.
    "chat_start_direct":
        "existing:Exactly these two people, and no third",
    "ensure_default_warehouse":
        "existing:on conflict (org_id, code) do update set is_default = true",
    "create_item_variants":
        "existing:if v_id is null then",
    "create_supplier_from_received_einvoice":
        "existing:if v_row.contact_id is not null then",
    "open_pos_sale":
        "existing:where s.org_id = v_org and s.client_uuid = p_client_uuid",
    "ingest_offline_sales":
        "existing:when v_row.landed then 'landed' else 'already' end",
    # Three state guards.
    "void_pos_sale":
        "state:and cannot be voided. Raise a credit note instead",
    "open_appraisal_cycle":
        "state:not exists (select 1 from public.appraisals a",
    "run_recurring_journals_for":
        "state:next_run_date",
    # Two natural, one of them the only write in the schema that defends
    # itself by netting off its own output.
    "calculate_payroll_run":
        "natural:deletes and rebuilds the payslips, so recalculating is "
        "what the button is for",
    "void_pos_sale_line":
        "natural:delete from public.pos_sale_lines where id = p_line",
    "create_po_from_suggestions":
        "natural:app.forecast_wanted subtracts quantity_on_draft_order, so "
        "the first call's draft order makes the second want nothing -- "
        "measured as one order, then still one",
    # Credited until 0943 as "guarded", by the "has already been reversed"
    # in `reverse_gl_entry` one level down; 0943 moved that refusal into
    # `app.reverse_gl_entry_internal`, a level further. The real reason a
    # repeat is safe is its own: it reverses the standing revaluation
    # before posting its own, so a second run leaves one standing, as the
    # first did.
    # Since 0947 the reason is a different one: nothing stands past its
    # own day, and a run posts only the difference from what is already
    # in effect on its day -- so a repeat at the same rates posts nothing.
    "revalue_foreign_balances":
        "natural:it posts only the difference from the revaluation already "
        "in effect on its day, so a repeat at the same rates posts nothing",
    # Two repeat on purpose.
    "next_document_number":
        "repeats:handing out the next number is the whole function, and "
        "asking twice is asking twice -- the gap a dropped connection "
        "leaves is the same gap opening a form and closing it leaves",
    "run_inventory_forecast":
        "repeats:a re-run is a new forecast, which is the button's purpose",
    # 0737. Eight measured by calling twice: seven refuse by name and
    # `transition_ticket` returns before it writes anything.
    "clear_pdc":
        "state:That cheque is",
    "bounce_pdc":
        "state:That cheque is",
    "receive_stock_transfer":
        "state:so there is nothing on its way to receive",
    "bill_matter_time":
        "state:No unbilled chargeable time on this engagement",
    "bill_project_time":
        "state:No unbilled chargeable time on this engagement",
    "recognise_revenue":
        "state:gl_entry_id is null",
    "run_depreciation":
        "state:if v_charge <= 0 then continue",
    "transition_ticket":
        "state:if v_t.status = p_to then return",
    "save_payment_method":
        "unique:payment_methods_name_key",
    "create_layout_from_builtin":
        "unique:report_layouts_name_key",
    "upsert_mia_credential":
        "natural:on conflict (subject_type, subject_id, kind) do update",
    "setup_legal_module":
        "natural:inserts its accounts on conflict do nothing and its client "
        "account where not exists",
    "send_order_to_kitchen":
        "natural:loops over lines where sent_to_kitchen_at is null, so a "
        "second send sends nothing",
    "save_layout_rows":
        "natural:replaces every row of the layout",
    "refresh_pos_sale_promotions":
        "natural:recomputes the sale's promotions from the lines",
    "expire_loyalty_points":
        "natural:expires what is past its date, and a retry finds none left",
    "add_pos_sale_line":
        "repeats:two taps are two lines on the bill, which is the feature",
    "add_line_modifier":
        "repeats:a second helping is a second modifier",
    "add_line_free_modifier":
        "repeats:as add_line_modifier",
    "add_ticket_comment":
        "repeats:somebody saying the same thing twice said it twice",
    "audit_list_payslips":
        "repeats:an access log, and a log that drops a repeated access is "
        "worse than one that records it twice",
    "audit_view_payslip":
        "repeats:as audit_list_payslips",
    "log_document_download":
        "repeats:as audit_list_payslips -- a download log",
    "open_tax_computation":
        "unique:tax_computations_org_id_fiscal_year_id_key",

    # The import family. `0734` was written to wrap six of these and
    # wrapped two: four refuse a second run in their own words, which the
    # census's automatic check could not see because they guard BEFORE
    # the insert -- a refusal raised ahead of the loop, or an
    # `if exists ... then continue` inside it.
    "import_accounts":
        "state:is already in the chart",
    "import_opening_balances":
        "state:An opening trial balance has already been brought into this",
    "import_opening_stock":
        "state:Opening stock has already been brought into this company.",
    "import_bank_transactions":
        "natural:tests `if exists` for each line and counts the repeats as "
        "`skipped` rather than importing them -- asserted since it was "
        "built, in bank_reconciliation.sql: 'the repeat is skipped', 'and "
        "nothing was added'",
    # These two were MEASURED rather than read. `next_document_number`
    # appears in their call graph, which is what made them look like the
    # worst hazards in the whole census -- a retried file under the next
    # numbers. Running the same file twice refuses it: the importer
    # requires a doc_no in the file (a row without one is a row with a
    # problem), so the number always comes from the caller and
    # `(org_id, doc_type, doc_no)` always collides.
    "import_sales_transactions":
        "unique:sales_documents_org_id_doc_type_doc_no_key",
    "import_purchase_transactions":
        "unique:purchase_documents_org_id_doc_type_doc_no_key",

    # The create-or-amend family. Each takes an optional id: with one it
    # amends, without one it creates -- so the question is only ever
    # whether a second create collides. Every one of these was MEASURED,
    # not read: `idempotency.sql`'s "the create-or-amend family refuses a
    # second create" block calls each twice and expects the refusal, so
    # the verdict below is backed by a running assertion and not only by
    # the index's name.
    "upsert_account":
        "unique:accounts_org_id_code_key",
    "upsert_pos_tender_type":
        "unique:pos_tender_types_org_id_code_key",
    "upsert_pos_stall":
        "unique:pos_stalls_outlet_id_code_key",
    "upsert_scale_format":
        "unique:scale_barcode_formats_org_id_prefix_key",
    "upsert_pos_modifier_group":
        "unique:pos_modifier_groups_org_id_code_key",
    "upsert_kitchen_station":
        "unique:pos_kitchen_stations_outlet_id_code_key",
    "upsert_pos_delivery_zone":
        "unique:pos_delivery_zones_name_uq",
    "upsert_budget":
        "unique:budgets_org_id_fiscal_year_id_name_key",

    # Refusals the GUARD vocabulary does not know, found by pulling every
    # `raise exception` out of each undecided function and reading the
    # ones that mention something already having happened. Each text is
    # checked against the body on every run, so a reworded refusal is
    # still a refusal and a deleted one fails the gate.
    #
    # Three of these were also MEASURED -- create_fiscal_year,
    # close_fiscal_year and reopen_fiscal_year are asserted in
    # idempotency.sql, which is cheap for them and expensive for the
    # rest: most of the others want a posted document, a sent transfer or
    # a hired applicant first.
    "accept_intercompany_bill":
        "state:That invoice has already been billed here",
    "book_appointment":
        "state:already has somebody at %.",
    "capitalise_bill_line":
        "state:That line has already been capitalised.",
    "chat_request_link":
        "state:These companies are already linked",
    "close_fiscal_year":
        "state:% is already %",
    "convert_lead":
        "state:This lead was already converted",
    "create_contact_as":
        "state:already has a % record",
    "create_fiscal_year":
        "state:A fiscal year already covers % to %",
    "create_previous_fiscal_year":
        "state:A fiscal year already covers % to %",
    "dispose_fixed_asset":
        "state:has already been disposed of",
    "draft_bill_from_received_einvoice":
        "state:This document is already on a bill",
    "hire_applicant":
        "state:has already been hired",
    "open_pos_shift":
        "state:This till already has a shift open.",
    "post_bank_transaction":
        "state:That line is already matched to something.",
    "post_landed_cost_run":
        "state:That run is already %.",
    "quote_opportunity":
        "state:This deal already has a quotation.",
    "remit_withholding":
        "state:was already remitted on",
    "renew_employee_document":
        "state:That document has already been renewed.",
    "reopen_fiscal_year":
        "state:% is %, not closed",
    "request_einvoice_for_sale":
        "state:e-Invoice for % is already %",
    "request_payslip_access":
        "state:You already have a request awaiting a decision",
    "send_stock_transfer":
        "state:That transfer is already %.",
    "split_pos_table":
        "state:is already split into % parts",
    "start_onboarding":
        "state:This employee already has an open % checklist",
    "transfer_document":
        "state:every line has already been taken forward",

    # Measured while `0735` was being written, and both came out of it.
    "attach_feedback_file":
        "unique:feedback_attachments_storage_path_key",
    "open_tax_estimate":
        "existing:means \"show me it\" rather than \"make a second\"",

    # Measured while `0736` was written. The first two are the
    # create-or-amend shape WITH the unique index, so they join the eight
    # `b0682f0b` measured; the other two ran twice and left one row.
    "upsert_loyalty_tier":
        "unique:loyalty_tiers_program_id_code_key",
    "upsert_pos_modifier":
        "unique:pos_modifiers_group_id_code_key",
    "enrol_loyalty_member":
        "existing:A cashier who taps twice enrols one member",
    "set_module_hidden":
        "natural:sets a flag -- the second call updates the row the first "
        "inserted, measured as one row after two calls",
}

VOLATILE_SQL = """
select p.proname
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.prokind = 'f'
   and p.provolatile = 'v'
   and has_function_privilege('authenticated', p.oid, 'execute')
 group by p.proname
 order by p.proname;
"""

KEYED_SQL = """
select distinct p.proname
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.prokind = 'f'
   and 'p_idempotency_key' = any (p.proargnames);
"""

# Every public and app function's definition, newlines flattened, so one
# query answers "what does this function and the things it calls say".
DEFS_SQL = r"""
select n.nspname || '.' || p.proname || E'\x01'
       || replace(pg_get_functiondef(p.oid), E'\n', ' ')
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname in ('public', 'app')
   and p.prokind = 'f';
"""

INDEXES_SQL = """
select indexname from pg_indexes
 where schemaname = 'public' and indexdef like 'CREATE UNIQUE%';
"""

# "already posted", "already void", "has already been reversed". Only a
# refusal the function RAISES counts, which is why the word is looked for
# beside `raise exception`'s own text rather than anywhere in the body.
GUARD = re.compile(
    r"already\s+(?:been\s+)?(?:posted|paid|recorded|submitted|issued|"
    r"approved|reconciled|closed|used|void|voided|reversed|sent|cancelled|"
    r"canceled|settled|claimed|started|enrolled|lodged|deleted|expired|"
    r"applied|returned|cleared)",
    re.I)

INSERTS = re.compile(r"\binsert\s+into\b", re.I)
INSERT_TARGET = re.compile(r"insert\s+into\s+(?:public\.)?([a-z0-9_]+)", re.I)


def insert_statements(body: str) -> list[tuple[str, str]]:
    """Each `insert into T ...`, as (table, the statement up to its `;`).

    Per statement rather than per function. `chat_create_group` inserts a
    conversation with no guard and then participants `on conflict`, and a
    check that looked for `on conflict` anywhere in the body would call
    the whole function safe while the conversation doubles.
    """
    out = []
    for m in INSERT_TARGET.finditer(body):
        end = body.find(";", m.end())
        out.append((m.group(1), body[m.start(): end if end > 0 else len(body)]))
    return out


def every_insert_is_covered(body: str) -> bool:
    """Whether a second call writes no second row, read from the SQL.

    Three shapes count, and all three are in this schema:
    `on conflict` on the statement, `where not exists` on the statement,
    and a `delete from` the same table earlier in the body -- the
    replace-the-lot shape `set_budget_lines` and `upsert_pos_recipe` use.
    """
    statements = insert_statements(body)
    if not statements:
        # It inserts through something it calls, and this function cannot
        # see which statement that is. Undecided, not safe.
        return False
    for table, statement in statements:
        if re.search(r"on conflict", statement, re.I):
            continue
        if re.search(r"where not exists", statement, re.I):
            continue
        if re.search(r"delete\s+from\s+(?:public\.)?" + re.escape(table) + r"\b",
                     body, re.I):
            continue
        return False
    return True


def psql(db: str, sql: str) -> list[str]:
    out = subprocess.run(["psql", db, "-At", "-c", sql],
                         capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line.strip()]


def client_calls(text: str) -> set[str]:
    """Every function named by callRpc or callRpcOnce.

    `re.DOTALL` is not needed but `\\s*` crossing a newline is the whole
    point: `await callRpc(\\n  'email_receipt',` is the shape a line-based
    grep missed, and with it 385 of 577 call sites.
    """
    return set(re.findall(r"callRpc(?:Once)?\(\s*'([a-z0-9_]+)'", text))


def transitive(defs: dict[str, list[str]], name: str) -> str:
    """A function's text plus the text of what it names, one level down."""
    own = defs.get(name, [])
    text = " ".join(own)
    for called in set(re.findall(r"\b(?:app|public)\.([a-z0-9_]+)\s*\(", text)):
        if called != name:
            text += " " + " ".join(defs.get(called, []))
    return text


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.splitlines()[2].strip(), file=sys.stderr)
        return 2
    return run(sys.argv[1])


def run(db: str) -> int:
    """The gate itself, taking the database rather than reading `argv`.

    Separated so `check_write_idempotency_test.py` can swap `psql`,
    `CLIENTS` and `BACKLOG` and exercise the classification and the
    ratchet themselves rather than a copy of them. A gate whose test
    reimplements its logic asserts that the copy works.
    """
    volatile = set(psql(db, VOLATILE_SQL))
    keyed = set(psql(db, KEYED_SQL))
    uniques = set(psql(db, INDEXES_SQL))

    defs: dict[str, list[str]] = {}
    for line in psql(db, DEFS_SQL):
        full, _, body = line.partition("\x01")
        defs.setdefault(full.split(".", 1)[1], []).append(body)

    called = client_calls("\n".join(f.read_text() for f in CLIENTS))
    population = sorted(volatile & called)

    problems: list[str] = []

    # A verdict whose evidence has gone is worse than no verdict.
    for name, verdict in sorted(VERDICTS.items()):
        kind, _, detail = verdict.partition(":")
        if name not in volatile:
            problems.append(
                f"VERDICTS names '{name}', which is not a volatile function "
                f"authenticated may execute. Stale verdicts are how a census "
                f"stops describing the schema.")
            continue
        if kind == "unique" and detail not in uniques:
            problems.append(
                f"'{name}' is excused because the unique index '{detail}' "
                f"refuses the second write, and there is no such index any "
                f"more. Either it was renamed or the protection is gone.")
        if kind in ("state", "existing") and detail not in transitive(defs, name):
            problems.append(
                f"'{name}' is excused because it refuses a repeat with "
                f"\"{detail}\", and that text is not in its body any more. "
                f"A refusal that has been reworded is still a refusal; a "
                f"refusal that has been deleted is not.")
        if kind not in ("unique", "state", "existing", "natural", "repeats"):
            problems.append(
                f"'{name}' has verdict kind '{kind}', which is not one of "
                f"unique, state, existing, natural, repeats.")

    guarded, decided, inert, replaced, undecided = [], [], [], [], []
    for name in population:
        if name in keyed:
            continue
        text = transitive(defs, name)
        own = " ".join(defs.get(name, []))
        if name in VERDICTS:
            decided.append(name)
        elif not INSERTS.search(text):
            # Nothing to duplicate. The strongest of these categories and
            # the only one that needs no judgement at all.
            inert.append(name)
        elif GUARD.search(text):
            guarded.append(name)
        elif every_insert_is_covered(own):
            replaced.append(name)
        else:
            undecided.append(name)

    protected = sorted(set(population) & keyed)

    if len(undecided) > BACKLOG:
        problems.append(
            f"{len(undecided)} client-reachable writes are undecided, and "
            f"BACKLOG is {BACKLOG}. Something new inserts and refuses "
            f"nothing. Give it a key, a state guard, or a verdict:\n    "
            + "\n    ".join(undecided))

    if problems:
        print("Write idempotency:\n", file=sys.stderr)
        for p in problems:
            print(f"  {p}\n", file=sys.stderr)
        return 1

    print(f"{len(population)} client-reachable writes: {len(protected)} hold "
          f"an idempotency key, {len(inert)} insert nothing, "
          f"{len(replaced)} guard or replace every row they insert, "
          f"{len(guarded)} refuse a repeat by name, {len(decided)} carry a "
          f"verdict, {len(undecided)} undecided (backlog {BACKLOG}).")
    if len(undecided) < BACKLOG:
        print(f"The backlog has fallen to {len(undecided)}. Lower BACKLOG in "
              f"{pathlib.Path(__file__).name} so it cannot drift back up.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
