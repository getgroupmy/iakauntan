import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iakauntan/src/core/providers.dart';
import 'package:iakauntan/src/core/searchable_picker.dart';
import 'package:iakauntan/src/core/theme.dart';
import 'package:iakauntan/src/data/models.dart';
import 'package:iakauntan/src/data/ocr_repository.dart';
import 'package:iakauntan/src/data/repository.dart';
import 'package:iakauntan/src/features/documents/document_editor.dart';

/// A ringgit document keeps a rate of one (0949).
///
/// Posting multiplies by the document's rate whatever its currency, so a
/// ringgit invoice saved at 4.50 posted four and a half times its total.
/// The editor sets one for ringgit -- but it asked for a dollar rate and
/// landed the answer whenever it came, so switching to dollars and back
/// before the lookup returned left the dollar rate on the ringgit bill.
/// The database refuses that document since 0949; this is the editor not
/// making it in the first place.
class _FakeRepo implements Repo {
  /// The dollar lookup, held open until the test lets it answer.
  final dollar = Completer<double?>();
  Map<String, dynamic> savedHeader = const {};

  @override
  String get orgId => 'org-1';

  @override
  Future<double?> exchangeRateFor(String currency, DateTime onDate) =>
      dollar.future;

  @override
  Future<BusinessDocument> document(DocKind kind, String id) async =>
      BusinessDocument(
        id: id,
        docType: 'bill',
        docNo: 'BILL-2026-00020',
        docDate: DateTime(2026, 9, 24),
        contactId: 'c-1',
        contactName: 'Pembekal Tempatan',
        lines: [
          DocumentLine.fromJson(const {
            'id': 'l-1',
            'line_no': 1,
            'item_id': 'i-1',
            'description': 'Kertas',
            'quantity': 1,
            'unit_price': 1000,
            'tax_rate': 0,
          }),
        ],
      );

  @override
  Future<Map<String, List<Map<String, dynamic>>>> lotsForDocument({
    required DocKind kind,
    required List<String> lineIds,
  }) async =>
      const {};

  @override
  Future<({String docNo, String id})> saveDocument({
    required DocKind kind,
    String? id,
    required String docType,
    required Map<String, dynamic> header,
    required List<Map<String, dynamic>> lines,
  }) async {
    savedHeader = header;
    return (id: id ?? 'doc-1', docNo: 'BILL-2026-00020');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Widget editor(_FakeRepo repo) => ProviderScope(
        overrides: [
          repoProvider.overrideWithValue(repo),
          canPostProvider.overrideWithValue(true),
          canWriteProvider.overrideWithValue(true),
          currentOrgProvider.overrideWith((ref) async => Organization(
                id: 'org-1',
                name: 'Kedai Ringgit Sdn Bhd',
                slug: 'kedai-ringgit',
              )),
          accountsProvider.overrideWith((ref) async => <Account>[]),
          projectsProvider.overrideWith((ref) async => []),
          departmentsProvider.overrideWith((ref) async => []),
          salespeopleProvider.overrideWith((ref) async => []),
          currenciesProvider.overrideWith((ref) async => const [
                Currency(code: 'MYR', name: 'Ringgit'),
                Currency(code: 'USD', name: 'Dollar'),
              ]),
          taxCodesProvider.overrideWith((ref) async => []),
          itemsProvider.overrideWith((ref, arg) async => <Item>[]),
          mattersProvider.overrideWith((ref, arg) async => <Matter>[]),
          documentScanTotalsProvider
              .overrideWith((ref, args) async => null as ScanTotals?),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const DocumentEditor(docType: 'bill', documentId: 'doc-1'),
        ),
      );

  Future<void> pick(WidgetTester tester, String label) async {
    await tester.tap(find.descendant(
      of: find.byWidgetPredicate(
          (w) => w is SearchablePicker<String> && w.label == 'Currency'),
      matching: find.byType(TextFormField),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(label).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('a dollar rate that answers late does not land on ringgit',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = _FakeRepo();
    await tester.pumpWidget(editor(repo));
    await tester.pumpAndSettle();

    // Dollars: the rate is asked for, and the answer is held back.
    await pick(tester, 'USD — Dollar');
    // And straight back to ringgit, before it comes.
    await pick(tester, 'MYR — Ringgit');

    repo.dollar.complete(4.50);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    // The save happened: without this the two below would hold of a
    // header nobody sent.
    expect(repo.savedHeader, isNotEmpty);
    expect(repo.savedHeader['currency'], 'MYR');
    expect(repo.savedHeader['exchange_rate'], 1);
  });

  testWidgets('nor does a late one that fails say so on ringgit',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = _FakeRepo();
    await tester.pumpWidget(editor(repo));
    await tester.pumpAndSettle();

    await pick(tester, 'USD — Dollar');
    await pick(tester, 'MYR — Ringgit');

    // The dollar lookup fails after the question changed. Nobody is
    // asking for a dollar rate any more, so nobody is told it failed --
    // and the ringgit document's rate of one is not cleared by it.
    repo.dollar.completeError(Exception('rate service down'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not read the exchange rate'), findsNothing);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(repo.savedHeader['exchange_rate'], 1);
  });
}
