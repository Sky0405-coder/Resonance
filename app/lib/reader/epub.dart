import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:xml/xml.dart';

import 'epub_css.dart';
import 'image_size.dart';

// Reads an EPUB into plain blocks of text and images. No widgets here: it runs in an isolate.

/// The file is not a readable EPUB; [encrypted] when it is copy-protected.
class EpubException implements Exception {
  const EpubException(this.message, {this.encrypted = false});
  final String message;
  final bool encrypted;

  @override
  String toString() => message;
}

/// Formatting of a piece of text.
class InlineStyle {
  const InlineStyle({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.mono = false,
    this.raise = 0,
    this.scale = 1,
    this.href,
  });

  final bool bold;
  final bool italic;
  final bool underline;
  final bool strike;
  final bool mono;

  /// 1 superscript, -1 subscript.
  final int raise;

  /// Font size relative to the reader's setting.
  final double scale;

  /// Link target: a full URL, or `path#anchor` within the book.
  final String? href;

  InlineStyle copyWith({
    bool? bold,
    bool? italic,
    bool? underline,
    bool? strike,
    bool? mono,
    int? raise,
    double? scale,
    String? href,
  }) => InlineStyle(
    bold: bold ?? this.bold,
    italic: italic ?? this.italic,
    underline: underline ?? this.underline,
    strike: strike ?? this.strike,
    mono: mono ?? this.mono,
    raise: raise ?? this.raise,
    scale: scale ?? this.scale,
    href: href ?? this.href,
  );

  @override
  bool operator ==(Object other) =>
      other is InlineStyle &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.strike == strike &&
      other.mono == mono &&
      other.raise == raise &&
      other.scale == scale &&
      other.href == href;

  @override
  int get hashCode => Object.hash(bold, italic, underline, strike, mono, raise, scale, href);
}

class TextRun {
  const TextRun(this.text, this.style);
  final String text;
  final InlineStyle style;
}

enum BlockAlign { start, center, end, justify }

/// A paragraph, heading, image or line. [start] counts the characters before it in the chapter; positions in the
/// book are given that way, so they hold for every font size and screen.
sealed class EpubBlock {
  EpubBlock({required this.start, required this.before, required this.after, required this.inset});
  final int start;

  /// Space around it and indentation from the left, in units of the font size.
  final double before;
  final double after;
  final double inset;
  int get length;
  int get end => start + length;
}

class TextBlock extends EpubBlock {
  TextBlock({
    required super.start,
    required super.before,
    required super.after,
    required super.inset,
    required this.runs,
    this.align,
    this.indent = 0,
    this.heading = 0,
    this.marker,
  }) : length = runs.fold(0, (sum, run) => sum + run.text.length);

  final List<TextRun> runs;

  /// Null leaves it to the reader's setting.
  final BlockAlign? align;

  /// First-line indentation in units of the font size.
  final double indent;

  /// 1–6, or 0 for ordinary text.
  final int heading;

  /// Bullet or number of a list entry, drawn left of the text.
  final String? marker;

  @override
  final int length;

  String get text => runs.map((r) => r.text).join();

  TextRun? runAt(int offset) {
    var at = 0;
    for (final run in runs) {
      at += run.text.length;
      if (offset < at) return run;
    }
    return null;
  }
}

class ImageBlock extends EpubBlock {
  ImageBlock({
    required super.start,
    required super.before,
    required super.after,
    required super.inset,
    required this.path,
    required this.width,
    required this.height,
    this.alt = '',
  });

  /// Path within the archive, and the size in pixels.
  final String path;
  final double width;
  final double height;
  final String alt;

  @override
  int get length => 1;
}

class RuleBlock extends EpubBlock {
  RuleBlock({required super.start, required super.before, required super.after, required super.inset});

  @override
  int get length => 1;
}

class EpubChapter {
  EpubChapter({required this.path, required this.blocks, required this.anchors});
  final String path;
  final List<EpubBlock> blocks;

  /// Character offset of every element id.
  final Map<String, int> anchors;

  late final int length = blocks.isEmpty ? 0 : blocks.last.end;
}

/// Entry of the table of contents.
class TocEntry {
  const TocEntry({required this.title, required this.depth, required this.chapter, required this.offset});
  final String title;
  final int depth;
  final int chapter;
  final int offset;
}

