import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/error_text.dart';
import '../../core/format.dart';
import '../../data/models.dart';
import '../../core/picker_options.dart';
import '../../core/providers.dart';
import '../../core/searchable_picker.dart';
import '../../core/theme.dart';
import '../../core/widgets.dart';
import 'book_balance.dart';
import 'new_bank_account_dialog.dart';
import 'reconciliation_history_dialog.dart';
import '../contacts/new_contact_dialog.dart';
import '../shared/receipt_capture.dart';
import '../shared/scan_intake.dart';
import '../shared/scan_runner.dart';
import '../smartscan/scan_destination.dart';
import 'statement_import.dart';
import 'transfer_dialog.dart';
import 'transfers_history_dialog.dart';

/// Reconciling a bank account against its statement.
///
/// The question is not whether the two balances agree — they never do.
/// It is whether every difference is accounted for: book balance, less
/// what the bank has not seen yet, should equal the statement. What is
/// left over is the number that matters, and it is the one shown
/// largest.
class ReconciliationScreen extends ConsumerStatefulWidget {
  const ReconciliationScreen({
    super.key,
    this.openAccountId,
    this.openImport = false,
  });

  /// Which account to open on, where the caller knows. `0710`-era.
  ///
  /// The Bank statements screen sends it: somebody who pressed Upload
  /// beside Maybank means Maybank, and landing on whichever account
  /// sorts first is a statement imported into the wrong one.
  final String? openAccountId;

  /// Open the import straight away.
  ///
  /// So "Upload a statement" is one press rather than a press, a
  /// screen, and an unlabelled icon. The import itself stays here --
  /// the parse, the balance chain, the duplicate skip and the closing
  /// balance are all on this screen and a second copy of them would be
  /// a second set of answers to drift.
  final bool openImport;

  @override
  ConsumerState<ReconciliationScreen> createState() =>
      _ReconciliationScreenState();
}

class _ReconciliationScreenState extends ConsumerState<ReconciliationScreen> {
  final _statementBalance = TextEditingController(text: '0');

  String? _bankAccountId;
  late DateTime _asAt =
      DateTime(DateTime.now().year, DateTime.now().month, 0);

  Map<String, dynamic>? _status;
  List<Map<String, dynamic>> _lines = const [];
  bool _loading = false;

  @override
  void dispose() {
    _statementBalance.dispose();
    super.dispose();
  }

  double get _balance => double.tryParse(_statementBalance.text.trim()) ?? 0;

