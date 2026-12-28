import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'epub.dart';

// Lays a chapter out into pages.

/// Everything that decides where lines break.
@immutable
class PageStyle {
  const PageStyle({
    required this.size,
    this.fontSize = 18,
    this.lineHeight = 1.5,
    this.serif = true,
    this.justify = false,
    this.direction = TextDirection.ltr,
  });

  /// Room for the text on one page.
  final Size size;
  final double fontSize;
  final double lineHeight;
  final bool serif;
  final bool justify;
  final TextDirection direction;

  @override
  bool operator ==(Object other) =>
      other is PageStyle &&
      other.size == size &&
      other.fontSize == fontSize &&
      other.lineHeight == lineHeight &&
      other.serif == serif &&
      other.justify == justify &&
      other.direction == direction;

  @override
  int get hashCode => Object.hash(size, fontSize, lineHeight, serif, justify, direction);
}

/// The part of a block that is on a page: [top]–[bottom] of the block, drawn from [y] on.
class PagePart {
  PagePart(this.block, {required this.y, required this.top, required this.bottom, this.painter, this.size});
  final EpubBlock block;
  final double y;
  final double top;
  final double bottom;
  final TextPainter? painter;

  /// Of an image, scaled to the page.
  final Size? size;
}

class LaidOutPage {
  LaidOutPage(this.start, this.parts);

  /// Characters of the chapter before this page.
  final int start;
  final List<PagePart> parts;
}

class ChapterLayout {
  ChapterLayout(this.chapter, this.style, this.theme, this.pages, this._painters);
  final EpubChapter chapter;
  final PageStyle style;
  final ReaderTheme theme;
  final List<LaidOutPage> pages;
  final List<TextPainter> _painters;

  int pageAt(int offset) => math.max(0, pages.lastIndexWhere((p) => p.start <= offset));

  /// First character after a page.
  int endOf(int page) => page + 1 < pages.length ? pages[page + 1].start : chapter.length;

  /// The words on a page, for screen readers.
  String textOf(int page) {
    final start = pages[page].start;
    final end = endOf(page);
    return [
      for (final part in pages[page].parts)
        switch (part.block) {
          final TextBlock b => b.text.substring(
            (start - b.start).clamp(0, b.length),
            (end - b.start).clamp(0, b.length),
          ),
          final ImageBlock b => b.alt,
          RuleBlock() => '',
        },
    ].where((t) => t.isNotEmpty).join('\n');
  }

  void dispose() {
    for (final painter in _painters) {
      painter.dispose();
    }
  }

  /// The link at a point of a page.
  String? linkAt(LaidOutPage page, Offset point) {
    for (final part in page.parts) {
      final painter = part.painter;
      if (painter == null || point.dy < part.y || point.dy > part.y + part.bottom - part.top) continue;
      final block = part.block as TextBlock;
      final inner = Offset(point.dx - _left(block), point.dy - part.y + part.top);
      final lead = _lead(block);
      final position = painter.getPositionForOffset(inner).offset;
      // The nearest character is found from anywhere on the line; a link counts only when really hit, or nearly so:
      // footnote numbers are smaller than a fingertip.
      for (final at in [position, position - 1]) {
        final href = at < lead ? null : block.runAt(at - lead)?.style.href;
        if (href == null) continue;
        final boxes = painter.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + 1));
        if (boxes.any((b) => b.toRect().inflate(12).contains(inner))) return href;
      }
    }
    return null;
  }

  ImageBlock? imageAt(LaidOutPage page, Offset point) {
    for (final part in page.parts) {
      if (part.block is ImageBlock && point.dy >= part.y && point.dy <= part.y + part.bottom) {
        return part.block as ImageBlock;
      }
    }
    return null;
  }

  double _left(EpubBlock block) => _inset(block, style);
}

double _inset(EpubBlock block, PageStyle style) => math.min(block.inset * style.fontSize, style.size.width * 0.35);

/// The first-line indentation is one placeholder character before the text.
int _lead(TextBlock block) => block.indent > 0 ? 1 : 0;

TextStyle readerTextStyle(PageStyle style) => TextStyle(
  fontFamily: style.serif ? 'PT Serif' : null,
  fontSize: style.fontSize,
  height: style.lineHeight,
  // The app's own letter spacing is made for labels.
  letterSpacing: 0,
  fontWeight: FontWeight.w400,
);

