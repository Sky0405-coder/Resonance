import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:resonance/core/api.dart';
import 'package:resonance/core/models.dart';
import 'package:resonance/core/session.dart';
import 'package:resonance/l10n/l10n.dart';
import 'package:resonance/ui/pages/admin/admin_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AdminApi extends ApiClient {
  _AdminApi(this.analysisStatus) : super('http://localhost', 'token');

  ({int total, int analyzed, int failed}) analysisStatus;
  ({int total, int synced, int plainOnly, int instrumental, int none, int missing}) lyricsState = (
    total: 20000,
    synced: 1250,
    plainOnly: 2000,
    instrumental: 500,
    none: 3000,
    missing: 13250,
  );
  int calls = 0;
  int lyricsCalls = 0;
  bool backgroundFetch = true;
  Map<String, dynamic> library = {};
  Map<String, dynamic> downloads = {};
  Map<String, dynamic>? lastPatch;

  @override
  Future<LibraryStats> libraryStats() async => const LibraryStats(1, 1, 2000, 0, 0);

  @override
  Future<List<Job>> jobs() async => [];

  @override
  Future<({int total, int analyzed, int failed})> mixAnalysisStatus() async {
    calls++;
    return analysisStatus;
  }

  Map<String, dynamic> vocals = {'state': 'off', 'message': null, 'enabled': false, 'total': 0, 'analyzed': 0};

  @override
  Future<Map<String, dynamic>> vocalAnalysisStatus() async => vocals;

  @override
  Future<({int total, int synced, int plainOnly, int instrumental, int none, int missing})> lyricsStatus() async {
    lyricsCalls++;
    return lyricsState;
  }

  @override
  Future<Map<String, dynamic>> adminConfig() async => {
    'server_name': 'Resonance',
    'registration': {'mode': 'invite'},
    'radio': {'auto_download_enabled': true, 'temporary_tracks_enabled': true, 'temporary_retention_days': 14},
    'downloads': {
      'quality_upgrade_enabled': true,
      'auto_approve_requests': true,
      'daily_limit_enabled': true,
      'daily_limit_per_user': 50,
      ...downloads,
    },
    'lyrics': {'background_fetch': backgroundFetch},
    'library': library,
  };

  @override
  Future<Map<String, dynamic>> patchAdminConfig(Map<String, dynamic> patch) async {
    lastPatch = patch;
    if (patch['lyrics'] case {'background_fetch': final bool fetch}) backgroundFetch = fetch;
    if (patch['downloads'] case final Map<String, dynamic> changes) downloads = {...downloads, ...changes};
    if (patch['library'] case final Map<String, dynamic> changes) library = {...library, ...changes};
    return adminConfig();
  }

  @override
  Future<Map<String, dynamic>> torrentStatus() async => {
    'prowlarr': {'ok': false, 'message': 'No Usenet indexer in Prowlarr'},
    'sabnzbd': {'ok': true, 'message': 'Version 5.2.0'},
  };

  @override
  Future<Job?> genreFillStatus() async => null;
}