  Future<void> _refresh() async {
    final id = _bankAccountId;
    if (id == null) return;
    setState(() => _loading = true);
    try {
      final repo = ref.read(repoProvider)!;
      final status = await repo.bankReconciliationStatus(
        bankAccountId: id,
        asAt: _asAt,
        statementBalance: _balance,
      );
      final lines = await repo.bankStatementLines(id, onlyOpen: true);
      if (!mounted) return;
      setState(() {
        _status = status;
        _lines = lines;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(errorText(e))));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final banks = ref.watch(bankAccountsProvider).value ?? const [];
    final canPost = ref.watch(canPostProvider);

    // `0859`. The statement and every reconciliation are the ledger's,
    // and the database gives neither to a role that does not read it --
    // an empty statement here would read as a bank account nothing has
    // happened on. So such a role is told why, and nothing is asked.
    if (!ref.watch(canReadLedgerProvider)) {
      return Scaffold(
        appBar: AppBar(title: const Text('Bank reconciliation')),
        body: const EmptyState(
          key: ValueKey('reconciliation-withheld'),
          icon: Icons.lock_outline,
          title: 'Not part of your role',
          message:
              "Reconciling reads the bank's statement against the ledger, "
              'and your role in this company reads neither.',
        ),
      );
    }

    // Seed the account once the list arrives, so the screen is useful
    // without a first click.
    if (_bankAccountId == null && banks.isNotEmpty) {
      // The one the caller asked for, where it is still a real account
      // of this company's. A stale id in a link opens the first one
      // rather than an empty screen.
      final asked = widget.openAccountId;
      _bankAccountId = banks.any((b) => b['id'] == asked)
          ? asked
          : banks.first['id'] as String;
      // Once, and only because `_bankAccountId` was just set: this
      // whole block is inside `build`, which runs again on every
      // rebuild, and the condition above is the only thing stopping
      // the import dialog from reopening behind itself.
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _refresh();
        if (!mounted || !widget.openImport) return;
        await _import();
      });
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Bank reconciliation'),
        actions: [
          // A transfer between the company's own accounts belongs here:
          // both ends of it turn up on a statement, and this is the
          // screen where somebody is looking at one.
          if (canPost)
            IconButton(
              tooltip: 'Transfer between accounts',
              icon: const Icon(Icons.swap_horiz),
              onPressed: () async {
                final done = await showTransferDialog(context);
                if (done == true) _refresh();
              },
            ),
          // The register of them, which was written and never read: a
          // transfer, once made, left the app entirely.
          IconButton(
            key: const ValueKey('transfers-history'),
            tooltip: 'Transfers made',
            icon: const Icon(Icons.receipt_long_outlined),
            onPressed: () async {
              if (await showTransfersHistory(context)) await _refresh();
            },
          ),
          if (canPost)
            IconButton(
              tooltip: 'Import statement',
              icon: const Icon(Icons.upload_file_outlined),
              onPressed: _bankAccountId == null ? null : _import,
            ),
          // The register, which until 0157 was written and never read.
          if (ref.watch(canReadLedgerProvider))
            IconButton(
              key: const ValueKey('reconciliation-history'),
              tooltip: 'Reconciliation history',
              icon: const Icon(Icons.history),
              onPressed: _bankAccountId == null
                  ? null
                  : () async {
                      final changed = await showReconciliationHistory(
                        context,
                        bankAccountId: _bankAccountId!,
                      );
                      if (changed == true) await _refresh();
                    },
            ),
          // What the account itself says it holds, and the way to
          // rebuild it. `current_balance` is a running total kept by
          // twenty-three statements across the migrations, and
          // `resync_bank_balance` — asserted since 0175 and called by
          // nothing — is what puts it back in step with the ledger.
          IconButton(
            key: const ValueKey('book-balance'),
            tooltip: 'Book balance',
            icon: const Icon(Icons.account_balance_outlined),
            onPressed: _bankAccountId == null
                ? null
                : () async {
                    final account = banks.firstWhere(
                      (b) => b['id'] == _bankAccountId,
                      orElse: () => const <String, dynamic>{},
                    );
                    if (account.isEmpty) return;
                    if (await showBookBalance(context, account: account)) {
                      await _refresh();
                    }
                  },
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _refresh,
          ),
        ],
      ),
      body: banks.isEmpty
          ? const EmptyState(
              icon: Icons.account_balance_outlined,
              title: 'No bank accounts',
              message: 'Add a bank account in Settings before reconciling.',
            )
          : SingleChildScrollView(
              child: PageBody(
                maxWidth: 900,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _Controls(
                      banks: banks,
                      bankAccountId: _bankAccountId,
                      asAt: _asAt,
                      balance: _statementBalance,
                      onBank: (v) {
                        setState(() => _bankAccountId = v);
                        _refresh();
                      },
                      onDate: (d) {
                        setState(() => _asAt = d);
                        _refresh();
                      },
                      onBalance: _refresh,
                    ),
                    const SizedBox(height: 16),
                    if (_loading) const LinearProgressIndicator(),
                    if (_status != null) ...[
                      _StatusCard(status: _status!),
                      const SizedBox(height: 16),
                      if (canPost)
                        Align(
                          alignment: Alignment.centerRight,
                          child: FilledButton.icon(
                            onPressed: _complete,
                            icon: const Icon(Icons.check, size: 18),
                            label: const Text('Complete reconciliation'),
                          ),
                        ),
                      const SizedBox(height: 16),
                    ],
                    _LinesCard(
                      lines: _lines,
                      canPost: canPost,
                      onMatch: _match,
                      onPost: _post,
                      onUnmatch: _unmatch,
                    ),
                    const SizedBox(height: 40),
                  ],
                ),
              ),
            ),
    );
  }

  Future<void> _import() async {
    // A parse rather than the raw text, since `0683`: the dialog now
    // has three sources — a paste, a file, and a photograph — and only
    // the first two are text. Handing back what was READ lets all
    // three arrive the same way, and drops a second parse of the same
    // paste on the way out.
    final parsed = await showDialog<StatementParse>(
      context: context,
      builder: (_) => _PasteDialog(
        // `.valueOrNull`, not `.value`: `AsyncError.value` THROWS, so
        // the `??` beside it never runs and an errored provider would
        // take the Import button down with it. `check_async_value.py`
        // caught this one.
        intoAccountNumber:
            (ref.read(bankAccountsProvider).valueOrNull ?? const [])
            .cast<Map<String, dynamic>>()
            .where((b) => b['id'] == _bankAccountId)
            .map((b) => b['account_number']?.toString())
            .firstOrNull,
      ),
    );
    if (parsed == null || !mounted) return;

    if (parsed.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(parsed.problems.join(' ')),
      ));
      return;
    }

    final result = await ref.read(repoProvider)!.importBankTransactions(
          _bankAccountId!,
          [for (final r in parsed.rows) r.toJson()],
        );

    if (!mounted) return;
    // Skipped lines and unreadable lines are both reported. A statement
    // that half-imports quietly reconciles to the wrong number.
    // LINES, not spans. `balance_checks` counts the runs the arithmetic
    // closed, and since 0713 a run can be a whole page: Hong Leong
    // prints a balance on 21 lines of a 95-line statement, so reporting
    // spans would tell somebody 20 about a statement whose own
    // arithmetic proved all 95. `lines_proved` is what was proved.
    final proved = (result['lines_proved'] as num? ?? 0).toInt();
    final imported = (result['imported'] as num? ?? 0).toInt();
    final parts = <String>[
      '$imported imported',
      if ((result['skipped'] as num? ?? 0) > 0)
        '${result['skipped']} already there',
      // Worth saying out loud. It is the difference between a paste
      // that looks right and one the statement's own arithmetic agrees
      // with, and somebody who pastes a balance column deserves to know
      // the check happened rather than to assume it.
      if (proved > 0) 'balance follows across $proved of $imported lines',
      // `unreadable`, not `problems.length`. One message can cover
      // fifty-five undated lines and a footing failure covers none.
      if (parsed.unreadable > 0) '${parsed.unreadable} could not be read',
    ];

    // The figure the difference gets measured against, taken from the
    // bank instead of typed. `bank_reconciliation_status` subtracts the
    // statement balance from the books, so a slip in it is a difference
    // that is not there — and the search for it goes through the lines,
    // which are fine.
    final closing = (result['closing_balance'] as num?)?.toDouble();
    final closingDate = result['closing_date'] as String?;
    if (closing != null) {
      _statementBalance.text = closing.toStringAsFixed(2);
      final on = DateTime.tryParse(closingDate ?? '');
      if (on != null) _asAt = on;
      parts.add('closing ${Fmt.money(closing)}'
          '${on == null ? '' : ' at ${Fmt.date(on)}'}');
    }

    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(parts.join(' · '))));
    await _refresh();
  }

  Future<void> _match(Map<String, dynamic> line) async {
    final repo = ref.read(repoProvider)!;
    final suggestions = await repo.suggestBankMatches(line['id'] as String);
    if (!mounted) return;

    if (suggestions.isEmpty) {
      // It used to end here, which on a ledger with nothing in it is
      // where every line ended: "record the receipt first", twenty-four
      // times, with nothing on the screen that could record one.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('Nothing already posted matches that amount '
            'and date.'),
        action: SnackBarAction(
          label: 'Post it',
          onPressed: () => _post(line),
        ),
      ));
      return;
    }

    final chosen = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _SuggestionDialog(line: line, suggestions: suggestions),
    );
    if (chosen == null || !mounted) return;

    final ok = await runWithFeedback(
      context,
      action: () => repo.matchBankTransaction(
        transactionId: line['id'] as String,
        sourceTable: chosen['source_table'] as String,
        sourceId: chosen['source_id'] as String,
      ),
      successMessage: 'Matched',
    );
    if (ok) await _refresh();
  }

  /// Enters a statement line into the ledger against one account.
  Future<void> _post(Map<String, dynamic> line) async {
    final List<Account> accounts;
    final List<Matter> matters;
    List<Contact> contacts;
    try {
      accounts = await ref.read(accountsProvider.future);
      // AWAITED, not read. `ref.read(provider).valueOrNull` on a future
      // nothing has watched is a loading state, so it answers null every
      // time and the picker would never appear — on a law firm's screen
      // as much as anybody's. The accounts above are fetched the same
      // way for the same reason.
      //
      // Open matters only, for the reason `matter_closing.dart` exists:
      // a closed file is not something new money should be put on. Empty
      // on every company that is not a law firm, which is what keeps the
      // picker off their dialog without anything having to ask whether
      // the module is switched on. `0723`.
      matters =
          await ref.read(mattersProvider((status: 'open', search: '')).future);
    } catch (e) {
      // The chart has to arrive before anything can be chosen from it,
      // and a button that throws into the void looks like a button that
      // does nothing.
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(errorText(e))));
      return;
    }

    // Separately, and swallowed on purpose. Everybody, not the
    // suppliers alone: a statement line is money out OR money in and
    // one dialog serves both, so filtering to suppliers would hide
    // every customer who has just paid.
    //
    // NOT in the try above, because the counterparty is the one thing
    // on this dialog that is optional. A company with no contacts, or
    // a contacts query that fails, must still be able to post a bank
    // charge to an account — refusing to open the dialog over a picker
    // nobody has to use would take away the whole feature to protect a
    // nicety.
    try {
      contacts = await ref
          .read(contactsProvider((type: 'all', search: '')).future);
    } catch (_) {
      contacts = const [];
    }
    if (!mounted) return;

    // The chart-of-accounts id of the bank being reconciled. Needed
    // twice below: to name the other leg of the journal, and to keep
    // that account out of the picker.
    //
    // `_bankAccountId` where the line does not carry its own, which is
    // every payload an older server sends. The two are the same account
    // in any case — this screen only ever lists the lines belonging to
    // the account it is reconciling — and preferring the line's own is
    // the narrower claim of the two.
    final ofThisLine = line['bank_account_id']?.toString() ?? _bankAccountId;
    final bankLedgerAccountId =
        (ref.read(bankAccountsProvider).valueOrNull ?? const [])
            .cast<Map<String, dynamic>>()
            .where((b) => b['id'] == ofThisLine)
            .map((b) => b['account_id']?.toString())
            .firstOrNull;

    final chosen = await showDialog<_PostChoice>(
      context: context,
      builder: (_) => _PostLineDialog(
        line: line,
        accounts: accounts,
        matters: matters,
        contacts: contacts,
        bankLedgerAccountId: bankLedgerAccountId,
      ),
    );
    if (chosen == null || !mounted) return;

    final ok = await runWithFeedback(
      context,
      doing: 'posting a statement line',
      action: () => ref.read(repoProvider)!.postBankTransaction(
            transactionId: line['id'] as String,
            accountId: chosen.accountId,
            description: chosen.description,
            contactId: chosen.contactId,
            matterId: chosen.matterId,
          ),
      successMessage: 'Posted',
    );
    if (ok) await _refresh();
  }

  Future<void> _unmatch(Map<String, dynamic> line) async {
    final ok = await runWithFeedback(
      context,
      action: () =>
          ref.read(repoProvider)!.unmatchBankTransaction(line['id'] as String),
      successMessage: 'Unmatched',
    );
    if (ok) await _refresh();
  }

  Future<void> _complete() async {
    final ok = await confirm(
      context,
      title: 'Complete the reconciliation?',
      message: 'The matched lines are locked to this reconciliation and '
          'cannot be unpicked afterwards.',
      confirmLabel: 'Complete',
    );
    if (!ok || !mounted) return;

    final done = await runWithFeedback(
      context,
      action: () => ref.read(repoProvider)!.completeBankReconciliation(
            bankAccountId: _bankAccountId!,
            statementDate: _asAt,
            statementBalance: _balance,
          ),
      successMessage: 'Reconciled to ${Fmt.date(_asAt)}',
    );
    if (done) await _refresh();
  }
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.banks,
    required this.bankAccountId,
    required this.asAt,
    required this.balance,
    required this.onBank,
    required this.onDate,
    required this.onBalance,
  });

  final List<Map<String, dynamic>> banks;
  final String? bankAccountId;
  final DateTime asAt;
  final TextEditingController balance;
  final ValueChanged<String> onBank;
  final ValueChanged<DateTime> onDate;
  final VoidCallback onBalance;

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 700;

    final fields = <Widget>[
      SearchablePicker<String>(
        options: bankPickerOptions(banks),
        createLabel: 'Add bank account',
        // 0529 made this list writable for the first
        // time. Until then a company that opened a
        // second account had nowhere in the product to
        // say so.
        onCreate: (typed) =>
            createBankAccountFromPicker(context, typed: typed),
        value: bankAccountId,
        label: 'Account',
        onChanged: (v) => v == null ? null : onBank(v),
      ),
      InkWell(
        onTap: () async {
          final picked = await showDatePicker(
            context: context,
            initialDate: asAt,
            firstDate: DateTime(2000),
            lastDate: DateTime(2100),
          );
          if (picked != null) onDate(picked);
        },
        child: InputDecorator(
          decoration: const InputDecoration(
            labelText: 'Statement date',
            suffixIcon: Icon(Icons.calendar_today, size: 18),
          ),
          child: Text(Fmt.date(asAt)),
        ),
      ),
      TextField(
        controller: balance,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onSubmitted: (_) => onBalance(),
        onEditingComplete: onBalance,
        decoration: const InputDecoration(
          labelText: 'Closing balance on the statement',
          prefixText: 'RM ',
        ),
      ),
    ];

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: narrow
            ? Column(
                children: [
                  for (final f in fields)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: f,
                    ),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 2, child: fields[0]),
                  const SizedBox(width: 14),
                  Expanded(child: fields[1]),
                  const SizedBox(width: 14),
                  Expanded(flex: 2, child: fields[2]),
                ],
              ),
      ),
    );
  }
}