/// Laid-out text carries its colors, so another theme needs a new layout.
enum ReaderTheme {
  dark(Color(0xFF121212), Color(0xFFD6D3CD), Color(0xFF8C8984), Color(0xFF8AB4F8)),
  black(Color(0xFF000000), Color(0xFFB8B5B0), Color(0xFF767370), Color(0xFF8AB4F8)),
  sepia(Color(0xFFF4ECD8), Color(0xFF433422), Color(0xFF8B7A62), Color(0xFF8A4B08)),
  light(Color(0xFFFFFFFF), Color(0xFF1C1C1C), Color(0xFF757575), Color(0xFF1A5FB4));

  const ReaderTheme(this.background, this.text, this.muted, this.link);
  final Color background;
  final Color text;
  final Color muted;
  final Color link;

  bool get isDark => this == dark || this == black;
}

const _superscript = '⁰¹²³⁴⁵⁶⁷⁸⁹';
const _subscript = '₀₁₂₃₄₅₆₇₈₉';

/// Text cannot be shifted off the baseline, so numbers (footnotes, exponents, formulas) take their raised or lowered
/// characters; anything else stays and only gets smaller. The length never changes.
String _raised(TextRun run) => run.style.raise == 0 || !RegExp(r'^[\d\s\[\]().,*]+$').hasMatch(run.text)
    ? run.text
    : run.text.replaceAllMapped(
        RegExp(r'\d'),
        (m) => (run.style.raise > 0 ? _superscript : _subscript)[int.parse(m[0]!)],
      );

TextPainter _textPainter(TextBlock block, PageStyle style, ReaderTheme theme, double width) {
  final base = readerTextStyle(style).copyWith(color: theme.text);
  final spans = <InlineSpan>[
    if (block.indent > 0) const WidgetSpan(child: SizedBox.shrink()),
    for (final run in block.runs)
      TextSpan(
        text: _raised(run),
        style: TextStyle(
          fontWeight: run.style.bold ? FontWeight.w700 : null,
          fontStyle: run.style.italic ? FontStyle.italic : null,
          fontSize: run.style.raise != 0 && _raised(run) == run.text
              ? style.fontSize * 0.75
              : run.style.raise == 0 && run.style.scale != 1
              ? style.fontSize * run.style.scale
              : null,
          fontFamily: run.style.mono ? 'monospace' : null,
          height: block.heading > 0 ? 1.25 : null,
          color: run.style.href != null ? theme.link : null,
          decoration: TextDecoration.combine([
            if (run.style.underline) TextDecoration.underline,
            if (run.style.strike) TextDecoration.lineThrough,
          ]),
          decorationColor: theme.text,
        ),
      ),
  ];
  final painter = TextPainter(
    text: TextSpan(style: base, children: spans),
    textDirection: style.direction,
    textAlign: switch (block.align) {
      BlockAlign.center => TextAlign.center,
      BlockAlign.end => TextAlign.end,
      BlockAlign.start => TextAlign.start,
      _ => style.justify && block.heading == 0 ? TextAlign.justify : TextAlign.start,
    },
  );
  if (block.indent > 0) {
    painter.setPlaceholderDimensions([
      PlaceholderDimensions(size: Size(block.indent * style.fontSize, 1), alignment: PlaceholderAlignment.bottom),
    ]);
  }
  painter.layout(minWidth: width, maxWidth: width);
  return painter;
}