Future<void> _showAdmin(WidgetTester tester, _AdminApi api, String locale) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [apiProvider.overrideWithValue(api), prefsProvider.overrideWithValue(prefs)],
      child: MaterialApp(
        locale: Locale(locale),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const AdminPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final locale in ['en', 'de']) {
    testWidgets('admin analysis progress formats $locale counts and refreshes', (tester) async {
      final api = _AdminApi((total: 2000, analyzed: 1250, failed: 250));
      await _showAdmin(tester, api, locale);
      expect(find.text(locale == 'en' ? 'AutoMix analysis' : 'AutoMix-Analyse'), findsOneWidget);
      expect(
        find.text(
          locale == 'en'
              ? '1,250 of 2,000 songs analyzed, 250 failed'
              : '1.250 von 2.000 Songs analysiert, 250 fehlgeschlagen',
        ),
        findsOneWidget,
      );
      // Failed songs count as done.
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).first).value, 0.75);
      api.analysisStatus = (total: 2000, analyzed: 1998, failed: 2);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(
        find.text(
          locale == 'en' ? 'All 2,000 songs analyzed, 2 failed' : 'Alle 2.000 Songs analysiert, 2 fehlgeschlagen',
        ),
        findsOneWidget,
      );
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).first).value, 1.0);
      api.analysisStatus = (total: 2000, analyzed: 1500, failed: 0);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(api.calls, 3);
      expect(
        find.text(locale == 'en' ? '1,500 of 2,000 songs analyzed' : '1.500 von 2.000 Songs analysiert'),
        findsOneWidget,
      );
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).first).value, 0.75);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('vocal detection shows its setup and progress in $locale only while switched on', (tester) async {
      final api = _AdminApi((total: 2000, analyzed: 2000, failed: 0));
      await _showAdmin(tester, api, locale);
      expect(find.textContaining(locale == 'en' ? 'Vocal detection' : 'Gesangserkennung'), findsNothing);
      api.vocals = {'state': 'installing', 'message': null, 'enabled': true, 'total': 2000, 'analyzed': 0};
      await tester.pump(const Duration(seconds: 5));
      // The setup bar runs without an end, so it never settles.
      await tester.pump();
      await tester.pump();
      expect(
        find.text(
          locale == 'en'
              ? 'Setting up vocal detection (about 1 GB) …'
              : 'Gesangserkennung wird eingerichtet (etwa 1 GB) …',
        ),
        findsOneWidget,
      );
      api.vocals = {'state': 'ready', 'message': null, 'enabled': true, 'total': 2000, 'analyzed': 300};
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(
        find.text(locale == 'en' ? 'Vocal detection: 300 of 2,000 songs' : 'Gesangserkennung: 300 von 2.000 Songs'),
        findsOneWidget,
      );
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).at(1)).value, 0.15);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('admin lyrics progress formats $locale counts and refreshes', (tester) async {
      final api = _AdminApi((total: 2000, analyzed: 1250, failed: 0));
      await _showAdmin(tester, api, locale);
      expect(find.text(locale == 'en' ? 'Lyrics' : 'Songtexte'), findsOneWidget);
      expect(
        find.text(
          locale == 'en'
              ? '1,250 synced, 2,000 plain only, 3,000 none · 13,250 pending'
              : '1.250 mit synchronisiertem Text, 2.000 nur Text, 3.000 ohne · 13.250 noch offen',
        ),
        findsOneWidget,
      );
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).last).value, 0.3375);
      api.lyricsState = (total: 20000, synced: 2000, plainOnly: 2000, instrumental: 500, none: 3000, missing: 12500);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(api.lyricsCalls, 2);
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator).last).value, 0.375);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('admin background lyrics switch saves $locale setting', (tester) async {
      final api = _AdminApi((total: 0, analyzed: 0, failed: 0));
      await _showAdmin(tester, api, locale);
      DefaultTabController.of(tester.element(find.byType(TabBar))).animateTo(5);
      await tester.pumpAndSettle();
      final title = locale == 'en' ? 'Fetch lyrics in the background' : 'Songtexte im Hintergrund laden';
      final toggle = find.widgetWithText(SwitchListTile, title);
      final settingsList = find
          .byWidgetPredicate((widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down)
          .last;
      await tester.scrollUntilVisible(toggle, 400, scrollable: settingsList);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(api.lastPatch, {
        'lyrics': {'background_fetch': false},
      });
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Usenet settings show once it is on and test the connection', (tester) async {
    final api = _AdminApi((total: 0, analyzed: 0, failed: 0));
    await _showAdmin(tester, api, 'en');
    DefaultTabController.of(tester.element(find.byType(TabBar))).animateTo(5);
    await tester.pumpAndSettle();
    final settingsList = find
        .byWidgetPredicate((widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down)
        .last;
    final toggle = find.widgetWithText(SwitchListTile, 'Usenet for albums and ebooks');
    await tester.scrollUntilVisible(toggle, 400, scrollable: settingsList);
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    expect(find.text('SABnzbd address'), findsNothing);
    expect(find.text('Prowlarr API key'), findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(api.lastPatch, {
      'downloads': {'usenet_enabled': true},
    });
    for (final title in ['SABnzbd address', 'SABnzbd API key', 'Prowlarr API key', 'Test connection']) {
      await tester.scrollUntilVisible(find.text(title), 100, scrollable: settingsList);
    }
    // qBittorrent's settings belong to torrents.
    expect(find.text('qBittorrent username'), findsNothing);
    await tester.ensureVisible(find.text('Test connection'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test connection'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No Usenet indexer in Prowlarr'), findsOneWidget);
    expect(find.textContaining('Version 5.2.0'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('thread count and pause times show only with the analysis on', (tester) async {
    final api = _AdminApi((total: 0, analyzed: 0, failed: 0));
    api.vocals = {...api.vocals, 'cpus': 8, 'recommended_threads': 4};
    await _showAdmin(tester, api, 'en');
    DefaultTabController.of(tester.element(find.byType(TabBar))).animateTo(5);
    await tester.pumpAndSettle();
    final settingsList = find
        .byWidgetPredicate((widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down)
        .last;
    final analysis = find.widgetWithText(SwitchListTile, 'Vocal detection for AutoMix');
    await tester.scrollUntilVisible(analysis, 400, scrollable: settingsList);
    expect(find.text('Vocal separation: 4 of 8 threads'), findsNothing);
    expect(find.text('Pause the song analysis at certain times'), findsNothing);

    await tester.ensureVisible(analysis);
    await tester.pumpAndSettle();
    await tester.tap(analysis);
    await tester.pumpAndSettle();
    expect(find.text('Vocal separation: 4 of 8 threads'), findsOneWidget);
    final pause = find.widgetWithText(SwitchListTile, 'Pause the song analysis at certain times');
    await tester.scrollUntilVisible(pause, 200, scrollable: settingsList);
    expect(find.text('Pause from'), findsNothing);
    await tester.ensureVisible(pause);
    await tester.pumpAndSettle();
    await tester.tap(pause);
    await tester.pumpAndSettle();
    expect(api.library['vocal_pause'], isTrue);
    expect(find.text('Pause from'), findsOneWidget);
    expect(find.text('18:00'), findsOneWidget);
    expect(find.text('03:00'), findsOneWidget);

    final slider = find.byType(Slider);
    await tester.scrollUntilVisible(slider, -200, scrollable: settingsList);
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();
    await tester.drag(slider, const Offset(-2000, 0));
    await tester.pumpAndSettle();
    expect(api.library['vocal_threads'], 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty libraries show zero progress', (tester) async {
    final api = _AdminApi((total: 0, analyzed: 0, failed: 0));
    api.lyricsState = (total: 0, synced: 0, plainOnly: 0, instrumental: 0, none: 0, missing: 0);
    await _showAdmin(tester, api, 'en');
    expect(find.text('0 of 0 songs analyzed'), findsOneWidget);
    expect(find.text('0 synced, 0 plain only, 0 none · 0 pending'), findsOneWidget);
    for (final progress in tester.widgetList<LinearProgressIndicator>(find.byType(LinearProgressIndicator))) {
      expect(progress.value, 0);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