/// Why a reconciliation does not balance, in the words that fit it.
///
/// ## The sentence this replaces, and what was wrong with it
///
/// The screen used to say, whatever the figures were:
///
///     24 statement lines are still unmatched. A difference is a line
///     nobody has matched, a payment entered twice, or a charge the
///     books have not heard of.
///
/// Reported with a screenshot where all three were wrong. A Maybank
/// statement for October 2025 had been scanned and imported perfectly
/// into an account whose ledger begins in January 2026 — so the book
/// balance was zero, the difference was the statement balance to the
/// sen, and there was no discrepancy between two sets of records
/// because there was only one set of records.
///
/// Somebody hunting the first when they have the second looks for a
/// missing RM 11,008.23 that was never there.
///
/// ## Why no date has to be passed in
///
/// `posted_entries` counts postings dated ON OR BEFORE the statement
/// date and `books_start` is the earliest posting at ANY date, so a
/// zero count already means every posting falls after the statement.
/// Comparing the two dates here would be asking a question the pair of
/// figures has answered.
///
/// A server that does not send `posted_entries` — an app talking to a
/// deployment older than `0716` — gets the sentence that was always
/// here, rather than a guess.
String whyItIsOut(Map<String, dynamic> status) {
  final lines = (status['unmatched_lines'] as num?)?.toInt() ?? 0;
  final posted = (status['posted_entries'] as num?)?.toInt();
  if (posted == null || posted > 0) return _aDifference(lines);

  final start = _startedOn(status['books_start']);
  final opening = start == null
      ? 'Nothing has ever been posted to this account'
      : 'Nothing is posted to this account by the statement date — its '
          'books start on ${Fmt.date(start)}';
  final tail = lines == 1
      ? 'the statement line has'
      : 'the $lines statement lines have';
  return '$opening, so there is nothing for the statement to agree '
      'with. That is not a difference to hunt: $tail to be entered into '
      'the ledger first.';
}