/// Lays out [chapter]. Gives way to the interface now and then, so a long chapter does not freeze it; null when
/// [cancelled] meanwhile.
Future<ChapterLayout?> layoutChapter(
  EpubChapter chapter,
  PageStyle style,
  ReaderTheme theme, {
  bool Function()? cancelled,
}) async {
  final pages = <LaidOutPage>[];
  final painters = <TextPainter>[];
  final height = style.size.height;
  final line = style.fontSize * style.lineHeight;
  var parts = <PagePart>[];
  var start = 0;
  var y = 0.0;
  var space = 0.0;

  void turn(int next) {
    if (parts.isNotEmpty) pages.add(LaidOutPage(start, parts));
    parts = [];
    start = next;
    y = 0;
    space = 0;
  }

  final watch = Stopwatch()..start();
  for (final block in chapter.blocks) {
    if (watch.elapsedMilliseconds > 8) {
      await Future<void>.delayed(Duration.zero);
      if (cancelled?.call() ?? false) {
        for (final painter in painters) {
          painter.dispose();
        }
        return null;
      }
      watch.reset();
    }
    // Neighbouring spaces overlap as on a web page; a page does not start with one.
    if (parts.isNotEmpty) y += math.max(space, block.before * style.fontSize);
    space = block.after * style.fontSize;
    if (parts.isEmpty) start = block.start;

    switch (block) {
      case RuleBlock():
        if (y + line > height) turn(block.start);
        parts.add(PagePart(block, y: y, top: 0, bottom: line));
        y += line;
      case ImageBlock():
        final room = style.size.width - _inset(block, style);
        // Small pictures keep their size, large ones fit the page.
        final scale = math.min(1.0, math.min(room / block.width, height / block.height));
        final wide = block.width > 300 && block.width * scale < room && block.height / block.width < 1.2;
        final size = wide && room * block.height / block.width <= height
            ? Size(room, room * block.height / block.width)
            : Size(block.width * scale, block.height * scale);
        if (y > 0 && y + size.height > height) turn(block.start);
        parts.add(PagePart(block, y: y, top: 0, bottom: size.height, size: size));
        y += size.height;
      case TextBlock():
        final painter = _textPainter(block, style, theme, style.size.width - _inset(block, style));
        painters.add(painter);
        // A heading stays with the text below it.
        if (block.heading > 0 && parts.isNotEmpty && y + painter.height + 2.5 * line > height) turn(block.start);
        if (y + painter.height <= height + 0.5) {
          parts.add(PagePart(block, y: y, top: 0, bottom: painter.height, painter: painter));
          y += painter.height;
          continue;
        }
        final ends = <double>[];
        var bottom = 0.0;
        for (final metrics in painter.computeLineMetrics()) {
          ends.add(bottom += metrics.height);
        }
        var first = 0;
        while (first < ends.length) {
          final top = first == 0 ? 0.0 : ends[first - 1];
          var last = first;
          while (last < ends.length && y + ends[last] - top <= height + 0.5) {
            last++;
          }
          // No single line alone at the bottom of a page, and none at the top of the next.
          if (last - first == 1 && ends.length - first > 1 && parts.isNotEmpty) last = first;
          if (ends.length - last == 1 && last - first > 2) last--;
          if (last == first) {
            if (parts.isNotEmpty) {
              turn(block.start + _offsetAt(painter, block, top));
              continue;
            }
            // Taller than the page (huge type on a tiny window): one line per page.
            last = first + 1;
          }
          parts.add(PagePart(block, y: y, top: top, bottom: ends[last - 1], painter: painter));
          y += ends[last - 1] - top;
          first = last;
          if (first < ends.length) turn(block.start + _offsetAt(painter, block, ends[first - 1]));
        }
    }
  }
  if (parts.isNotEmpty) pages.add(LaidOutPage(start, parts));
  if (pages.isEmpty) pages.add(LaidOutPage(0, const []));
  return ChapterLayout(chapter, style, theme, pages, painters);
}

/// First character of the line that begins at [top].
int _offsetAt(TextPainter painter, TextBlock block, double top) {
  if (top <= 0) return 0;
  final line = painter.getLineBoundary(painter.getPositionForOffset(Offset(painter.width / 2, top + 1)));
  return (line.start - _lead(block)).clamp(0, block.length);
}

/// Draws one page; images are widgets above it.
class PagePainter extends CustomPainter {
  PagePainter(this.layout, this.page);
  final ChapterLayout layout;
  final LaidOutPage page;

  @override
  void paint(Canvas canvas, Size size) {
    final style = layout.style;
    final theme = layout.theme;
    for (final part in page.parts) {
      switch (part.block) {
        case RuleBlock():
          final y = part.y + part.bottom / 2;
          canvas.drawLine(
            Offset(size.width * 0.3, y),
            Offset(size.width * 0.7, y),
            Paint()
              ..color = theme.muted
              ..strokeWidth = 1,
          );
        case ImageBlock():
          break;
        case final TextBlock block:
          final painter = part.painter!;
          final left = _inset(block, style);
          canvas.save();
          // Other lines of a paragraph that goes on elsewhere are cut off.
          canvas.clipRect(
            Rect.fromLTRB(
              -style.fontSize * 3,
              part.top <= 0 ? part.y - style.fontSize : part.y,
              size.width + style.fontSize,
              part.y + part.bottom - part.top + (part.bottom >= painter.height ? style.fontSize : 0),
            ),
          );
          painter.paint(canvas, Offset(left, part.y - part.top));
          canvas.restore();
          if (block.marker != null && part.top <= 0) {
            final marker = TextPainter(
              text: TextSpan(
                text: block.marker,
                style: readerTextStyle(style).copyWith(color: theme.text),
              ),
              textDirection: style.direction,
            )..layout();
            marker.paint(canvas, Offset(math.max(0, left - marker.width - style.fontSize * 0.45), part.y));
            marker.dispose();
          }
      }
    }
  }

  @override
  bool shouldRepaint(PagePainter old) => old.page != page || old.layout != layout;
}