class EpubBook {
  EpubBook({required this.title, required this.chapters, required this.toc, required this.rightToLeft});

  final String title;

  /// In reading order.
  final List<EpubChapter> chapters;
  final List<TocEntry> toc;
  final bool rightToLeft;

  late final int length = chapters.fold(0, (sum, c) => sum + c.length);
  late final List<int> _starts = [for (var i = 0, at = 0; i < chapters.length; at += chapters[i].length, i++) at];

  /// Share of the book before this place, 0..1.
  double percentage(int chapter, int offset) => length == 0 ? 0 : (_starts[chapter] + offset) / length;

  ({int chapter, int offset}) placeAt(double percentage) {
    final at = (percentage.clamp(0, 1) * length).floor();
    var chapter = _starts.lastIndexWhere((start) => start <= at);
    // The very end belongs to the last chapter with text.
    while (chapter > 0 && chapters[chapter].length == 0) {
      chapter--;
    }
    if (chapter < 0) return (chapter: 0, offset: 0);
    return (chapter: chapter, offset: (at - _starts[chapter]).clamp(0, _last(chapter)));
  }

  /// Keeps a stored place within the book (the file may have been replaced).
  ({int chapter, int offset}) clamp(int chapter, int offset) {
    final c = chapter.clamp(0, chapters.length - 1);
    return (chapter: c, offset: c == chapter ? offset.clamp(0, _last(c)) : 0);
  }

  int _last(int chapter) => chapters[chapter].length == 0 ? 0 : chapters[chapter].length - 1;

  /// Target of a link inside the book, null when there is none.
  ({int chapter, int offset})? resolve(String href) {
    final hash = href.indexOf('#');
    final path = hash < 0 ? href : href.substring(0, hash);
    final chapter = chapters.indexWhere((c) => c.path == path);
    if (chapter < 0) return null;
    final offset = hash < 0 ? 0 : chapters[chapter].anchors[href.substring(hash + 1)] ?? 0;
    return (chapter: chapter, offset: offset.clamp(0, _last(chapter)));
  }

  /// The entry of the table of contents a place belongs to.
  TocEntry? entryAt(int chapter, int offset) {
    TocEntry? found;
    for (final entry in toc) {
      if (entry.chapter > chapter || (entry.chapter == chapter && entry.offset > offset)) continue;
      if (found == null ||
          entry.chapter > found.chapter ||
          (entry.chapter == found.chapter && entry.offset >= found.offset)) {
        found = entry;
      }
    }
    return found;
  }
}

/// The files of an EPUB; contents are unpacked when they are asked for.
class EpubFiles {
  EpubFiles(Uint8List bytes) {
    try {
      for (final file in ZipDecoder().decodeBytes(bytes)) {
        if (file.isFile) _files[_normalize(file.name)] = file;
      }
    } catch (_) {
      throw const EpubException('Not an EPUB file');
    }
    if (_files.isEmpty) throw const EpubException('Not an EPUB file');
  }

  final _files = <String, ArchiveFile>{};
  late final _lower = {for (final name in _files.keys) name.toLowerCase(): name};

  Uint8List? read(String path) {
    final file = _files[path] ?? _files[_lower[path.toLowerCase()]];
    try {
      return file?.readBytes();
    } catch (_) {
      return null;
    }
  }

  String? text(String path) {
    final bytes = read(path);
    return bytes == null ? null : decodeText(bytes);
  }
}

String decodeText(Uint8List bytes) {
  if (bytes.length >= 2 && (bytes[0] == 0xFF && bytes[1] == 0xFE || bytes[0] == 0xFE && bytes[1] == 0xFF)) {
    final little = bytes[0] == 0xFF;
    return String.fromCharCodes([
      for (var i = 2; i + 1 < bytes.length; i += 2)
        little ? bytes[i] | bytes[i + 1] << 8 : bytes[i] << 8 | bytes[i + 1],
    ]);
  }
  final head = latin1.decode(bytes.sublist(0, bytes.length < 200 ? bytes.length : 200)).toLowerCase();
  if (RegExp(r'''encoding=["'](iso-8859-1|windows-1252|latin1)["']''').hasMatch(head)) return latin1.decode(bytes);
  final text = utf8.decode(bytes, allowMalformed: true);
  return text.startsWith('\uFEFF') ? text.substring(1) : text;
}