String _aDifference(int lines) {
  final count = lines == 1
      ? '1 statement line is still unmatched'
      : '$lines statement lines are still unmatched';
  return '$count. A difference is a line nobody has matched, a payment '
      'entered twice, or a charge the books have not heard of.';
}

DateTime? _startedOn(Object? value) {
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  return null;
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.status});

  final Map<String, dynamic> status;

  @override
  Widget build(BuildContext context) {
    final difference = Fmt.toDouble(status['difference']);
    final balanced = difference.abs() < 0.005;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SectionHeader('Where it stands'),
            _Line(label: 'Book balance', value: Fmt.toDouble(status['book_balance'])),
            _Line(
              label: 'Less what the bank has not seen',
              // `0 - x` rather than `-x`: negating a double zero gives
              // NEGATIVE zero, which this formats as "RM -0.00" — and
              // a minus sign in front of nothing reads as a figure
              // somebody should go and look at.
              value: 0 - Fmt.toDouble(status['unpresented']),
              caption: 'Unpresented cheques and deposits in transit',
            ),
            const Divider(height: 20),
            _Line(
              label: 'Statement should read',
              value: Fmt.toDouble(status['expected_statement']),
            ),
            _Line(
              label: 'Statement says',
              value: Fmt.toDouble(status['statement_balance']),
            ),
            const Divider(height: 20),
            Row(
              children: [
                Expanded(
                  child: Text(
                    balanced ? 'Reconciled' : 'Out by',
                    style: const TextStyle(
                        fontWeight: FontWeight.w700, fontSize: 16),
                  ),
                ),
                if (!balanced)
                  Money(
                    difference,
                    bold: true,
                    style: Theme.of(context)
                        .textTheme
                        .titleLarge
                        ?.copyWith(color: context.colors.danger),
                  )
                else
                  Icon(Icons.check_circle, color: context.colors.success),
              ],
            ),
            if (!balanced)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  whyItIsOut(status),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line({required this.label, required this.value, this.caption});

  final String label;
  final double value;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label),
                if (caption != null)
                  Text(caption!, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
          Money(value),
        ],
      ),
    );
  }
}

class _LinesCard extends StatelessWidget {
  const _LinesCard({
    required this.lines,
    required this.canPost,
    required this.onMatch,
    required this.onUnmatch,
    required this.onPost,
  });

  final List<Map<String, dynamic>> lines;
  final bool canPost;
  final ValueChanged<Map<String, dynamic>> onMatch;
  final ValueChanged<Map<String, dynamic>> onUnmatch;
  final ValueChanged<Map<String, dynamic>> onPost;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionHeader(
              'Statement lines',
              subtitle: lines.isEmpty
                  ? null
                  : '${lines.where((l) => l['is_reconciled'] != true).length} '
                      'still to match',
            ),
            if (lines.isEmpty)
              Text(
                'Nothing imported yet for this account.',
                style: Theme.of(context).textTheme.bodySmall,
              )
            else
              for (final line in lines)
                _LineTile(
                  line: line,
                  canPost: canPost,
                  onMatch: () => onMatch(line),
                  onUnmatch: () => onUnmatch(line),
                  onPost: () => onPost(line),
                ),
          ],
        ),
      ),
    );
  }
}

class _LineTile extends StatelessWidget {
  const _LineTile({
    required this.line,
    required this.canPost,
    required this.onMatch,
    required this.onUnmatch,
    required this.onPost,
  });

  final Map<String, dynamic> line;
  final bool canPost;
  final VoidCallback onMatch;
  final VoidCallback onUnmatch;

  /// Post this line straight to an account.
  ///
  /// Beside Match rather than instead of it. They answer different
  /// questions — "which of the things I have already entered is this?"
  /// and "this was never entered; enter it" — and a ledger that has
  /// both kinds of line needs both verbs.
  final VoidCallback onPost;

