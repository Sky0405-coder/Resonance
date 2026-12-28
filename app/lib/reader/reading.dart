import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/api.dart';
import '../core/books.dart';
import '../core/session.dart';
import 'layout.dart';

// Reader settings and the place in every book, on the device and on the server.

@immutable
class ReaderSettings {
  const ReaderSettings({
    this.theme = ReaderTheme.dark,
    this.fontSize = 18,
    this.lineHeight = 1.5,
    this.margin = 1,
    this.serif = true,
    this.justify = false,
  });

  static const minFontSize = 12.0;
  static const maxFontSize = 40.0;

  /// Multiples of the usual line distance.
  static const lineHeights = [1.3, 1.5, 1.75];

  final ReaderTheme theme;
  final double fontSize;
  final double lineHeight;

  /// 0 narrow, 1 normal, 2 wide.
  final int margin;
  final bool serif;
  final bool justify;

  ReaderSettings copyWith({
    ReaderTheme? theme,
    double? fontSize,
    double? lineHeight,
    int? margin,
    bool? serif,
    bool? justify,
  }) => ReaderSettings(
    theme: theme ?? this.theme,
    fontSize: fontSize ?? this.fontSize,
    lineHeight: lineHeight ?? this.lineHeight,
    margin: margin ?? this.margin,
    serif: serif ?? this.serif,
    justify: justify ?? this.justify,
  );

  factory ReaderSettings.fromJson(Map<String, dynamic> j) => ReaderSettings(
    theme: ReaderTheme.values.asNameMap()[j['theme']] ?? ReaderTheme.dark,
    fontSize: ((j['font_size'] as num?)?.toDouble() ?? 18).clamp(minFontSize, maxFontSize),
    lineHeight: ((j['line_height'] as num?)?.toDouble() ?? 1.5).clamp(1.0, 2.5),
    margin: ((j['margin'] as num?)?.toInt() ?? 1).clamp(0, 2),
    serif: j['serif'] ?? true,
    justify: j['justify'] ?? false,
  );

  Map<String, dynamic> toJson() => {
    'theme': theme.name,
    'font_size': fontSize,
    'line_height': lineHeight,
    'margin': margin,
    'serif': serif,
    'justify': justify,
  };
}

final readerSettingsProvider = NotifierProvider<ReaderSettingsNotifier, ReaderSettings>(ReaderSettingsNotifier.new);

class ReaderSettingsNotifier extends Notifier<ReaderSettings> {
  static const _key = 'reader.settings';

  @override
  ReaderSettings build() {
    try {
      final saved = ref.read(prefsProvider).getString(_key);
      if (saved != null) return ReaderSettings.fromJson(jsonDecode(saved));
    } catch (_) {
      // Unreadable settings start over.
    }
    return const ReaderSettings();
  }

  void set(ReaderSettings settings) {
    state = settings;
    ref.read(prefsProvider).setString(_key, jsonEncode(settings.toJson())).ignore();
  }
}

/// A place in a book. Without a chapter only the percentage is known (from KOReader).
class ReadingPlace {
  const ReadingPlace({this.chapter, this.offset = 0, required this.percentage, required this.at, this.pending = false});
  final int? chapter;
  final int offset;
  final double percentage;
  final DateTime at;

  /// The server does not know it yet.
  final bool pending;

  static ReadingPlace? fromJson(Map<String, dynamic> j) {
    final at = DateTime.tryParse('${j['updated_at']}');
    if (at == null) return null;
    return ReadingPlace(
      chapter: j['chapter'],
      offset: j['offset'] ?? 0,
      percentage: (j['percentage'] as num?)?.toDouble() ?? 0,
      at: at.toUtc(),
      pending: j['pending'] ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
    'chapter': chapter,
    'offset': offset,
    'percentage': percentage,
    'updated_at': at.toIso8601String(),
  };
}

final readingProvider = Provider<ReadingPlaces>(ReadingPlaces.new);

/// The books being read, last read first, for "Continue reading".
final readingBooksProvider = FutureProvider.autoDispose<List<({Book book, double percentage})>>((ref) async {
  final rows = await ref.watch(apiProvider).booksGet('/library/reading');
  return [
    for (final row in rows)
      (book: Book.fromJson(Map<String, dynamic>.from(row['book'])), percentage: (row['percentage'] as num).toDouble()),
  ];
});

/// The place in one book as the server knows it, for the book's page.
final bookPlaceProvider = FutureProvider.autoDispose.family<ReadingPlace?, String>(
  (ref, id) => ref.watch(readingProvider).load(id),
);

class ReadingPlaces {
  ReadingPlaces(this._ref);
  final Ref _ref;
  Future<void>? _flushing;

  // Several accounts can use one device.
  String get _prefix => 'reader.place.${_ref.read(sessionProvider).user?.id}.';

  ReadingPlace? local(String id) {
    try {
      final saved = _ref.read(prefsProvider).getString('$_prefix$id');
      return saved == null ? null : ReadingPlace.fromJson(jsonDecode(saved));
    } catch (_) {
      return null;
    }
  }

  void _store(String id, ReadingPlace place, {required bool pending}) =>
      _ref.read(prefsProvider).setString('$_prefix$id', jsonEncode({...place.toJson(), 'pending': pending})).ignore();

  /// The newest place: read here, on another device or in KOReader.
  Future<ReadingPlace?> load(String id) async {
    final here = local(id);
    if (_ref.read(sessionProvider).offline) return here;
    try {
      final there = ReadingPlace.fromJson(
        await _ref.read(apiProvider).bookProgress(id).timeout(const Duration(seconds: 5)),
      );
      return there != null && (here == null || there.at.isAfter(here.at)) ? there : here;
    } catch (_) {
      return here;
    }
  }

  /// Remembers a place at once and tells the server, now or when it can be reached again.
  Future<void> save(String id, ReadingPlace place) {
    _store(id, place, pending: true);
    return flush();
  }

  /// Sends what the server does not know yet.
  Future<void> flush() async {
    // A place saved while sending goes out right after.
    while (_flushing != null) {
      await _flushing;
    }
    await (_flushing = _flush().whenComplete(() => _flushing = null));
  }

  Future<void> _flush() async {
    final session = _ref.read(sessionProvider);
    if (!session.loggedIn || session.offline) return;
    final prefix = _prefix;
    for (final key in _ref.read(prefsProvider).getKeys().where((k) => k.startsWith(prefix)).toList()) {
      final id = key.substring(prefix.length);
      final place = local(id);
      if (place == null || !place.pending) continue;
      try {
        await _ref.read(apiProvider).saveBookProgress(id, {...place.toJson(), 'device': deviceName});
        if (local(id)?.at == place.at) _store(id, place, pending: false);
      } on ApiException catch (e) {
        // The book is gone; anything else stays pending until the next time.
        if (e.statusCode == 404) _store(id, place, pending: false);
      }
    }
  }
}