/// Collapses `a/./b/../c` to `a/c`.
String _normalize(String path) {
  final parts = <String>[];
  for (final part in path.replaceAll('\\', '/').split('/')) {
    if (part == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else if (part.isNotEmpty && part != '.') {
      parts.add(part);
    }
  }
  return parts.join('/');
}

/// [href] as written in the file at [base], as `path#anchor` in the archive; other URLs stay as they are.
String resolveHref(String base, String href) {
  final value = href.trim();
  if (RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(value)) return value;
  final hash = value.indexOf('#');
  final path = _decode((hash < 0 ? value : value.substring(0, hash)).split('?').first);
  final anchor = hash < 0 ? '' : '#${_decode(value.substring(hash + 1))}';
  if (path.isEmpty) return '$base$anchor';
  final slash = base.lastIndexOf('/');
  return '${_normalize(path.startsWith('/') || slash < 0 ? path : '${base.substring(0, slash)}/$path')}$anchor';
}

String _decode(String value) {
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

XmlDocument? _xml(String? source) {
  if (source == null) return null;
  try {
    return XmlDocument.parse(source, entityMapping: const XmlDefaultEntityMapping.html5());
  } catch (_) {
    return null;
  }
}

Iterable<XmlElement> _all(XmlNode? node, String name) =>
    node?.descendants.whereType<XmlElement>().where((e) => e.name.local == name) ?? const [];

String? _attribute(XmlElement e, String name) =>
    e.attributes.where((a) => a.name.local == name).map((a) => a.value).firstOrNull;

EpubBook parseEpub(Uint8List bytes) {
  final files = EpubFiles(bytes);
  // Obfuscated fonts are listed there too; everything else is copy protection.
  final encrypted = _all(_xml(files.text('META-INF/encryption.xml')), 'EncryptionMethod')
      .map((e) => _attribute(e, 'Algorithm') ?? '')
      .any((a) => !a.contains('idpf.org/2008/embedding') && !a.contains('ns.adobe.com/pdf/enc'));
  if (encrypted) throw const EpubException('Encrypted', encrypted: true);

  final opfPath = _all(
    _xml(files.text('META-INF/container.xml')),
    'rootfile',
  ).map((e) => _attribute(e, 'full-path')).whereType<String>().map((p) => _normalize(p)).firstOrNull;
  final opf = _xml(opfPath == null ? null : files.text(opfPath));
  if (opfPath == null || opf == null) throw const EpubException('No content in this EPUB');

  final manifest = <String, ({String path, String type, String properties})>{
    for (final item in _all(opf, 'item'))
      if (_attribute(item, 'id') case final id?)
        if (_attribute(item, 'href') case final href?)
          id: (
            path: resolveHref(opfPath, href),
            type: _attribute(item, 'media-type') ?? '',
            properties: _attribute(item, 'properties') ?? '',
          ),
  };
  final spine = _all(opf, 'spine').firstOrNull;
  final sheets = <String, StyleSheet>{};
  final chapters = <EpubChapter>[];
  for (final ref in _all(spine, 'itemref')) {
    final item = manifest[_attribute(ref, 'idref')];
    if (item == null || chapters.any((c) => c.path == item.path)) continue;
    if (item.type.startsWith('image/') && !item.type.contains('svg')) {
      final builder = _ChapterBuilder(files, item.path, sheets)..image(item.path, '');
      chapters.add(builder.finish());
      continue;
    }
    final source = files.text(item.path);
    if (source == null) continue;
    chapters.add(_ChapterBuilder(files, item.path, sheets).parse(source));
  }
  if (chapters.every((c) => c.length == 0)) throw const EpubException('No content in this EPUB');

  final book = EpubBook(
    title: _all(opf, 'title').firstOrNull?.innerText.trim() ?? '',
    chapters: chapters,
    toc: [],
    rightToLeft: spine != null && _attribute(spine, 'page-progression-direction') == 'rtl',
  );
  void add(String title, String? href, int depth, String base) {
    final text = title.replaceAll(RegExp(r'\s+'), ' ').trim();
    final place = href == null ? null : book.resolve(resolveHref(base, href));
    if (text.isEmpty || place == null) return;
    book.toc.add(TocEntry(title: text, depth: depth, chapter: place.chapter, offset: place.offset));
  }

  final nav = manifest.values.where((i) => i.properties.split(' ').contains('nav')).firstOrNull;
  final navSource = nav == null ? null : files.text(nav.path);
  if (nav != null && navSource != null) {
    final navs = html.parse(_openTags(navSource)).querySelectorAll('nav');
    final toc = navs.where((n) => n.attributes['epub:type'] == 'toc').firstOrNull ?? navs.firstOrNull;
    void walk(dom.Element list, int depth) {
      for (final entry in list.children.where((e) => e.localName == 'li')) {
        final link = entry.children.where((e) => e.localName == 'a').firstOrNull;
        if (link != null) add(link.text, link.attributes['href'], depth, nav.path);
        for (final inner in entry.children.where((e) => e.localName == 'ol')) {
          walk(inner, link == null ? depth : depth + 1);
        }
      }
    }

    for (final list in toc?.children.where((e) => e.localName == 'ol') ?? const <dom.Element>[]) {
      walk(list, 0);
    }
  }
  if (book.toc.isEmpty) {
    final ncx =
        manifest[spine == null ? null : _attribute(spine, 'toc')] ??
        manifest.values.where((i) => i.type == 'application/x-dtbncx+xml').firstOrNull;
    void walk(XmlElement parent, int depth) {
      for (final point in parent.childElements.where((e) => e.name.local == 'navPoint')) {
        final label = point.childElements.where((e) => e.name.local == 'navLabel').firstOrNull;
        final content = point.childElements.where((e) => e.name.local == 'content').firstOrNull;
        add(label?.innerText ?? '', content == null ? null : _attribute(content, 'src'), depth, ncx!.path);
        walk(point, depth + 1);
      }
    }

    final map = ncx == null ? null : _all(_xml(files.text(ncx.path)), 'navMap').firstOrNull;
    if (map != null) walk(map, 0);
  }
  return book;
}

const _void = {'br', 'hr', 'img', 'meta', 'link', 'input', 'col', 'area', 'base', 'wbr', 'source', 'image', 'path'};

/// XHTML allows `<a id="x"/>` and `<title/>`; an HTML parser would take them as never closed.
String _openTags(String source) => source.replaceAllMapped(
  RegExp(r'''<([a-zA-Z][\w:-]*)((?:\s+[^\s=<>/]+(?:\s*=\s*(?:"[^"]*"|'[^']*'))?)*)\s*/>'''),
  (m) => _void.contains(m[1]!.toLowerCase()) ? m[0]! : '<${m[1]}${m[2]}></${m[1]}>',
);

const _blocks = {
  'address', 'article', 'aside', 'blockquote', 'body', 'center', 'dd', 'details', 'div', 'dl', 'dt', 'figcaption', //
  'figure', 'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'hgroup', 'li', 'main', 'nav', 'ol', 'p',
  'pre', 'section', 'summary', 'table', 'tbody', 'tfoot', 'thead', 'tr', 'ul', 'caption',
};
const _skipped = {'script', 'style', 'head', 'title', 'template', 'audio', 'video', 'iframe', 'object', 'rt', 'rp'};
const _headings = {'h1': 1, 'h2': 2, 'h3': 3, 'h4': 4, 'h5': 5, 'h6': 6};
const _headingScale = [1.0, 1.6, 1.4, 1.2, 1.1, 1.0, 1.0];

/// Inherited formatting of the blocks around a text.
class _Context {
  const _Context({
    this.style = const InlineStyle(),
    this.align,
    this.indent = 0,
    this.inset = 0,
    this.heading = 0,
    this.pre = false,
  });
  final InlineStyle style;
  final BlockAlign? align;
  final double indent;
  final double inset;
  final int heading;
  final bool pre;
}

class _ChapterBuilder {
  _ChapterBuilder(this._files, this._path, this._sheets);
  final EpubFiles _files;
  final String _path;
  final Map<String, StyleSheet> _sheets;

  final _done = <EpubBlock>[];
  final _anchors = <String, int>{};
  StyleSheet _css = StyleSheet.empty;
  int _at = 0;

  // The paragraph being collected.
  final _runs = <TextRun>[];
  int _collected = 0;
  bool _space = false;
  double _before = 0;
  String? _marker;
  _Context _paragraph = const _Context();

  EpubChapter parse(String source) {
    final document = html.parse(_openTags(source));
    final css = [
      for (final link in document.querySelectorAll('link[href]'))
        if ((link.attributes['rel'] ?? '').contains('stylesheet'))
          _sheets.putIfAbsent(resolveHref(_path, link.attributes['href']!), () {
            return StyleSheet.parse(_files.text(resolveHref(_path, link.attributes['href']!)) ?? '');
          }),
      for (final style in document.querySelectorAll('style')) StyleSheet.parse(style.text),
    ];
    _css = StyleSheet.merge(css);
    final body = document.body;
    if (body != null) _element(body, const _Context());
    return finish();
  }

  EpubChapter finish() {
    _flush(0);
    return EpubChapter(path: _path, blocks: _done, anchors: _anchors);
  }

  void image(String path, String alt) {
    final bytes = _files.read(path);
    if (bytes == null) return;
    _flush(0);
    final size = imageSize(bytes) ?? (width: 600.0, height: 800.0);
    _add(
      ImageBlock(
        start: _at,
        before: _takeBefore(),
        after: 0.6,
        inset: 0,
        path: path,
        width: size.width,
        height: size.height,
        alt: alt,
      ),
    );
  }

  void _add(EpubBlock block) {
    _done.add(block);
    _at = block.end;
  }

  double _takeBefore() {
    final value = _before;
    _before = 0;
    return value;
  }

  /// Ends the collected paragraph.
  void _flush(double after) {
    if (_runs.isNotEmpty) {
      // Trailing spaces and line breaks would only add empty lines.
      while (_runs.isNotEmpty) {
        final last = _runs.removeLast();
        final text = last.text.trimRight();
        if (text.isEmpty) continue;
        _runs.add(TextRun(text, last.style));
        break;
      }
    }
    if (_runs.isNotEmpty) {
      final c = _paragraph;
      _add(
        TextBlock(
          start: _at,
          before: _takeBefore(),
          after: after,
          inset: c.inset,
          runs: List.of(_runs),
          align: c.align,
          indent: c.indent,
          heading: c.heading,
          marker: _marker,
        ),
      );
      _marker = null;
    } else if (after > _before) {
      // An empty paragraph keeps its space (scene breaks).
      _before = after;
    }
    _runs.clear();
    _collected = 0;
    _space = false;
  }

  void _text(String value, _Context context) {
    var text = value.replaceAll('\u00AD', '');
    if (!context.pre) {
      text = text.replaceAll(RegExp(r'[ \t\r\n\f]+'), ' ');
      // Spaces collapse across tags and vanish at the start of a line.
      if ((_runs.isEmpty || _space) && text.startsWith(' ')) text = text.substring(1);
    }
    if (text.isEmpty) return;
    if (_runs.isEmpty) _paragraph = context;
    _space = !context.pre && text.endsWith(' ');
    _collected += text.length;
    if (_runs.isNotEmpty && _runs.last.style == context.style) {
      _runs.add(TextRun(_runs.removeLast().text + text, context.style));
    } else {
      _runs.add(TextRun(text, context.style));
    }
  }

  void _element(dom.Element e, _Context parent) {
    final name = e.localName ?? '';
    if (_skipped.contains(name)) return;
    final css = _css.of(e);
    if (css.hidden) return;
    final id = e.id.isNotEmpty ? e.id : e.attributes['name'] ?? '';
    final block = _blocks.contains(name) || (css.block && name != 'a');
    if (block) _flush(0);
    if (id.isNotEmpty) _anchors.putIfAbsent(id, () => _at + _collected);

    switch (name) {
      case 'br':
        if (_runs.isEmpty) return;
        final last = _runs.removeLast();
        _runs.add(TextRun('${last.text}\n', last.style));
        _collected++;
        _space = true;
        return;
      case 'hr':
        _flush(0);
        _add(RuleBlock(start: _at, before: _takeBefore(), after: 1, inset: 0));
        return;
      case 'img' || 'image':
        final source =
            e.attributes['src'] ??
            e.attributes.entries.where((a) => '${a.key}'.endsWith('href')).map((a) => a.value).firstOrNull;
        if (source != null) image(resolveHref(_path, source), e.attributes['alt'] ?? '');
        return;
    }

    final heading = _headings[name] ?? parent.heading;
    var style = parent.style;
    if (_headings.containsKey(name)) style = style.copyWith(bold: true, scale: _headingScale[heading]);
    style = switch (name) {
      'b' || 'strong' || 'th' || 'dt' => style.copyWith(bold: true),
      'i' || 'em' || 'cite' || 'dfn' || 'var' => style.copyWith(italic: true),
      'u' || 'ins' => style.copyWith(underline: true),
      's' || 'strike' || 'del' => style.copyWith(strike: true),
      'code' || 'kbd' || 'samp' || 'tt' || 'pre' => style.copyWith(mono: true),
      'sup' => style.copyWith(raise: 1),
      'sub' => style.copyWith(raise: -1),
      'small' => style.copyWith(scale: style.scale * 0.85),
      'big' => style.copyWith(scale: style.scale * 1.15),
      'a' when e.attributes['href'] != null => style.copyWith(href: resolveHref(_path, e.attributes['href']!)),
      _ => style,
    };
    // Sizes multiply down the tree; a heading's own size replaces the one it has here.
    final scale = css.fontScale == null
        ? style.scale
        : (_headings.containsKey(name) ? parent.style.scale : style.scale) * css.fontScale!;
    style = style.copyWith(
      bold: css.bold,
      italic: css.italic,
      underline: css.underline,
      strike: css.strike,
      raise: css.raise,
      scale: scale.clamp(0.6, 1.9),
    );

    final quote = name == 'blockquote' || name == 'dd';
    final list = name == 'ul' || name == 'ol';
    // A percentage or the usual 2–3 em of a quote must not eat a phone's width.
    // The margins of the page itself are the reader's.
    final inset = block && name != 'body'
        ? (css.marginLeft ?? (quote ? 1.5 : 0)).clamp(0.0, 3.0) + (list ? 1.4 : 0)
        : 0.0;
    final context = _Context(
      style: style,
      align: css.align ?? (name == 'center' ? BlockAlign.center : parent.align),
      indent: css.indent ?? (block && (heading > 0 || name == 'li') ? 0 : parent.indent),
      inset: (parent.inset + inset).clamp(0, 6),
      heading: heading,
      pre: css.pre ?? (name == 'pre' || parent.pre),
    );
    if (!block) {
      _children(e, context);
      if (name == 'td' || name == 'th') _text('  ', _Context(style: style, pre: true));
      return;
    }

    final usual = switch (name) {
      'p' || 'ul' || 'ol' || 'dl' || 'blockquote' || 'pre' || 'figure' || 'table' => 0.6,
      _ => heading > 0 && _headings.containsKey(name) ? 1.0 : 0.0,
    };
    final before = (css.marginTop ?? usual).clamp(0.0, 4.0);
    if (before > _before) _before = before;
    if (name == 'li') _marker = _listMarker(e);
    _children(e, context);
    final after = (css.marginBottom ?? usual).clamp(0.0, 4.0);
    _flush(after);
    if (name == 'li') _marker = null;
    // The block's own space also counts when its last paragraph is nested deeper.
    if (_done.isNotEmpty && after > _done.last.after && after > _before) _before = after;
  }

  void _children(dom.Element e, _Context context) {
    for (final node in e.nodes) {
      if (node is dom.Text) {
        _text(node.text, context);
      } else if (node is dom.Element) {
        _element(node, context);
      }
    }
  }

  String? _listMarker(dom.Element li) {
    final list = li.parent;
    if (list == null || _css.of(li).noMarker || _css.of(list).noMarker) return null;
    if (list.localName != 'ol') return '•';
    final items = list.children.where((e) => e.localName == 'li').toList();
    final start = int.tryParse(list.attributes['start'] ?? '') ?? 1;
    return '${int.tryParse(li.attributes['value'] ?? '') ?? start + items.indexOf(li)}.';
  }
}