  @override
  Widget build(BuildContext context) {
    final matched = line['is_reconciled'] == true;
    final amount = Fmt.toDouble(line['amount']);

    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        matched ? Icons.link : Icons.link_off,
        size: 20,
        color: matched ? context.colors.success : null,
      ),
      title: Text(line['description']?.toString() ?? 'Statement line'),
      subtitle: Text(
        '${Fmt.date(Fmt.parseDate(line['transaction_date']))}'
        '${line['reference'] == null ? '' : ' · ${line['reference']}'}'
        '${matched ? ' · matched to ${_niceTable(line['matched_table'])}' : ''}',
        style: Theme.of(context).textTheme.bodySmall,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Money(amount, bold: true),
          if (canPost && !matched)
            IconButton(
              tooltip: 'Post to an account',
              icon: const Icon(Icons.post_add, size: 20),
              onPressed: onPost,
            ),
          if (canPost)
            IconButton(
              tooltip: matched ? 'Unmatch' : 'Match to something posted',
              icon: Icon(matched ? Icons.close : Icons.search, size: 20),
              onPressed: matched ? onUnmatch : onMatch,
            ),
        ],
      ),
    );
  }

  static String _niceTable(Object? table) => switch (table) {
        'receipts' => 'a receipt',
        'purchase_payments' => 'a payment',
        'expenses' => 'an expense',
        'gl_entries' => 'a journal',
        _ => 'the books',
      };
}

/// What was chosen in [_PostLineDialog].
class _PostChoice {
  const _PostChoice({
    required this.accountId,
    this.description,
    this.contactId,
    this.matterId,
  });

  final String accountId;
  final String? description;

  /// Who the money went to or came from.
  ///
  /// `post_bank_transaction` has taken `p_contact_id` and written it on
  /// the chosen leg since `0717`, and `postBankTransaction` has passed
  /// it since the same day. Nothing ever filled it in: the dialog did
  /// not ask, so every line posted from a bank statement went into the
  /// ledger with an account and no counterparty — and a supplier ledger
  /// built from those lines has a hole in it exactly the size of
  /// everything that was never an invoice.
  final String? contactId;

  /// `0723`. Null on every company that is not a law firm, and on a firm
  /// posting its own costs — rent, salaries, its own bank charges.
  final String? matterId;
}

/// Which account the other side of a statement line goes to.
///
/// One question, because that is all the posting needs: the bank's own
/// side is decided by the line's sign and the amount is the line's own.
/// A form that asked for either of those would be offering somebody the
/// chance to disagree with the bank.
class _PostLineDialog extends StatefulWidget {
  const _PostLineDialog({
    required this.line,
    required this.accounts,
    this.contacts = const [],
    this.bankLedgerAccountId,
    this.matters = const [],
  });

  final Map<String, dynamic> line;
  final List<Account> accounts;

  /// Everybody this company deals with, for the counterparty picker.
  final List<Contact> contacts;

  /// The chart-of-accounts id of the bank this statement belongs to.
  ///
  /// Not decoration: it is the OTHER half of every journal this dialog
  /// writes, so the preview can name it — and it is the one account the
  /// picker must not offer, because `post_bank_transaction` refuses a
  /// posting whose two legs are the same account. Offering it is
  /// offering a refusal, which is the rule the group headings are
  /// already dropped under.
  ///
  /// Another bank account is a different matter and stays on the list:
  /// money moved between two of the company's own accounts is an
  /// ordinary transfer and the commonest thing on a statement after
  /// payments.
  final String? bankLedgerAccountId;

  /// The OPEN matters, or empty. `0723`, and empty is the ordinary case:
  /// every company that is not a law firm has none, which is what keeps
  /// the picker off their screen without anything having to ask whether
  /// the legal module is switched on. The same rule the expense form and
  /// the journal editor already follow.
  final List<Matter> matters;

  @override
  State<_PostLineDialog> createState() => _PostLineDialogState();
}

class _PostLineDialogState extends State<_PostLineDialog> {
  late final TextEditingController _description = TextEditingController(
    text: widget.line['description']?.toString() ?? '',
  );
  String? _accountId;
  String? _contactId;
  String? _matterId;

  @override
  void dispose() {
    _description.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final amount = Fmt.toDouble(widget.line['amount']);
    final id = _accountId;

    return AlertDialog(
      title: const Text('Post this line'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${Fmt.date(Fmt.parseDate(widget.line['transaction_date']))}'
              ' · ${Fmt.money(amount)}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              postingSideNote(amount),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            SearchablePicker<String>(
              // Headings dropped: a group account cannot receive a
              // posting, so offering one is offering a refusal. The
              // bank being reconciled is dropped for the same reason —
              // see `postLineAccountOptions`.
              options: postLineAccountOptions(
                widget.accounts,
                widget.bankLedgerAccountId,
              ),
              value: _accountId,
              onChanged: (v) => setState(() => _accountId = v),
              label: 'Account',
              hint: 'Search by code or name',
            ),
            // The journal, before it is written rather than after.
            if (id != null) ...[
              const SizedBox(height: 12),
              _LegsPreview(
                amount: amount,
                bank: ledgerAccountLabel(
                  widget.accounts,
                  widget.bankLedgerAccountId,
                ),
                chosen: ledgerAccountLabel(widget.accounts, id),
              ),
            ],
            if (widget.contacts.isNotEmpty) ...[
              const SizedBox(height: 12),
              SearchablePicker<String>(
                key: const ValueKey('post-line-contact'),
                options: contactPickerOptions(widget.contacts),
                value: _contactId,
                allowEmpty: true,
                emptyLabel: 'Nobody in particular',
                label: counterpartyLabel(amount),
                helperText: 'Who this was with. Leave blank for a bank '
                    'charge, interest, or a transfer between your own '
                    'accounts.',
                onChanged: (v) => setState(() => _contactId = v),
              ),
            ],
            if (widget.matters.isNotEmpty) ...[
              const SizedBox(height: 12),
              SearchablePicker<String>(
                key: const ValueKey('post-line-matter'),
                options: matterPickerOptions(widget.matters),
                value: _matterId,
                allowEmpty: true,
                emptyLabel: 'No matter',
                label: 'Matter',
                helperText:
                    'Which file this is on. Leave blank for the firm\'s own '
                    'costs — rent, salaries, its own bank charges.',
                onChanged: (v) => setState(() => _matterId = v),
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: _description,
              decoration: const InputDecoration(
                labelText: 'Description',
                helperText: 'What the journal will be called',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: id == null
              ? null
              : () => Navigator.pop(
                    context,
                    _PostChoice(
                      accountId: id,
                      description: _description.text.trim().isEmpty
                          ? null
                          : _description.text.trim(),
                      contactId: _contactId,
                      matterId: _matterId,
                    ),
                  ),
          child: const Text('Post'),
        ),
      ],
    );
  }
}

/// The two lines that will reach the ledger, drawn as a journal.
///
/// Deliberately in the shape an accountant reads — debit above credit,
/// amounts right-aligned, both sides the same figure — rather than as
/// two more rows of this form. What somebody is being asked to approve
/// IS a journal, and showing it as one is the difference between
/// checking it and trusting it.
class _LegsPreview extends StatelessWidget {
  const _LegsPreview({
    required this.amount,
    required this.bank,
    required this.chosen,
  });

