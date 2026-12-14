import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:iakauntan/src/core/picker_options.dart';
import 'package:iakauntan/src/core/providers.dart';
import 'package:iakauntan/src/core/searchable_picker.dart';
import 'package:iakauntan/src/core/theme.dart';
import 'package:iakauntan/src/data/models.dart';
import 'package:iakauntan/src/features/ledger/journal_editor.dart';
import 'package:iakauntan/src/features/ledger/recurring_screen.dart';
import 'package:iakauntan/src/features/settings/bank_rules_card.dart';

/// The receivable and payable control accounts are not offered where
/// the server refuses them. `0945` refuses them on a hand journal and a
/// recurring template; `0946` on a bank statement line and a bank rule.
/// A picker that still listed them was offering a choice that always
/// fails, after the person had filled in everything else.
///
/// Each test opens the REAL dialog from its real entry point and reads
/// the options the dialog hands its account picker -- not
/// `accountPickerOptions` on its own, which would pass with every
/// screen still calling it the old way. The statement line's picker is
/// asserted in `reconciliation_screen_test.dart`, where the dialog's
/// fixture already lives.
///
/// The chart has a receivable that is NOT 1210: the rule is the
/// subtype, as the server decides it, and a customer can be given a
/// receivable of its own. With only 1210 and 2110 in it, a filter
/// written against the two numbers would pass every test here.
///
/// Swept with `scripts/mutate.py` against each source file, a no-op
/// control last; see the handoff item for 0946.
void main() {
  final chart = [
    Account(id: 'a-ar', code: '1210', name: 'Trade Debtors',
        accountType: 'asset', accountSubtype: 'accounts_receivable'),
    Account(id: 'a-ar2', code: '1215', name: 'Penghutang Khas',
        accountType: 'asset', accountSubtype: 'accounts_receivable'),
    Account(id: 'a-ap', code: '2110', name: 'Trade Creditors',
        accountType: 'liability', accountSubtype: 'accounts_payable'),
    Account(id: 'a-accr', code: '2120', name: 'Accruals',
        accountType: 'liability', accountSubtype: 'current_liability'),
    Account(id: 'a-rent', code: '6200', name: 'Rental',
        accountType: 'expense', accountSubtype: 'operating_expense'),
    Account(id: 'a-head', code: '6000', name: 'EXPENSES',
        accountType: 'expense', accountSubtype: 'operating_expense',
        isGroup: true),
  ];

  const controls = ['a-ar', 'a-ar2', 'a-ap'];

  /// What an account picker labelled 'Account' on screen offers.
  List<String> offered(WidgetTester tester, Finder picker) => tester
      .widget<SearchablePicker<String>>(picker)
      .options
      .map((o) => o.value)
      .toList();

  Finder accountPicker() => find.byWidgetPredicate(
      (w) => w is SearchablePicker<String> && w.label == 'Account');

  Future<void> onAPhone(WidgetTester tester) async {
    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('a bank rule does not offer a control account', (tester) async {
    await onAPhone(tester);
    await tester.pumpWidget(ProviderScope(
      overrides: [accountsProvider.overrideWith((ref) async => chart)],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const Scaffold(body: BankRuleDialog()),
      ),
    ));
    await tester.pumpAndSettle();

    final rule = offered(
        tester, find.byKey(const ValueKey('bank-rule-account')));
    // The chart reached the picker: without these the absences below
    // would hold of an empty list.
    expect(rule, containsAll(['a-rent', 'a-accr']));
    for (final c in controls) {
      expect(rule, isNot(contains(c)), reason: '$c is a control account');
    }
    expect(rule, isNot(contains('a-head')));
  });

  testWidgets('nor a hand journal', (tester) async {
    await onAPhone(tester);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => chart),
        departmentsProvider.overrideWith((ref) async => []),
        projectsProvider.overrideWith((ref) async => []),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Consumer(
          builder: (context, ref, _) => Scaffold(
            body: Center(
              child: FilledButton(
                key: const ValueKey('open'),
                onPressed: () => showJournalEditor(context, ref),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('open')));
    await tester.pumpAndSettle();

    // Every line's picker, not only the first: a journal opens with two.
    final pickers = accountPicker();
    expect(pickers, findsAtLeastNWidgets(2));
    for (final p in pickers.evaluate()) {
      final options = (p.widget as SearchablePicker<String>)
          .options
          .map((o) => o.value)
          .toList();
      expect(options, containsAll(['a-rent', 'a-accr']));
      for (final c in controls) {
        expect(options, isNot(contains(c)), reason: '$c is a control account');
      }
    }
  });

  testWidgets('nor a recurring journal', (tester) async {
    await onAPhone(tester);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => chart),
        recurringJournalsProvider.overrideWith((ref) async => []),
        canPostProvider.overrideWithValue(true),
        canReadLedgerProvider.overrideWithValue(true),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const RecurringScreen(),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();

    final pickers = accountPicker();
    expect(pickers, findsAtLeastNWidgets(1));
    final options = offered(tester, pickers.first);
    expect(options, containsAll(['a-rent', 'a-accr']));
    for (final c in controls) {
      expect(options, isNot(contains(c)), reason: '$c is a control account');
    }
  });

  test('but an account picker that is not posting still lists them', () {
    // `controls` defaults to true: most pickers of an account are not
    // posting a journal, and one that quietly lost the receivable --
    // a budget, a report filter, a contact's own account -- would be
    // a worse bug than the one this fixes.
    final all = accountPickerOptions(chart).map((o) => o.value).toList();
    expect(all, containsAll([...controls, 'a-rent', 'a-accr']));
    // And the heading is still dropped by default, as before.
    expect(all, isNot(contains('a-head')));
  });
}
