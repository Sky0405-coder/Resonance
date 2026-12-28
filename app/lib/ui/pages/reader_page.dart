import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/books.dart';
import '../../core/session.dart';
import '../../l10n/l10n.dart';
import '../../offline/media_downloads.dart';
import '../../reader/epub.dart';
import '../../reader/layout.dart';
import '../../reader/reading.dart';
import '../tv/tv_focusable.dart';
import '../widgets/media_download.dart';

/// Opens a book in the reader; the pages below then show the new place.
Future<void> openReader(BuildContext context, WidgetRef ref, String id) async {
  final container = ProviderScope.containerOf(context, listen: false);
  await context.push('/read/$id');
  container.invalidate(bookPlaceProvider(id));
  await container.read(readingProvider).flush();
  container.invalidate(readingBooksProvider);
}

/// The ebook reader (EPUB). Needs no server when the book is on the device.
class ReaderPage extends ConsumerStatefulWidget {
  const ReaderPage({super.key, required this.id});
  final String id;

  @override
  ConsumerState<ReaderPage> createState() => _ReaderPageState();
}

typedef _Place = ({int chapter, int offset});

/// One screen: the first of its pages (two side by side on wide windows) in a laid-out chapter.
typedef _Spread = ({ChapterLayout layout, int page});

class _ReaderPageState extends ConsumerState<ReaderPage> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final _places = ref.read(readingProvider);

  EpubBook? _book;
  EpubFiles? _files;
  Object? _error;
  double? _progress;
  String _title = '';

  /// Where the reader is. The offset stays that of the last page turn, so changing the font size back and forth ends
  /// at the same words.
  _Place _place = (chapter: 0, offset: 0);
  _Place? _jumpedFrom;

  // Finished layouts of the current chapter and its neighbours.
  final _layouts = <int, ChapterLayout>{};
  final _running = <int, Future<ChapterLayout?>>{};
  PageStyle? _style;
  ReaderTheme? _theme;
  int _generation = 0;
  int _columns = 1;

  /// How far the page is turned: -1 to the previous one … 1 to the next one.
  late final _turn = AnimationController(vsync: this, lowerBound: -1, upperBound: 1, value: 0);
  bool _turning = false;

  final _focus = FocusNode(debugLabel: 'reader page');
  final _toolbar = FocusScopeNode(debugLabel: 'reader toolbar');
  bool _chrome = false;
  EdgeInsets _padding = EdgeInsets.zero;
  double _wheel = 0;
  Timer? _saving;
  bool _unsaved = false;
  double? _slider;
  final _images = <String, Uint8List?>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fullscreen(true);
    _load();
  }

  @override
  void dispose() {
    _generation++;
    _saveNow();
    WidgetsBinding.instance.removeObserver(this);
    _fullscreen(false);
    _turn.dispose();
    _focus.dispose();
    _toolbar.dispose();
    for (final layout in _layouts.values) {
      layout.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _saveNow();
  }

  bool get _mobile =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

  /// Hides the system bars and keeps the screen on.
  void _fullscreen(bool on) {
    if (!_mobile) return;
    SystemChrome.setEnabledSystemUIMode(on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge).ignore();
    if (defaultTargetPlatform == TargetPlatform.android) {
      const MethodChannel('resonance/device').invokeMethod<void>('keepScreenOn', on).ignore();
    }
  }

  // --- loading -------------------------------------------------------------------------------------------------------

  Future<void> _load() async {
    setState(() {
      _error = null;
      _progress = null;
    });
    try {
      final downloads = ref.read(mediaDownloadsProvider);
      final local = downloads.ready('ebook', widget.id);
      final place = _places.load(widget.id);
      if (local != null) {
        _title = local.title;
      } else {
        unawaited(
          ref.read(bookProvider(widget.id).future).then<void>((book) {
            if (mounted) setState(() => _title = book.title);
          }, onError: (Object _) {}),
        );
      }
      final bytes = local != null
          ? await File(downloads.filePath(local, 0)).readAsBytes()
          : await ref
                .read(apiProvider)
                .bookBytes(
                  widget.id,
                  onProgress: (received, total) {
                    if (mounted && total > 0) setState(() => _progress = received / total);
                  },
                );
      final book = await compute(parseEpub, bytes, debugLabel: 'epub');
      final saved = await place;
      if (!mounted) return;
      setState(() {
        _book = book;
        _files = EpubFiles(bytes);
        if (_title.isEmpty) _title = book.title;
        if (saved != null) {
          _place = saved.chapter != null ? book.clamp(saved.chapter!, saved.offset) : book.placeAt(saved.percentage);
        }
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  // --- layout --------------------------------------------------------------------------------------------------------

  /// Called on every build with the current window and settings.
  void _useStyle(PageStyle style, ReaderTheme theme, int columns) {
    if (_style == style && _theme == theme && _columns == columns) return;
    final columnsOnly = _style == style && _theme == theme;
    _style = style;
    _theme = theme;
    _columns = columns;
    if (columnsOnly) return;
    _generation++;
    _running.clear();
    // The old pages stay visible until the new ones are ready.
    scheduleMicrotask(_layoutAround);
  }

  Future<ChapterLayout?> _layout(int chapter) {
    final ready = _layouts[chapter];
    if (ready != null && ready.style == _style && ready.theme == _theme) return Future.value(ready);
    return _running[chapter] ??= () async {
      final generation = _generation;
      final layout = await layoutChapter(
        _book!.chapters[chapter],
        _style!,
        _theme!,
        cancelled: () => generation != _generation,
      );
      if (layout == null) return null;
      if (!mounted || generation != _generation) {
        layout.dispose();
        return null;
      }
      final old = _layouts[chapter];
      setState(() => _layouts[chapter] = layout);
      _retire([?old]);
      _running.remove(chapter)?.ignore();
      return layout;
    }();
  }

  /// Frees layouts once no frame draws them any more.
  void _retire(Iterable<ChapterLayout> layouts) {
    final gone = layouts.toList();
    if (gone.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final layout in gone) {
        layout.dispose();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// The current chapter first, then its neighbours, so turning into them does not wait.
  Future<void> _layoutAround() async {
    final book = _book;
    if (!mounted || book == null || _style == null) return;
    final chapter = _place.chapter;
    final wanted = {chapter, ?_neighbour(chapter, 1), ?_neighbour(chapter, -1)};
    for (final index in wanted) {
      if (await _layout(index) == null || _place.chapter != chapter) return;
    }
    if (!mounted) return;
    final far = _layouts.keys.where((c) => !wanted.contains(c)).toList();
    _retire([for (final c in far) _layouts.remove(c)!]);
  }

  /// The next chapter with something in it.
  int? _neighbour(int chapter, int direction) {
    final chapters = _book!.chapters;
    for (var c = chapter + direction; c >= 0 && c < chapters.length; c += direction) {
      if (chapters[c].length > 0) return c;
    }
    return null;
  }

  _Spread? get _current {
    final layout = _layouts[_place.chapter];
    if (layout == null) return null;
    final page = layout.pageAt(_place.offset);
    return (layout: layout, page: page - page % _columns);
  }

  /// The spread before (-1) or after (1) the current one: null at the ends of the book, and while its chapter is not
  /// laid out yet.
  _Spread? _beside(int direction) {
    final current = _current;
    if (current == null) return null;
    final page = current.page + direction * _columns;
    if (page >= 0 && page < current.layout.pages.length) return (layout: current.layout, page: page);
    final chapter = _neighbour(_place.chapter, direction);
    final layout = chapter == null ? null : _layouts[chapter];
    if (layout == null) return null;
    final last = layout.pages.length - 1;
    return (layout: layout, page: direction > 0 ? 0 : last - last % _columns);
  }

  // --- turning pages -------------------------------------------------------------------------------------------------

  Future<void> _step(int direction, {bool animated = true}) async {
    if (_book == null || _current == null) return;
    // A second tap during the animation finishes the first turn at once.
    if (_turning) _finishTurn(_turn.value > 0 ? 1 : -1);
    var target = _beside(direction);
    if (target == null) {
      final chapter = _neighbour(_place.chapter, direction);
      if (chapter == null || await _layout(chapter) == null || !mounted) return;
      target = _beside(direction);
      if (target == null) return;
    }
    if (!animated || MediaQuery.disableAnimationsOf(context)) {
      _show(target);
      return;
    }
    await _finishAnimated(direction);
  }

  Future<void> _finishAnimated(int direction) async {
    _turning = true;
    try {
      await _turn
          .animateTo(direction.toDouble(), duration: const Duration(milliseconds: 220), curve: Curves.easeOutCubic)
          .orCancel;
    } on TickerCanceled {
      return;
    }
    if (_turning) _finishTurn(direction);
  }

  void _finishTurn(int direction) {
    _turning = false;
    final target = direction == 0 ? null : _beside(direction);
    _turn.value = 0;
    if (target != null) _show(target);
  }

  void _show(_Spread spread) {
    final chapter = _book!.chapters.indexOf(spread.layout.chapter);
    setState(() {
      _place = (chapter: chapter, offset: spread.layout.pages[spread.page].start);
      _jumpedFrom = null;
    });
    _changed();
  }

  /// To a place elsewhere in the book, with a way back.
  void _jump(_Place place) {
    final from = _place;
    setState(() {
      _place = place;
      _jumpedFrom = from;
    });
    _changed();
  }

  void _changed() {
    unawaited(_layoutAround());
    _unsaved = true;
    _saving?.cancel();
    _saving = Timer(const Duration(seconds: 2), _saveNow);
  }

  void _dragUpdate(DragUpdateDetails details) {
    if (_turning) _finishTurn(_turn.value > 0 ? 1 : -1);
    final width = context.size?.width ?? 1;
    final value = _turn.value - details.primaryDelta! / width * _readingDirection;
    // At the ends of the book the page only gives a little.
    final open = _beside(value > 0 ? 1 : -1) != null;
    _turn.value = open ? value : value.clamp(-0.08, 0.08);
  }

  void _dragEnd(DragEndDetails details) {
    final speed = -(details.primaryVelocity ?? 0) * _readingDirection;
    final value = _turn.value;
    final direction = value.abs() < 0.02
        ? 0
        : speed.abs() > 300
        ? (speed.sign == value.sign ? value.sign.toInt() : 0)
        : value.abs() > 0.35
        ? value.sign.toInt()
        : 0;
    if (direction != 0 && _beside(direction) != null) {
      unawaited(_finishAnimated(direction));
    } else {
      _turn.animateTo(0, duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
    }
  }

  /// 1 when pages go from left to right, -1 for books read the other way round.
  int get _readingDirection => (_book?.rightToLeft ?? false) ? -1 : 1;

  // --- remembering the place ------------------------------------------------------------------------------------------

  double get _percentage {
    final book = _book;
    final spread = _current;
    if (book == null) return 0;
    // The last page counts as read to the end.
    if (spread != null &&
        spread.page + _columns >= spread.layout.pages.length &&
        _neighbour(_place.chapter, 1) == null) {
      return 1;
    }
    return book.percentage(_place.chapter, _place.offset);
  }

  void _saveNow() {
    _saving?.cancel();
    if (!_unsaved || _book == null) return;
    _unsaved = false;
    unawaited(
      _places.save(
        widget.id,
        ReadingPlace(
          chapter: _place.chapter,
          offset: _place.offset,
          percentage: _percentage,
          at: DateTime.now().toUtc(),
        ),
      ),
    );
  }

  // --- input ----------------------------------------------------------------------------------------------------------

  void _tap(Offset position, Size size, EdgeInsets inset, double gap) {
    final spread = _current;
    if (spread != null) {
      // Which of the pages, and where on it.
      final width = spread.layout.style.size.width;
      for (var column = 0; column < _columns && spread.page + column < spread.layout.pages.length; column++) {
        final page = spread.layout.pages[spread.page + column];
        final point = position - Offset(inset.left + column * (width + gap), inset.top);
        if (point.dx < -12 || point.dx > width + 12) continue;
        final href = spread.layout.linkAt(page, point);
        if (href != null) return _open(href);
        final image = spread.layout.imageAt(page, point);
        if (image != null && image.width > 200 && position.dx > size.width * 0.25 && position.dx < size.width * 0.75) {
          return _zoom(image);
        }
      }
    }
    final x = position.dx / size.width;
    if (_chrome || (x > 0.3 && x < 0.7)) {
      _toggleChrome();
    } else {
      _step((x < 0.5 ? -1 : 1) * _readingDirection);
    }
  }

  void _open(String href) {
    final place = _book!.resolve(href);
    if (place != null) return _jump(place);
    final uri = Uri.tryParse(href);
    if (uri != null && const {'http', 'https', 'mailto'}.contains(uri.scheme)) {
      launchUrl(uri, mode: LaunchMode.externalApplication).ignore();
    }
  }

  void _toggleChrome({bool focus = false}) {
    setState(() => _chrome = !_chrome);
    if (_chrome && focus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _toolbar.requestFocus();
      });
    } else if (!_chrome) {
      _focus.requestFocus();
    }
  }

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    // With these the arrows belong to the player.
    if (keys.isControlPressed || keys.isShiftPressed || keys.isMetaPressed || keys.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final repeat = event is KeyRepeatEvent;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowRight:
        _step(_readingDirection, animated: !repeat);
      case LogicalKeyboardKey.arrowLeft:
        _step(-_readingDirection, animated: !repeat);
      case LogicalKeyboardKey.pageDown:
        _step(1, animated: !repeat);
      case LogicalKeyboardKey.pageUp:
        _step(-1, animated: !repeat);
      case LogicalKeyboardKey.arrowUp || LogicalKeyboardKey.arrowDown || LogicalKeyboardKey.contextMenu:
        _toggleChrome(focus: true);
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.select || LogicalKeyboardKey.numpadEnter:
        _toggleChrome(focus: true);
      case LogicalKeyboardKey.escape:
        Navigator.of(context).maybePop();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _scroll(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    // A trackpad sends many small steps; one page per notch of a wheel.
    _wheel += event.scrollDelta.dy + event.scrollDelta.dx;
    if (_wheel.abs() < 60) return;
    final direction = _wheel > 0 ? 1 : -1;
    _wheel = 0;
    if (!_turning) _step(direction);
  }

  // --- dialogs ---------------------------------------------------------------------------------------------------------

  Uint8List? _image(String path) => _images.putIfAbsent(path, () => _files?.read(path));

  void _zoom(ImageBlock image) {
    final bytes = _image(image.path);
    if (bytes == null) return;
    showDialog<void>(
      context: context,
      builder: (dialog) => GestureDetector(
        onTap: () => Navigator.pop(dialog),
        child: InteractiveViewer(
          maxScale: 6,
          child: Center(child: Image.memory(bytes, semanticLabel: image.alt)),
        ),
      ),
    );
  }

  Future<void> _contents() async {
    final book = _book!;
    final current = book.entryAt(_place.chapter, _place.offset);
    final entry = await showModalBottomSheet<TocEntry>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: BoxConstraints(maxWidth: 640, maxHeight: MediaQuery.sizeOf(context).height * 0.85),
      builder: (sheet) => _ContentsSheet(book: book, current: current),
    );
    if (entry != null && mounted) {
      setState(() => _chrome = false);
      _jump((chapter: entry.chapter, offset: entry.offset));
      _focus.requestFocus();
    }
  }

  Future<void> _appearance() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    // The page stays visible to judge the change.
    barrierColor: Colors.transparent,
    constraints: const BoxConstraints(maxWidth: 520),
    builder: (_) => const _AppearanceSheet(),
  );

  // --- building --------------------------------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(readerSettingsProvider);
    final theme = settings.theme;
    // The system bars come and go; the text must not move with them.
    final padding = MediaQuery.viewPaddingOf(context);
    _padding = EdgeInsets.fromLTRB(
      padding.left,
      math.max(_padding.top, padding.top),
      padding.right,
      math.max(_padding.bottom, padding.bottom),
    );
    return PopScope(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _saveNow();
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: theme.isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
        child: Material(
          color: theme.background,
          child: _error != null
              ? _failure(theme)
              : _book == null
              ? _loading(theme)
              : LayoutBuilder(builder: (context, constraints) => _reader(constraints.biggest, settings)),
        ),
      ),
    );
  }

  Widget _loading(ReaderTheme theme) => Stack(
    children: [
      Center(
        child: CircularProgressIndicator(value: _progress, color: theme.muted),
      ),
      Positioned(
        top: _padding.top + 4,
        left: 4,
        child: BackButton(color: theme.muted),
      ),
    ],
  );

  Widget _failure(ReaderTheme theme) {
    final error = _error;
    final downloads = ref.read(mediaDownloadsProvider);
    final local = downloads.ready('ebook', widget.id);
    return Stack(
      children: [
        Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.menu_book, size: 48, color: theme.muted),
                const SizedBox(height: 16),
                Text(
                  error is EpubException
                      ? (error.encrypted ? context.l10n.readerEncrypted : context.l10n.readerFailed)
                      : '$error',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: theme.text),
                ),
                const SizedBox(height: 16),
                if (error is! EpubException)
                  FilledButton(onPressed: _load, child: Text(context.l10n.commonRetry))
                else if (local != null)
                  FilledButton(
                    onPressed: () => openEbookFile(context, downloads.filePath(local, 0)),
                    child: Text(context.l10n.readerOpenExternal),
                  ),
              ],
            ),
          ),
        ),
        Positioned(
          top: _padding.top + 4,
          left: 4,
          child: BackButton(color: theme.muted),
        ),
      ],
    );
  }

  Widget _reader(Size size, ReaderSettings settings) {
    final theme = settings.theme;
    final columns = size.width >= 1000 && size.width > size.height * 1.1 ? 2 : 1;
    const gap = 64.0;
    final margin = const [16.0, 28.0, 52.0][settings.margin];
    final room = size.width - _padding.horizontal - 2 * margin - (columns - 1) * gap;
    // Longer lines than this are hard to follow.
    final width = math.max(80.0, math.min(room / columns, settings.fontSize * const [44, 38, 32][settings.margin]));
    final top = _padding.top + 36;
    final height = math.max(80.0, size.height - top - _padding.bottom - 40);
    _useStyle(
      PageStyle(
        size: Size(width, height),
        fontSize: settings.fontSize,
        lineHeight: settings.lineHeight,
        serif: settings.serif,
        justify: settings.justify,
        direction: _book!.rightToLeft ? TextDirection.rtl : TextDirection.ltr,
      ),
      theme,
      columns,
    );
    final left = (size.width - columns * width - (columns - 1) * gap) / 2;
    final inset = EdgeInsets.fromLTRB(left, top, left, 0);
    final current = _current;

    Widget page(_Spread? spread) => _SpreadView(
      spread: spread,
      columns: columns,
      gap: gap,
      inset: inset,
      theme: theme,
      title: spread == null ? '' : _entryTitle(spread),
      percent: spread == null ? '' : _percentText(spread),
      bottom: _padding.bottom,
      image: _image,
    );

    return Stack(
      children: [
        Actions(
          actions: {
            TvDirectionIntent: CallbackAction<TvDirectionIntent>(
              onInvoke: (intent) {
                switch (intent.direction) {
                  case TraversalDirection.right:
                    _step(_readingDirection);
                  case TraversalDirection.left:
                    _step(-_readingDirection);
                  default:
                    _toggleChrome(focus: true);
                }
                return null;
              },
            ),
            ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => _toggleChrome(focus: true)),
          },
          child: Focus(
            focusNode: _focus,
            autofocus: true,
            onKeyEvent: _key,
            child: Listener(
              onPointerSignal: _scroll,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) => _tap(details.localPosition, size, inset, gap),
                onHorizontalDragUpdate: _dragUpdate,
                onHorizontalDragEnd: _dragEnd,
                onHorizontalDragCancel: () => _turning ? null : _turn.value = 0,
                child: AnimatedBuilder(
                  animation: _turn,
                  builder: (context, _) {
                    final turn = _turn.value;
                    final other = turn == 0 ? null : page(_beside(turn > 0 ? 1 : -1));
                    // The next page lies below and is uncovered; the previous one slides back over.
                    final here = page(current);
                    Widget sliding(Widget child, double share) => FractionalTranslation(
                      translation: Offset(-share * _readingDirection, 0),
                      child: DecoratedBox(
                        decoration: const BoxDecoration(boxShadow: [BoxShadow(color: Colors.black38, blurRadius: 12)]),
                        child: child,
                      ),
                    );
                    return ClipRect(
                      child: Stack(
                        fit: StackFit.expand,
                        children: turn > 0
                            ? [other!, sliding(here, turn)]
                            : turn < 0
                            ? [here, sliding(other!, 1 + turn)]
                            : [here],
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
        if (_chrome) ..._bars(theme),
        if (_jumpedFrom != null && !_chrome)
          Positioned(
            bottom: _padding.bottom + 44,
            left: 0,
            right: 0,
            child: Center(
              child: ActionChip(
                avatar: const Icon(Icons.undo, size: 18),
                label: Text(
                  context.l10n.readerBackTo(
                    (_book!.percentage(_jumpedFrom!.chapter, _jumpedFrom!.offset) * 100).round(),
                  ),
                ),
                onPressed: () {
                  final back = _jumpedFrom!;
                  _jump(back);
                  setState(() => _jumpedFrom = null);
                },
              ),
            ),
          ),
      ],
    );
  }

  String _entryTitle(_Spread spread) {
    final chapter = _book!.chapters.indexOf(spread.layout.chapter);
    // A chapter that starts further down on the page already counts.
    final last = math.min(spread.page + _columns, spread.layout.pages.length) - 1;
    return _book!.entryAt(chapter, math.max(0, spread.layout.endOf(last) - 1))?.title ?? _title;
  }

  /// Page turns until the next entry of the table of contents, or the end of this file of the book.
  int _pagesLeft(_Spread spread) {
    final layout = spread.layout;
    final chapter = _book!.chapters.indexOf(layout.chapter);
    final here = layout.endOf(math.min(spread.page + _columns, layout.pages.length) - 1);
    var end = layout.chapter.length;
    for (final entry in _book!.toc) {
      if (entry.chapter == chapter && entry.offset >= here && entry.offset < end) end = entry.offset;
    }
    final last = layout.pageAt(math.max(0, end - 1));
    return math.max(0, last ~/ _columns - spread.page ~/ _columns);
  }

  String _percentText(_Spread spread) {
    final chapter = _book!.chapters.indexOf(spread.layout.chapter);
    return '${(_book!.percentage(chapter, spread.layout.pages[spread.page].start) * 100).floor()} %';
  }

  List<Widget> _bars(ReaderTheme theme) {
    final colors = Theme.of(context).colorScheme;
    final spread = _current;
    final left = spread == null ? 0 : _pagesLeft(spread);
    final value = _slider ?? _book!.percentage(_place.chapter, _place.offset);
    return [
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: FocusScope(
          node: _toolbar,
          child: Material(
            color: colors.surface,
            elevation: 4,
            child: Padding(
              padding: EdgeInsets.fromLTRB(4 + _padding.left, _padding.top + 4, 4 + _padding.right, 4),
              child: Row(
                children: [
                  const BackButton(),
                  Expanded(
                    child: Text(
                      _title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  IconButton(tooltip: context.l10n.readerContents, icon: const Icon(Icons.toc), onPressed: _contents),
                  IconButton(
                    tooltip: context.l10n.readerAppearance,
                    icon: const Icon(Icons.text_fields),
                    onPressed: _appearance,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      Positioned(
        bottom: 0,
        left: 0,
        right: 0,
        child: Material(
          color: colors.surface,
          elevation: 4,
          child: Padding(
            padding: EdgeInsets.fromLTRB(12 + _padding.left, 8, 12 + _padding.right, _padding.bottom + 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Directionality(
                  textDirection: _book!.rightToLeft ? TextDirection.rtl : TextDirection.ltr,
                  child: Slider(
                    value: value.clamp(0, 1),
                    onChanged: (v) => setState(() => _slider = v),
                    onChangeEnd: (v) {
                      setState(() => _slider = null);
                      _jump(_book!.placeAt(v));
                    },
                  ),
                ),
                Text(
                  _slider != null
                      ? _sliderText(_slider!)
                      : '${(value * 100).floor()} % · ${context.l10n.readerPagesLeft(left)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
      ),
    ];
  }

  String _sliderText(double value) {
    final place = _book!.placeAt(value);
    final entry = _book!.entryAt(place.chapter, place.offset);
    return ['${(value * 100).floor()} %', if (entry != null) entry.title].join(' · ');
  }
}

/// One or two pages with the running title and the share read below.
class _SpreadView extends StatelessWidget {
  const _SpreadView({
    required this.spread,
    required this.columns,
    required this.gap,
    required this.inset,
    required this.theme,
    required this.title,
    required this.percent,
    required this.bottom,
    required this.image,
  });

  final _Spread? spread;
  final int columns;
  final double gap;
  final EdgeInsets inset;
  final ReaderTheme theme;
  final String title;
  final String percent;
  final double bottom;
  final Uint8List? Function(String path) image;

  @override
  Widget build(BuildContext context) {
    final spread = this.spread;
    final small = TextStyle(color: theme.muted, fontSize: 12, letterSpacing: 0);
    return ColoredBox(
      color: theme.background,
      child: spread == null
          ? Center(child: CircularProgressIndicator(color: theme.muted))
          : Stack(
              children: [
                for (var column = 0; column < columns; column++)
                  if (spread.page + column < spread.layout.pages.length)
                    Positioned(
                      left: inset.left + column * (spread.layout.style.size.width + gap),
                      top: inset.top,
                      width: spread.layout.style.size.width,
                      height: spread.layout.style.size.height,
                      child: _PageView(layout: spread.layout, index: spread.page + column, image: image, theme: theme),
                    ),
                Positioned(
                  left: inset.left,
                  right: inset.right,
                  bottom: bottom + 12,
                  child: ExcludeSemantics(
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                        ),
                        const SizedBox(width: 16),
                        Text(percent, style: small),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

class _PageView extends StatelessWidget {
  const _PageView({required this.layout, required this.index, required this.image, required this.theme});
  final ChapterLayout layout;
  final int index;
  final Uint8List? Function(String path) image;
  final ReaderTheme theme;

  @override
  Widget build(BuildContext context) {
    final page = layout.pages[index];
    return Semantics(
      label: layout.textOf(index),
      textDirection: layout.style.direction,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: PagePainter(layout, page),
          child: Stack(
            children: [
              for (final part in page.parts)
                if (part.block case final ImageBlock block)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: part.y,
                    height: part.bottom,
                    child: Center(
                      child: SizedBox.fromSize(
                        size: part.size,
                        child: switch (image(block.path)) {
                          final Uint8List bytes => Image.memory(
                            bytes,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                            excludeFromSemantics: true,
                            errorBuilder: (_, _, _) => Icon(Icons.broken_image_outlined, color: theme.muted),
                          ),
                          null => Icon(Icons.broken_image_outlined, color: theme.muted),
                        },
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ContentsSheet extends StatefulWidget {
  const _ContentsSheet({required this.book, required this.current});
  final EpubBook book;
  final TocEntry? current;

  @override
  State<_ContentsSheet> createState() => _ContentsSheetState();
}

class _ContentsSheetState extends State<_ContentsSheet> {
  static const _extent = 48.0;
  late final _controller = ScrollController(
    initialScrollOffset: widget.current == null
        ? 0
        : math.max(0, widget.book.toc.indexOf(widget.current!) - 3) * _extent,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final toc = widget.book.toc;
    if (toc.isEmpty) {
      return Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 32), child: Text(context.l10n.readerNoContents));
    }
    return ListView.builder(
      controller: _controller,
      shrinkWrap: true,
      itemExtent: _extent,
      itemCount: toc.length,
      itemBuilder: (context, i) {
        final entry = toc[i];
        final selected = identical(entry, widget.current);
        return ListTile(
          dense: true,
          autofocus: selected || (widget.current == null && i == 0),
          selected: selected,
          contentPadding: EdgeInsets.only(left: 20.0 + 18 * math.min(entry.depth, 4), right: 20),
          title: Text(entry.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Text('${(widget.book.percentage(entry.chapter, entry.offset) * 100).floor()} %'),
          onTap: () => Navigator.pop(context, entry),
        );
      },
    );
  }
}

class _AppearanceSheet extends ConsumerWidget {
  const _AppearanceSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final settings = ref.watch(readerSettingsProvider);
    void set(ReaderSettings value) => ref.read(readerSettingsProvider.notifier).set(value);
    void size(double delta) => set(
      settings.copyWith(
        fontSize: (settings.fontSize + delta).clamp(ReaderSettings.minFontSize, ReaderSettings.maxFontSize),
      ),
    );
    Widget row(String label, Widget child) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(child: Text(label)),
          const SizedBox(width: 12),
          child,
        ],
      ),
    );
    Widget choice<T>(Map<T, Widget> options, T selected, ValueChanged<T> onChanged) => SegmentedButton<T>(
      showSelectedIcon: false,
      segments: [for (final entry in options.entries) ButtonSegment(value: entry.key, label: entry.value)],
      selected: {selected},
      onSelectionChanged: (values) => onChanged(values.first),
    );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                for (final (theme, label) in [
                  (ReaderTheme.dark, l10n.readerThemeDark),
                  (ReaderTheme.black, l10n.readerThemeBlack),
                  (ReaderTheme.sepia, l10n.readerThemeSepia),
                  (ReaderTheme.light, l10n.readerThemeLight),
                ])
                  _ThemeButton(
                    theme: theme,
                    label: label,
                    selected: settings.theme == theme,
                    onTap: () => set(settings.copyWith(theme: theme)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            row(
              l10n.readerFontSize,
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: l10n.readerSmaller,
                    icon: const Icon(Icons.text_decrease),
                    onPressed: settings.fontSize > ReaderSettings.minFontSize ? () => size(-1) : null,
                  ),
                  SizedBox(width: 32, child: Text('${settings.fontSize.round()}', textAlign: TextAlign.center)),
                  IconButton(
                    tooltip: l10n.readerLarger,
                    icon: const Icon(Icons.text_increase),
                    onPressed: settings.fontSize < ReaderSettings.maxFontSize ? () => size(1) : null,
                  ),
                ],
              ),
            ),
            row(
              l10n.readerFont,
              choice(
                {
                  true: Text(l10n.readerSerif, style: const TextStyle(fontFamily: 'PT Serif')),
                  false: Text(l10n.readerSans),
                },
                settings.serif,
                (v) => set(settings.copyWith(serif: v)),
              ),
            ),
            row(
              l10n.readerLineSpacing,
              choice(
                {
                  for (final (i, height) in ReaderSettings.lineHeights.indexed)
                    height: Icon(const [Icons.density_small, Icons.density_medium, Icons.density_large][i], size: 18),
                },
                settings.lineHeight,
                (v) => set(settings.copyWith(lineHeight: v)),
              ),
            ),
            row(
              l10n.readerMargins,
              choice(
                {0: Text(l10n.readerNarrow), 1: Text(l10n.readerNormal), 2: Text(l10n.readerWide)},
                settings.margin,
                (v) => set(settings.copyWith(margin: v)),
              ),
            ),
            row(
              l10n.readerJustify,
              Switch(
                value: settings.justify,
                onChanged: (v) => set(settings.copyWith(justify: v)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThemeButton extends StatelessWidget {
  const _ThemeButton({required this.theme, required this.label, required this.selected, required this.onTap});
  final ReaderTheme theme;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          children: [
            Container(
              width: 48,
              height: 48,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: theme.background,
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? Theme.of(context).colorScheme.primary : theme.muted,
                  width: selected ? 3 : 1,
                ),
              ),
              child: ExcludeSemantics(
                child: Text(
                  'Aa',
                  style: TextStyle(color: theme.text, fontFamily: 'PT Serif'),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(label, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    ),
  );
}