  final double amount;
  final String bank;
  final String chosen;

  @override
  Widget build(BuildContext context) {
    final legs = postingLegs(amount: amount, bank: bank, chosen: chosen);
    // The movement, never the sign. `-10.00` on the credit line of a
    // journal is not a thing: a journal has two positive figures and
    // the sides carry the direction.
    final money = Fmt.money(amount.abs());
    final small = Theme.of(context).textTheme.bodySmall;

    Widget leg(String side, String account) => Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 28, child: Text(side, style: small)),
            Expanded(child: Text(account, style: small)),
            const SizedBox(width: 8),
            Text(money, style: small),
          ]),
        );

    return Container(
      key: const ValueKey('post-line-legs'),
      width: double.infinity,
      padding: const EdgeInsets.all(Space.sm),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          leg('Dr', legs.debit),
          leg('Cr', legs.credit),
        ],
      ),
    );
  }
}

/// Which way round the posting goes, said in words before it is made.
///
/// `bank_transactions.amount` is a GL-signed movement on the bank's own
/// account — `0085` fixed that meaning and `0712` made a credit card
/// obey it by storing the card negated — so the sign is the whole rule
/// and there is no account-type branch behind this sentence either.
String postingSideNote(double amount) => amount < 0
    ? 'Money out. The account you choose will be debited.'
    : 'Money in. The account you choose will be credited.';

/// What to call the other party, on a line going that way.
///
/// One picker, two words, because a bank statement is both directions
/// and a dialog that said "Supplier" would be wrong on every line where
/// somebody paid the company.
String counterpartyLabel(double amount) =>
    amount < 0 ? 'Paid to' : 'Received from';

/// The two legs this posting will write, named.
///
/// The posting has always been a double entry — `post_bank_transaction`
/// writes the bank's leg and the chosen account's leg in one
/// `create_gl_entry_internal` call, and has since `0717`. What was
/// missing was anywhere to SEE it: the dialog asked for one account and
/// said one sentence about which way round it went, so the thing being
/// agreed to was a sentence rather than a journal. Somebody checking
/// their own bookkeeping had to post it and then go and look.
///
/// The sign is the whole rule, exactly as in [postingSideNote]:
/// `bank_transactions.amount` is a GL-signed movement on the bank's own
/// account, so money out debits whatever was chosen and credits the
/// bank, and money in does the reverse.
({String debit, String credit}) postingLegs({
  required double amount,
  required String bank,
  required String chosen,
}) => amount < 0
    ? (debit: chosen, credit: bank)
    : (debit: bank, credit: chosen);

/// The chart's label for an account, or a sentence saying it is unknown.
///
/// The fallback is not cosmetic. The bank's own ledger account is read
/// off `bank_accounts.account_id`, and a bank account set up before
/// `0160` can have none — so a preview that assumed one would print a
/// blank where the most important half of the journal goes.
String ledgerAccountLabel(List<Account> accounts, String? id) {
  for (final a in accounts) {
    if (a.id == id) return '${a.code} — ${a.name}';
  }
  return 'this bank account';
}

/// The accounts a statement line may be posted to.
///
/// Everything postable except the bank being reconciled. Both sides of
/// a posting being one account records no movement at all, and
/// `post_bank_transaction` refuses it in those words — so leaving it on
/// the list is offering a choice the server will always reject, which
/// is how a bank account comes to be sitting in that picker looking
/// like an answer.
///
/// And not the receivable or payable control accounts, for the same
/// reason since `0946`: a customer's transfer "posted to Trade Debtors"
/// lowered the receivable while the invoice stayed open, and the server
/// now refuses it. Money from a customer is matched to their receipt.
List<PickerOption<String>> postLineAccountOptions(
  List<Account> accounts,
  String? bankLedgerAccountId,
) => accountPickerOptions([
  for (final a in accounts)
    if (bankLedgerAccountId == null || a.id != bankLedgerAccountId) a,
], controls: false);

class _PasteDialog extends ConsumerStatefulWidget {
  const _PasteDialog({this.intoAccountNumber});

  /// The account number of the bank account this import is going into.
  ///
  /// Passed in rather than looked up, because the dialog does not know
  /// which account the person pressed Upload beside — the screen does,
  /// and that is the one question about the document only the screen
  /// can answer. Null where the account has no number recorded, which
  /// is not a failure: `accountMismatch` stays silent on an absence.
  final String? intoAccountNumber;

  @override
  ConsumerState<_PasteDialog> createState() => _PasteDialogState();
}

class _PasteDialogState extends ConsumerState<_PasteDialog> {
  final _text = TextEditingController();
  String? _fileName;
  bool _reading = false;

  /// What a photograph was read as. `0683`.
  ///
  /// Held apart from `_text` rather than rendered into it: a scan comes
  /// back as rows, and turning them into CSV so the text box could hold
  /// them would mean formatting figures in order to parse them straight
  /// back — a round trip whose only possible effect is to lose one.
  StatementParse? _scanned;
  String? _scannedFrom;

