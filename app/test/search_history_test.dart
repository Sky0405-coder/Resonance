import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:resonance/core/api.dart';
import 'package:resonance/core/library.dart';
import 'package:resonance/core/models.dart';
import 'package:resonance/core/session.dart';
import 'package:resonance/l10n/l10n.dart';
import 'package:resonance/ui/pages/browse_pages.dart';

Map<String, dynamic> _album(String id) => {
  'id': id,
  'title': 'Album $id',
  'artist': {'id': 'ar', 'name': 'Linked Horizon'},
  'has_cover': false,
};

Map<String, dynamic> _track(String id) => {
  'id': id,
  'title': 'Song $id',
  'duration': 200,
  'artist': {'id': 'ar', 'name': 'Linked Horizon'},
  'artist_credit': 'Linked Horizon',
  'album': {'id': 'al', 'title': 'Album al'},
};

class _Api extends ApiClient {
  _Api() : super('https://resonance.example', 'test-token');
  List<Map<String, dynamic>> history = [];
  Completer<void>? loading;
  final calls = <String>[];

  @override
  Future<List<SearchHistoryItem>> searchHistory() async {
    await loading?.future;
    return [for (final item in history) SearchHistoryItem.fromJson(item)];
  }

  @override
  Future<void> addSearchHistory(String kind, String id) async => calls.add('add $kind $id');

  @override
  Future<void> removeSearchHistory(String kind, String id) async => calls.add('remove $kind $id');

  @override
  Future<void> clearSearchHistory() async => calls.add('clear');
}

void main() {
  test('reads every kind from the server', () {
    final items = [
      SearchHistoryItem.fromJson({'kind': 'track', 'track': _track('t')}),
      SearchHistoryItem.fromJson({'kind': 'album', 'album': _album('a')}),
      SearchHistoryItem.fromJson({
        'kind': 'playlist',
        'playlist': {
          'id': 'p',
          'name': 'Anime',
          'is_public': true,
          'owner': {'id': 'u', 'name': 'kjell'},
          'kind': 'user',
        },
      }),
    ];
    expect([for (final i in items) '${i.kind}:${i.id}'], ['track:t', 'album:a', 'playlist:p']);
  });

  test('a pick moves to the top once, at most ten are kept, and changes reach the server', () async {
    final api = _Api()
      ..history = [
        for (final id in ['a', 'b']) {'kind': 'album', 'album': _album(id)},
      ];
    final container = ProviderContainer(overrides: [apiProvider.overrideWithValue(api)]);
    addTearDown(container.dispose);
    container.listen(searchHistoryProvider, (_, _) {});
    await container.read(searchHistoryProvider.future);
    final history = container.read(searchHistoryProvider.notifier);
    List<String> ids() => [for (final i in container.read(searchHistoryProvider).value!) i.id];

    history.add(SearchHistoryItem.fromJson({'kind': 'album', 'album': _album('b')}));
    expect(ids(), ['b', 'a']);
    for (var i = 0; i < 12; i++) {
      history.add(SearchHistoryItem.fromJson({'kind': 'track', 'track': _track('t$i')}));
    }
    expect(ids(), hasLength(10));
    expect(ids().first, 't11');

    history.remove(container.read(searchHistoryProvider).value!.first);
    expect(ids().first, 't10');
    history.clear();
    expect(ids(), isEmpty);
    expect(api.calls.first, 'add album b');
    expect(api.calls.sublist(api.calls.length - 2), ['remove track t11', 'clear']);
  });

  test('a pick made while the list is still loading is not lost', () async {
    final api = _Api()..loading = Completer();
    final container = ProviderContainer(overrides: [apiProvider.overrideWithValue(api)]);
    addTearDown(container.dispose);
    container.listen(searchHistoryProvider, (_, _) {});
    container
        .read(searchHistoryProvider.notifier)
        .add(SearchHistoryItem.fromJson({'kind': 'album', 'album': _album('a')}));
    // The server now has it; the list is loaded again after the pick was sent.
    api.history = [
      {'kind': 'album', 'album': _album('a')},
    ];
    api.loading!.complete();
    await Future<void>.delayed(Duration.zero);
    await container.read(searchHistoryProvider.future);
    expect([for (final i in container.read(searchHistoryProvider).value!) i.id], ['a']);
  });

  testWidgets('recent searches open again, and can be removed one by one or all at once', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _Api()
      ..history = [
        {'kind': 'album', 'album': _album('a')},
        {'kind': 'track', 'track': _track('t')},
      ];
    final opened = <String>[];
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => Scaffold(
            body: Consumer(
              builder: (context, ref, _) => RecentSearches(items: ref.watch(searchHistoryProvider).value ?? const []),
            ),
          ),
        ),
        GoRoute(
          path: '/album/:id',
          builder: (_, state) {
            opened.add(state.pathParameters['id']!);
            return const SizedBox();
          },
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiProvider.overrideWithValue(api)],
        child: MaterialApp.router(
          locale: const Locale('de'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Zuletzt gesucht'), findsOneWidget);
    expect(find.text('Album • Linked Horizon'), findsOneWidget);
    expect(find.text('Song • Linked Horizon'), findsOneWidget);

    await tester.tap(find.byTooltip('Aus dem Suchverlauf entfernen').last);
    await tester.pump();
    expect(find.text('Song t'), findsNothing);
    expect(api.calls, ['remove track t']);

    await tester.tap(find.text('Album a'));
    await tester.pumpAndSettle();
    expect(opened, ['a']);
    expect(api.calls.last, 'add album a');
    router.pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Suchverlauf löschen'));
    await tester.pump();
    expect(find.text('Album a'), findsNothing);
    expect(api.calls.last, 'clear');
    expect(tester.takeException(), isNull);
  });
}
