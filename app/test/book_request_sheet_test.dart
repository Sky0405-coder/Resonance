import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:resonance/core/api.dart';
import 'package:resonance/core/books.dart';
import 'package:resonance/core/session.dart';
import 'package:resonance/l10n/l10n.dart';
import 'package:resonance/ui/pages/book_pages.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Api extends ApiClient {
  _Api() : super('http://test', 'token');
  Object? requested;

  @override
  Future<dynamic> booksPost(String path, [Object? body]) async {
    requested = body;
    return <String, dynamic>{};
  }
}

void main() {
  testWidgets('the request button is not covered by the mini player', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final api = _Api();
    tester.view.physicalSize = const Size(400, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          prefsProvider.overrideWithValue(prefs),
          apiProvider.overrideWithValue(api),
          booksStatusProvider.overrideWith(
            (ref) async => const BooksStatus(enabled: true, requestsEnabled: true, defaultLanguage: 'de'),
          ),
          bookLibraryProvider.overrideWith((ref, query) async => []),
          bookRequestsProvider.overrideWith((ref, all) async => []),
          bookCatalogProvider.overrideWith(
            (ref, q) async => [
              const CatalogBook({
                'title': 'Dune',
                'authors': ['Frank Herbert'],
              }),
            ],
          ),
        ],
        child: MaterialApp(
          locale: const Locale('de'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          // As in the app's shell: pages in their own navigator, the player and the tabs over their lower end.
          home: Stack(
            children: [
              Navigator(
                onGenerateRoute: (_) => MaterialPageRoute<void>(builder: (_) => const BookSearchPage(query: 'dune')),
              ),
              const Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  height: 140,
                  width: double.infinity,
                  child: ColoredBox(color: Colors.black),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dune'));
    await tester.pumpAndSettle();
    final button = find.descendant(of: find.byType(BottomSheet), matching: find.byIcon(Icons.download));
    expect(button.hitTestable(), findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(api.requested, containsPair('title', 'Dune'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });
}
