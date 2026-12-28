import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:resonance/core/api.dart';
import 'package:resonance/core/models.dart';
import 'package:resonance/core/session.dart';
import 'package:resonance/l10n/l10n.dart';
import 'package:resonance/reader/epub.dart';
import 'package:resonance/reader/epub_css.dart';
import 'package:resonance/reader/image_size.dart';
import 'package:resonance/reader/layout.dart';
import 'package:resonance/reader/reading.dart';
import 'package:resonance/ui/pages/book_pages.dart';
import 'package:resonance/ui/pages/reader_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

const _css = '''
@charset "utf-8";
@font-face { font-family: X; src: url(x.ttf) }
@media print { p { display: none } }
/* p { font-weight: bold } */
p { margin: 0; text-indent: 1.5em }
.first { text-indent: 0 }
.it { font-style: italic }
.bold, .strong { font-weight: 700 }
p.center { text-align: center }
.gone { display: none }
.gap { margin-top: 2em }
div .deep { font-weight: bold }
''';

String _page(String body, {String head = '<title/><link rel="stylesheet" href="../style%201.css"/>'}) =>
    '<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head>$head</head>'
    '<body>$body</body></html>';

const _one = '''
<h1 id="c1">Eins</h1>
<p class="first">Der   <span class="it">erste</span>
Ab<a id="spot"/>satz<sup><a href="two.xhtml#n1">1</a></sup>&nbsp;mit Trenn\u00ADstrich.</p>
<p class="gone">Versteckt</p>
<p>Zeile<br/>zwei <b>fett</b> und <a href="https://example.com/">Netz</a>.</p>
<p class="gap center">* * *</p>
<img src="../img/bild.png" alt="Ein Bild"/>
<ol start="3"><li>drei</li><li><p>vier</p></li></ol>
<ul><li>Punkt</li></ul>
<hr/>
<blockquote><p>Zitat</p></blockquote>
''';