  @override
  void initState() {
    super.initState();
    // Before the first frame, so a statement photographed in SmartScan
    // is already on screen when the import dialog opens rather than
    // appearing a moment later.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _takeParkedStatement();
    });
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  /// A statement is a file somebody downloaded. Making them open it in
  /// a text editor to copy it out is friction on the one step of
  /// reconciliation that is already tedious — and on an MT940, whose
  /// `.sta` or `.940` extension most editors will not open at all.
  ///
  /// No extension filter. Banks name these `.csv`, `.txt`, `.sta`,
  /// `.940` and `.TXT`, and a filter that misses one is a file the
  /// picker refuses to show for a reason nobody can see.
  ///
  /// ## And a PDF or a photograph is a statement too
  ///
  /// Asked for in one sentence: "bank statement should allow to upload
  /// pdf csv and also image not only csv". This button used to read
  /// whatever was picked with `readAsString`, so a PDF came back as a
  /// `FormatException` under "Could not read the file" — which reads as
  /// the statement being broken rather than the button being for
  /// something else. A PDF is what a bank emails and a photograph is
  /// what somebody has of a printed one, so between them they are most
  /// of the statements there are.
  ///
  /// ONE BUTTON, not two. Which importer a file belongs to is a
  /// question about the file, and `statementFileKind` answers it from
  /// the bytes — so nobody has to know that a CSV is free and a PDF
  /// costs a scan, and nobody picks the wrong button and pays for a
  /// reading of a file that could have been parsed here.
  Future<void> _openFile() async {
    setState(() => _reading = true);
    try {
      // Picked here rather than inside `captureAndRead`, because what
      // happens next depends on the bytes and asking twice would be a
      // second file dialog over a file already chosen.
      final file = await pickReceipt();
      if (file == null || !mounted) return;

      switch (statementFileKind(mimeType: file.mimeType, bytes: file.bytes)) {
        case StatementFile.scan:
          await _readStatement(file);
        case StatementFile.text:
          setState(() {
            _text.text = statementText(file.bytes)!;
            _fileName = file.name;
            // A file chosen now replaces a photograph taken earlier.
            // `statementPreview` gives the scan precedence, so leaving
            // it would import the old reading and say nothing.
            _scanned = null;
            _scannedFrom = null;
          });
        case StatementFile.neither:
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'That is not a statement this can read. Online banking '
                'exports a CSV or an MT940; a PDF or a photograph of a '
                'printed statement works too. A spreadsheet has to be '
                'saved as CSV first.',
              ),
            ),
          );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not read the file: ${errorText(e)}')));
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  /// A PDF or a photograph, through the reader and into the same rows.
  ///
  /// `captureAndRead` is the whole of AI SmartScan's intake and it is
  /// reused rather than reimplemented: it refuses a PDF BEFORE the
  /// upload where the chosen reader cannot take one, shows the progress
  /// modal, keeps the file when the reading fails, and files it against
  /// `bank_transactions` so the scan inbox — and the Bank statements
  /// screen — can say what became of it.
  ///
  /// The reading becomes rows through `scannedStatement`, which is the
  /// same function the parked-photograph path uses. Two ways in, one
  /// interpretation.
  Future<void> _readStatement(CapturedFile file) async {
    final staged = await captureAndRead(
      context,
      ref,
      source: CaptureSource.file,
      table: ScanDestination.bankStatement.table,
      picked: file,
      // We KNOW what this is. Somebody pressed Upload on a screen that
      // imports bank statements and nothing else, so the reader is
      // told rather than asked -- which is what puts `rows` in the
      // schema at all.
      target: ScanDestination.bankStatement.targetKey,
    );
    if (staged == null || !mounted) return;

    // What it was, recorded on the scan.
    //
    // `0614` exists so that "what did it think this was" has an answer
    // three months later, and this screen is the one place where the
    // answer was never in doubt -- somebody pressed Upload on a screen
    // that imports bank statements and nothing else. It recorded
    // nothing anyway, because the kind comes off the READER and a
    // reader narrowed to one destination is never asked to choose one.
    //
    // Before the reading is even looked at, and with `staged.read`
    // possibly null: a statement that could not be read is still a
    // statement, and that is the more useful thing to find later.
    await rememberDocumentKind(
      ref,
      attachmentId: staged.attachmentId,
      accepted: staged.read,
      fallback: ScanDestination.bankStatement.knownKind,
    );
    if (!mounted) return;

    // The file's own text layer, where it has one, and the statement's
    // own date off it.
    //
    // This OUTRANKS the `document_date` the reader was asked for, and
    // the reason is the whole of `95e08146`: two RHB statements came
    // back read faultlessly, every line a day and a month, and
    // `document_date` null — so a hundred and two lines were thrown
    // away for want of a year that was printed on page one of the file
    // as selectable text. A model is asked and may decline. A text
    // layer is read.
    //
    // Null on a photograph, on a phone, and on a PDF with no text in
    // it, and in every one of those cases the reading is used exactly
    // as it was before.
    final text = await pdfTextLayer(file.bytes, file.mimeType);
    if (!mounted) return;
    final period = text == null ? null : statementPeriodFromText(text);

    // The account this is going into, so the statement can be checked
    // against it. `0683`'s five columns describe a LINE; this is the
    // one question about the document that only the screen can answer,
    // because only the screen knows where the person pressed Upload.
    var parse = scannedStatement(
      staged.read,
      period: period,
      intoAccountNumber: widget.intoAccountNumber,
    );

    // `0711`. The file was uploaded either way -- see
    // `alreadyHereNotice` for why reusing the old attachment is not the
    // free win it looks like -- but somebody who has sent this exact
    // statement before is entitled to know before they import it again.
    final seenBefore = alreadyHereNotice(
      fileName: staged.alreadyHere?.fileName,
      filedAt: staged.alreadyHere?.createdAt,
    );
    if (seenBefore != null) {
      parse = StatementParse(
        parse.rows,
        parse.problems,
        [seenBefore, ...parse.notices],
        parse.unreadable,
      );
    }
    if (parse.rows.isEmpty && parse.problems.isEmpty) {
      // THREE different failures wore one sentence, and the sentence
      // was wrong about all of them.
      //
      // It said a platform administrator had to set the reader up
      // under Kinds of document. `0683` set the statement's five
      // columns up years ago and they are live — so the one person who
      // saw this was sent to configure something that was already
      // configured, on the strength of a guess this screen had no
      // business making.
      //
      // The file is kept in every case: `0708` refuses to delete it
      // once anything is built from it, and nothing has been built
      // here.
      final read = staged.read;
      final String why;
      if (read == null) {
        why = 'That document could not be read at all. The file is '
            'kept — open it from AI SmartScan to try a different '
            'reader, or paste the statement in below.';
      } else if (read.foundNothing) {
        why = 'Nothing legible came back from that document. The file '
            'is kept. A photograph of a screen, or a scan at an angle, '
            'is usually the reason.';
      } else {
        // Read perfectly well, and read as something else. Which is
        // worth saying plainly rather than calling it unreadable.
        why = 'That was read, but not as a bank statement — no lines '
            'with a date and an amount came back. The file is kept. '
            'Check it is the statement itself rather than a summary or '
            'an advice slip.';
      }
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(why)));
      return;
    }
    setState(() {
      _scanned = parse;
      _scannedFrom = 'read from ${file.name}';
      // The box and the reading are two answers to one question and
      // `statementPreview` prefers the reading, so the box is cleared
      // rather than left holding something that will not be imported.
      _text.clear();
      _fileName = null;
    });
  }

  /// Whatever AI SmartScan photographed on the way here.
  ///
  /// The button that used to sit on this screen is gone: scanning is
  /// one door now, and a statement is one of the things that comes
  /// through it. What arrives here is the reading, parked because a
  /// route cannot carry an `OcrExtraction`.
  ///
  /// Taken exactly once, so coming back to this screen later does not
  /// re-apply a photograph somebody has already dealt with.
  void _takeParkedStatement() {
    final staged = ref.read(pendingStatementProvider.notifier).take();
    if (staged == null) return;
    final parse = scannedStatement(staged.read);
    if (parse.rows.isEmpty && parse.problems.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Nothing on that photograph read as statement lines. The '
            'reader has to be asked for them, which a platform '
            'administrator sets up under Kinds of document.',
          ),
        ),
      );
      return;
    }
    setState(() {
      _scanned = parse;
      _scannedFrom = 'photographed';
    });
  }


  @override
  Widget build(BuildContext context) {
    // The photograph wins while it is there, because it is the thing
    // somebody just did. Clearing it is what the button below is for.
    final preview = statementPreview(_scanned, _text.text);

    return AlertDialog(
      title: const Text('Import statement'),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Open the file your bank exports, or paste it. A CSV needs '
                'its header row — columns are found by name, so the order '
                'does not matter. An MT940, which is what corporate '
                'accounts get, is recognised on its own. A PDF or a '
                'photograph of a printed statement is read by AI '
                'SmartScan. Lines already imported are skipped.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('statement-open-file'),
                    onPressed: _reading ? null : _openFile,
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    label: const Text('Open a file'),
                    // The label stays short; what it accepts is in the
                    // sentence above, where there is room to say why a
                    // PDF takes longer than a CSV.
                  ),
                  if (_fileName != null) ...[
                    const SizedBox(width: 12),
                    Flexible(
                      child: Text(
                        _fileName!,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                  if (_scannedFrom != null) ...[
                    const SizedBox(width: 12),
                    Flexible(
                      child: Text(
                        _scannedFrom!,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    // Said, and undoable. A photograph overrides the
                    // text box while it is there, and somebody who
                    // photographed the wrong page needs a way back to
                    // the paste still sitting underneath it.
                    IconButton(
                      key: const ValueKey('statement-scan-clear'),
                      tooltip: 'Use the pasted text instead',
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () => setState(() {
                        _scanned = null;
                        _scannedFrom = null;
                      }),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _text,
                maxLines: 10,
                onChanged: (_) => setState(() {}),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                decoration: const InputDecoration(
                  hintText: 'Date,Description,Amount\n'
                      '06/03/2026,Transfer in,1000.00',
                  border: OutlineInputBorder(),
                ),
              ),
              if (preview != null) ...[
                const SizedBox(height: 12),
                Text(
                  '${preview.rows.length} lines read'
                  '${preview.unreadable == 0 ? '' : ', ${preview.unreadable} could not be'}',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: preview.problems.isEmpty
                        ? context.colors.success
                        : context.colors.warning,
                  ),
                ),
                for (final problem in preview.problems.take(5))
                  Text(problem, style: Theme.of(context).textTheme.bodySmall),
                // What was READ and then CHANGED, kept apart from what
                // could not be read: a sign put right off the running
                // balance is a line that WILL be imported, and burying
                // it in the problem list would read as a line that will
                // not. Every one of them is shown -- a correction
                // nobody was told about is a correction nobody can
                // disagree with.
                if (preview.notices.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  // The heading used to read "N lines were corrected
                  // against the running balance", which was true when a
                  // sign repair was the only notice there was and
                  // became false the moment a second kind existed. It
                  // was wrong twice over: it named a cause that no
                  // longer applied to every notice, and it counted
                  // NOTICES as LINES -- a single notice covering
                  // fifty-five lines would have announced itself as
                  // one. Each notice below says its own count and its
                  // own cause, so the heading says neither.
                  Text(
                    noticesHeading(preview.notices.length),
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: context.colors.warning,
                    ),
                  ),
                  for (final notice in preview.notices)
                    Text(notice, style: Theme.of(context).textTheme.bodySmall),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: preview == null || preview.isEmpty
              ? null
              : () => Navigator.pop(context, preview),
          child: const Text('Import'),
        ),
      ],
    );
  }
}

class _SuggestionDialog extends StatelessWidget {
  const _SuggestionDialog({required this.line, required this.suggestions});

  final Map<String, dynamic> line;
  final List<Map<String, dynamic>> suggestions;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Match to'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${line['description'] ?? 'Statement line'} · '
                '${Fmt.money(Fmt.toDouble(line['amount']))} on '
                '${Fmt.date(Fmt.parseDate(line['transaction_date']))}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              // Suggestions, not automatic matching: the wrong receipt
              // against the wrong deposit reconciles and leaves a
              // customer's account wrong, with nothing to catch it.
              for (final s in suggestions)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${s['doc_no']} · ${s['contact_name'] ?? ''}'),
                  subtitle: Text(
                    '${Fmt.date(Fmt.parseDate(s['doc_date']))} · '
                    '${s['day_gap']} day${s['day_gap'] == 1 ? '' : 's'} apart',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  trailing: Money(Fmt.toDouble(s['amount'])),
                  onTap: () => Navigator.pop(context, s),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