Uint8List _epub({
  String? two,
  String opf = 'OEBPS/content.opf',
  bool ncx = false,
  Map<String, String> extra = const {},
}) {
  final archive = Archive();
  void add(String name, List<int> bytes) => archive.addFile(ArchiveFile.bytes(name, bytes));
  void text(String name, String value) => add(name, utf8.encode(value));
  text('mimetype', 'application/epub+zip');
  text(
    'META-INF/container.xml',
    '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>'
        '<rootfile full-path="$opf"/></rootfiles></container>',
  );
  text(opf, '''<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Testbuch</dc:title></metadata>
<manifest>
<item id="one" href="text/one.xhtml" media-type="application/xhtml+xml"/>
<item id="two" href="text/two.xhtml" media-type="application/xhtml+xml"/>
<item id="empty" href="text/empty.xhtml" media-type="application/xhtml+xml"/>
<item id="css" href="style%201.css" media-type="text/css"/>
<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
${ncx ? '' : '<item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>'}
</manifest>
<spine toc="ncx"><itemref idref="one"/><itemref idref="empty"/><itemref idref="missing"/><itemref idref="two"/></spine>
</package>''');
  text('OEBPS/style 1.css', _css);
  text('OEBPS/text/one.xhtml', _page(_one));
  text('OEBPS/text/empty.xhtml', _page('<div id="nothing"></div>'));
  text('OEBPS/text/two.xhtml', _page(two ?? '<h1>Zwei</h1><p id="n1">Fußnote</p>'));
  text(
    'OEBPS/nav.xhtml',
    _page(
      '<nav epub:type="landmarks"><ol><li><a href="text/one.xhtml">Falsch</a></li></ol></nav>'
      '<nav epub:type="toc"><ol><li><a href="text/one.xhtml">Teil <i>eins</i></a><ol>'
      '<li><a href="text/one.xhtml#spot">Stelle</a></li></ol></li>'
      '<li><a href="text/two.xhtml">Teil zwei</a></li><li><a href="gibtsnicht.xhtml">Weg</a></li></ol></nav>',
    ),
  );
  text(
    'OEBPS/toc.ncx',
    '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap><navPoint><navLabel><text>N1</text></navLabel>'
        '<content src="text/one.xhtml"/><navPoint><navLabel><text>N1a</text></navLabel>'
        '<content src="text/two.xhtml#n1"/></navPoint></navPoint></navMap></ncx>',
  );
  add('OEBPS/img/bild.png', _png);
  extra.forEach(text);
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

String _long(int paragraphs) => [
  '<h1>Zwei</h1>',
  for (var i = 0; i < paragraphs; i++)
    '<p id="p$i">Absatz $i ${List.generate(20 + i % 7 * 25, (w) => 'wort${(w * 7 + i) % 90}').join(' ')} Ende.</p>',
  '<p id="n1">Fußnote</p>',
].join('\n');

class _Api extends ApiClient {
  _Api({Uint8List? file}) : file = file ?? _epub(two: _long(40)), super('http://test', 'token');
  Uint8List file;
  Map<String, dynamic> progress = {};
  final saved = <Map<String, dynamic>>[];
  Object? error;

  @override
  Future<Uint8List> bookBytes(String id, {void Function(int received, int total)? onProgress}) async => file;

  @override
  Future<Map<String, dynamic>> bookProgress(String id) async => error == null ? progress : throw error!;

  @override
  Future<void> saveBookProgress(String id, Map<String, dynamic> place) async {
    if (error != null) throw error!;
    saved.add(place);
  }

  @override
  Future<dynamic> booksGet(String path, [Map<String, dynamic>? query]) async => {
    'id': 'b',
    'title': 'Titel vom Server',
    'format': 'epub',
  };
}

class _Session extends SessionNotifier {
  _Session(this.initial);
  final SessionState initial;
  @override
  SessionState build() => initial;
  void change(SessionState value) => state = value;
}

SessionState _session({String user = 'u1', bool offline = false}) => SessionState(
  serverUrl: 'http://test',
  token: 'token',
  user: User(
    id: user,
    username: user,
    displayName: user,
    role: 'user',
    accentColor: '#1DB954',
    isDisabled: false,
    createdAt: DateTime(2026),
  ),
  offline: offline,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EPUB', () {
    late EpubBook book;
    setUp(() => book = parseEpub(_epub()));

    test('reading order, blocks and formatting', () {
      expect(book.title, 'Testbuch');
      expect(book.chapters.map((c) => c.path), [
        'OEBPS/text/one.xhtml',
        'OEBPS/text/empty.xhtml',
        'OEBPS/text/two.xhtml',
      ]);
      final blocks = book.chapters.first.blocks;
      final texts = blocks.whereType<TextBlock>().map((b) => b.text).toList();
      expect(texts, [
        'Eins',
        'Der erste Absatz1\u00A0mit Trennstrich.',
        'Zeile\nzwei fett und Netz.',
        '* * *',
        'drei',
        'vier',
        'Punkt',
        'Zitat',
      ]);
      // Offsets run on without gaps.
      var at = 0;
      for (final block in blocks) {
        expect(block.start, at);
        at = block.end;
      }
      expect(book.chapters.first.length, at);

      final [title, first, second, stars, three, four, bullet, quote] = blocks.whereType<TextBlock>().toList();
      expect(title.heading, 1);
      expect(title.runs.single.style.bold, isTrue);
      expect(first.indent, 0);
      expect(first.runs.firstWhere((r) => r.style.italic).text, 'erste');
      final note = first.runs.firstWhere((r) => r.style.href != null);
      expect((note.text, note.style.raise, note.style.href), ('1', 1, 'OEBPS/text/two.xhtml#n1'));
      expect(second.indent, 1.5);
      expect(second.runs.firstWhere((r) => r.style.bold).text, 'fett');
      expect((stars.align, stars.before), (BlockAlign.center, 2));
      expect([three.marker, four.marker, bullet.marker], ['3.', '4.', '•']);
      expect(quote.inset, greaterThan(0));
      final image = blocks.whereType<ImageBlock>().single;
      expect((image.path, image.width, image.alt), ('OEBPS/img/bild.png', 1, 'Ein Bild'));
      expect(blocks.whereType<RuleBlock>(), hasLength(1));
    });

    test('table of contents and links', () {
      expect(book.toc.map((e) => (e.title, e.depth, e.chapter)), [
        ('Teil eins', 0, 0),
        ('Stelle', 1, 0),
        ('Teil zwei', 0, 2),
      ]);
      expect(book.toc[1].offset, 'Eins'.length + 'Der erste Ab'.length);
      expect(book.resolve('OEBPS/text/two.xhtml#n1'), (chapter: 2, offset: 4));
      expect(book.resolve('https://example.com/'), isNull);
      expect(book.entryAt(0, 0)?.title, 'Teil eins');
      expect(book.entryAt(0, 100)?.title, 'Stelle');
      expect(book.entryAt(2, 5)?.title, 'Teil zwei');
      // EPUB 2 has an NCX instead.
      final old = parseEpub(_epub(ncx: true));
      expect(old.toc.map((e) => (e.title, e.depth, e.chapter, e.offset)), [('N1', 0, 0, 0), ('N1a', 1, 2, 4)]);
    });

    test('percentages lead back to their place', () {
      expect(book.percentage(0, 0), 0);
      for (final (chapter, offset) in [(0, 0), (0, 17), (2, 0), (2, 5)]) {
        final place = book.placeAt(book.percentage(chapter, offset) + 1e-9);
        expect(place, (chapter: chapter, offset: offset));
      }
      expect(book.placeAt(1).chapter, 2);
      expect(book.clamp(9, 9), (chapter: 2, offset: 0));
      expect(book.clamp(0, 99999), (chapter: 0, offset: book.chapters.first.length - 1));
    });

    test('broken and protected files', () {
      expect(() => parseEpub(Uint8List.fromList([1, 2, 3])), throwsA(isA<EpubException>()));
      expect(() => parseEpub(_epub(opf: 'woanders.opf')), throwsA(isA<EpubException>()));
      String encryption(String algorithm) =>
          '<encryption><EncryptedData><EncryptionMethod Algorithm="$algorithm"/></EncryptedData></encryption>';
      expect(
        () => parseEpub(
          _epub(extra: {'META-INF/encryption.xml': encryption('http://www.w3.org/2001/04/xmlenc#aes128-cbc')}),
        ),
        throwsA(isA<EpubException>().having((e) => e.encrypted, 'encrypted', isTrue)),
      );
      // Only the fonts are obfuscated.
      expect(
        parseEpub(_epub(extra: {'META-INF/encryption.xml': encryption('http://www.idpf.org/2008/embedding')})).chapters,
        hasLength(3),
      );
    });

    test('paths, text encodings and image sizes', () {
      expect(resolveHref('OEBPS/text/a.xhtml', '../img/x%20y.png'), 'OEBPS/img/x y.png');
      expect(resolveHref('OEBPS/text/a.xhtml', '#n'), 'OEBPS/text/a.xhtml#n');
      expect(resolveHref('a.xhtml', 'b.xhtml#n'), 'b.xhtml#n');
      expect(resolveHref('a.xhtml', 'mailto:x@y'), 'mailto:x@y');
      expect(decodeText(Uint8List.fromList([0xFF, 0xFE, 0x41, 0, 0xE4, 0])), 'Aä');
      expect(decodeText(latin1.encode('<?xml version="1.0" encoding="ISO-8859-1"?>ä')), endsWith('ä'));
      expect(imageSize(_png), (width: 1.0, height: 1.0));
      expect(
        imageSize(
          Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC2, 0, 11, 8, 0, 50, 1, 0, 3, 0, 0, 0]),
        ),
        (width: 256.0, height: 50.0),
      );
      expect(imageSize(Uint8List(3)), isNull);
      expect(ElementCss.length('1.5em'), 1.5);
      expect(ElementCss.length('auto'), isNull);
    });
  });

  group('pages', () {
    for (final (size, font, justify) in [
      (const Size(320, 560), 18.0, false),
      (const Size(500, 700), 14.0, true),
      (const Size(200, 90), 40.0, false),
    ]) {
      test('$size at $font hold the whole chapter', () async {
        final chapter = parseEpub(_epub(two: _long(40))).chapters.last;
        final layout = (await layoutChapter(
          chapter,
          PageStyle(size: size, fontSize: font, justify: justify),
          ReaderTheme.dark,
        ))!;
        addTearDown(layout.dispose);
        expect(layout.pages.length, greaterThan(5));
        expect(layout.pages.first.start, 0);
        final all = chapter.blocks.whereType<TextBlock>().map((b) => b.text).join();
        final shown = [for (var i = 0; i < layout.pages.length; i++) layout.textOf(i)].join().replaceAll('\n', '');
        expect(shown, all);
        for (final (i, page) in layout.pages.indexed) {
          expect(layout.pageAt(page.start), i);
          expect(layout.endOf(i), greaterThan(page.start));
          for (final part in page.parts) {
            // A single line may be taller than a tiny window.
            if (size.height > 100) expect(part.y + part.bottom - part.top, lessThanOrEqualTo(size.height + 1));
          }
        }
      });
    }

    test('a new layout for other settings can be stopped', () async {
      final chapter = parseEpub(_epub(two: _long(400))).chapters.last;
      expect(
        await layoutChapter(chapter, const PageStyle(size: Size(300, 500)), ReaderTheme.dark, cancelled: () => true),
        isNull,
      );
    });
  });

  group('places', () {
    late SharedPreferences prefs;
    late _Api api;
    late _Session session;
    late ProviderContainer container;
    final noon = DateTime.utc(2026, 12, 28, 12);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      api = _Api();
      session = _Session(_session());
      container = ProviderContainer(
        overrides: [
          prefsProvider.overrideWithValue(prefs),
          apiProvider.overrideWithValue(api),
          sessionProvider.overrideWith(() => session),
        ],
      );
      addTearDown(container.dispose);
      container.read(sessionProvider);
    });

    test('the newest one counts', () async {
      final places = container.read(readingProvider);
      expect(await places.load('b'), isNull);
      await places.save('b', ReadingPlace(chapter: 2, offset: 7, percentage: 0.5, at: noon));
      expect(api.saved.single, containsPair('chapter', 2));
      expect(api.saved.single['updated_at'], noon.toIso8601String());
      expect(places.local('b')!.pending, isFalse);
      api.progress = {'chapter': 1, 'offset': 3, 'percentage': 0.2, 'updated_at': '2026-12-28T11:00:00Z'};
      expect((await places.load('b'))!.chapter, 2);
      api.progress = {'chapter': null, 'offset': null, 'percentage': 0.8, 'updated_at': '2026-12-28T13:00:00Z'};
      final further = (await places.load('b'))!;
      expect((further.chapter, further.percentage), (null, 0.8));
      api.error = ApiException('down');
      expect((await places.load('b'))!.chapter, 2);
    });

    test('reading offline is sent later, for its own account only', () async {
      final places = container.read(readingProvider);
      session.change(_session(offline: true));
      await places.save('b', ReadingPlace(chapter: 1, percentage: 0.1, at: noon));
      expect(api.saved, isEmpty);
      expect(places.local('b')!.pending, isTrue);
      session.change(_session(user: 'u2'));
      await places.flush();
      expect(api.saved, isEmpty);
      expect(places.local('b'), isNull);
      session.change(_session());
      api.error = ApiException('down', 502);
      await places.flush();
      expect(places.local('b')!.pending, isTrue);
      api.error = null;
      await places.flush();
      expect(api.saved, hasLength(1));
      await places.flush();
      expect(api.saved, hasLength(1));
      // Deleted meanwhile: not tried forever.
      api.error = ApiException('gone', 404);
      await places.save('b', ReadingPlace(chapter: 1, percentage: 0.1, at: noon));
      expect(places.local('b')!.pending, isFalse);
    });
  });

  group('reader', () {
    late SharedPreferences prefs;
    late _Api api;

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> open(WidgetTester tester, {Size size = const Size(400, 800), bool fresh = true}) async {
      if (fresh) SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            prefsProvider.overrideWithValue(prefs),
            apiProvider.overrideWithValue(api),
            sessionProvider.overrideWith(() => _Session(_session())),
          ],
          child: const MaterialApp(
            locale: Locale('de'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ReaderPage(id: 'b'),
          ),
        ),
      );
      await settle(tester);
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    }

    /// Text on the visible pages.
    String shown(WidgetTester tester) => tester
        .widgetList<Semantics>(find.descendant(of: find.byType(ReaderPage), matching: find.byType(Semantics)))
        .where((s) => s.child is RepaintBoundary)
        .map((s) => s.properties.label)
        .join('|');

    setUp(() => api = _Api());

    testWidgets('turns pages by tap, swipe, key and wheel and comes back to the place', (tester) async {
      await open(tester);
      expect(shown(tester), startsWith('Eins'));
      await tester.tapAt(const Offset(380, 400));
      await settle(tester);
      expect(shown(tester), startsWith('Zwei'));
      await tester.fling(find.byType(ReaderPage), const Offset(-200, 0), 1000);
      await settle(tester);
      final third = shown(tester);
      expect(third, isNot(startsWith('Zwei')));
      // Not far enough: snaps back.
      await tester.timedDragFrom(const Offset(200, 400), const Offset(-60, 0), const Duration(milliseconds: 600));
      await settle(tester);
      expect(shown(tester), third);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await settle(tester);
      final fourth = shown(tester);
      expect(fourth, isNot(third));
      await tester.tapAt(const Offset(10, 400));
      await settle(tester);
      expect(shown(tester), third);
      final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(const Offset(200, 400));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 100)));
      await settle(tester);
      expect(shown(tester), fourth);
      await close(tester);
      expect(api.saved.last, containsPair('chapter', 2));
      expect(api.saved.last['percentage'], inExclusiveRange(0, 1));

      await open(tester, fresh: false);
      expect(shown(tester), fourth);
      await close(tester);
    });

    testWidgets('keeps the words when the size changes, two pages side by side', (tester) async {
      api.progress = {'chapter': 2, 'offset': 3000, 'percentage': 0.3, 'updated_at': '2026-12-28T13:00:00Z'};
      await open(tester);
      final before = shown(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(ReaderPage)));
      final settings = container.read(readerSettingsProvider.notifier);
      settings.set(const ReaderSettings(fontSize: 30, theme: ReaderTheme.sepia));
      await settle(tester);
      expect(shown(tester), isNot(before));
      settings.set(const ReaderSettings());
      await settle(tester);
      expect(shown(tester), before);
      expect(prefs.getString('reader.settings'), contains('"font_size":18'));
      tester.view.physicalSize = const Size(1400, 800);
      await tester.pump();
      await settle(tester);
      expect(shown(tester).split('|'), hasLength(2));
      await close(tester);
      expect(api.saved, isEmpty, reason: 'looking at a book is not reading on');
    });

    testWidgets('continues where KOReader stopped', (tester) async {
      api.progress = {'chapter': null, 'offset': null, 'percentage': 0.5, 'updated_at': '2026-12-28T13:00:00Z'};
      await open(tester);
      final book = parseEpub(api.file);
      final place = book.placeAt(0.5);
      final block = book.chapters[place.chapter].blocks.firstWhere((b) => b.end > place.offset) as TextBlock;
      final word = block.text.substring(place.offset - block.start).split(' ')[1];
      expect(shown(tester), contains(word));
      await close(tester);
    });

    testWidgets('contents, footnote and the way back', (tester) async {
      await open(tester);
      await tester.tapAt(const Offset(200, 700));
      await settle(tester);
      expect(find.text('Titel vom Server'), findsWidgets);
      expect(find.textContaining('Letzte Seite im Kapitel'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.toc));
      await settle(tester);
      await tester.tap(find.text('Teil zwei'));
      await settle(tester);
      expect(shown(tester), startsWith('Zwei'));
      await tester.tap(find.text('Zurück zu 0 %'));
      await settle(tester);
      expect(shown(tester), startsWith('Eins'));
      expect(find.byType(ActionChip), findsNothing);
      await close(tester);
    });

    testWidgets('the page of a book leads into it', (tester) async {
      final place = parseEpub(api.file).placeAt(0.347);
      api.progress = {
        'chapter': place.chapter,
        'offset': place.offset,
        'percentage': 0.347,
        'updated_at': '2026-12-28T13:00:00Z',
      };
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      final router = GoRouter(
        initialLocation: '/books/item/b',
        routes: [
          GoRoute(
            path: '/books/item/:id',
            builder: (_, s) => BookPage(id: s.pathParameters['id']!),
          ),
          GoRoute(
            path: '/read/:id',
            builder: (_, s) => ReaderPage(id: s.pathParameters['id']!),
          ),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            prefsProvider.overrideWithValue(prefs),
            apiProvider.overrideWithValue(api),
            sessionProvider.overrideWith(() => _Session(_session())),
          ],
          child: MaterialApp.router(
            locale: const Locale('de'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.text('Weiterlesen (34 %)'));
      await settle(tester);
      expect(find.byType(ReaderPage), findsOneWidget);
      for (var i = 0; i < 3; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await settle(tester);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byType(ReaderPage), findsNothing);
      final percent = (api.saved.last['percentage'] * 100).floor();
      expect(percent, greaterThan(34));
      expect(find.text('Weiterlesen ($percent %)'), findsOneWidget);
      await close(tester);
    });

    testWidgets('says why a book cannot be shown', (tester) async {
      api.file = Uint8List.fromList([1, 2, 3]);
      await open(tester);
      expect(find.text('Dieses E-Book lässt sich hier nicht anzeigen.'), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);
      await close(tester);
    });
  });
}
