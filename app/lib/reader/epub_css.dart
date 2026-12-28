import 'package:html/dom.dart' as dom;

import 'epub.dart' show BlockAlign;

// The part of CSS that carries meaning in a book: emphasis, alignment, indentation, spacing and hidden text.
// Fonts, colors and page layout are the reader's own.

/// What a stylesheet says about one element; null where it says nothing.
class ElementCss {
  bool? bold;
  bool? italic;
  bool? underline;
  bool? strike;
  bool? pre;
  int? raise;
  double? fontScale;
  double? indent;
  double? marginTop;
  double? marginBottom;
  double? marginLeft;
  BlockAlign? align;
  bool hidden = false;
  bool block = false;
  bool noMarker = false;

  void apply(Map<String, String> declarations) {
    declarations.forEach((name, value) {
      switch (name) {
        case 'font-weight':
          final weight = int.tryParse(value);
          bold = weight != null ? weight >= 600 : value.startsWith('bold');
        case 'font-style':
          italic = value == 'italic' || value == 'oblique';
        case 'text-decoration' || 'text-decoration-line':
          underline = value.contains('underline');
          strike = value.contains('line-through');
        case 'vertical-align':
          raise = switch (value) {
            'super' || 'text-top' || 'top' => 1,
            'sub' => -1,
            _ => 0,
          };
        case 'font-size':
          fontScale = switch (value) {
            'smaller' || 'small' => 0.85,
            'x-small' || 'xx-small' => 0.7,
            'larger' || 'large' => 1.2,
            'x-large' => 1.5,
            'xx-large' => 2,
            // Fixed sizes say nothing about the relation to the text around them.
            _ => value.endsWith('%') || value.endsWith('em') ? length(value) : null,
          };
        case 'text-indent':
          indent = length(value)?.clamp(0, 4);
        case 'text-align':
          align = switch (value) {
            'center' || '-webkit-center' => BlockAlign.center,
            'right' || 'end' => BlockAlign.end,
            // Left and justified are the reader's choice.
            _ => null,
          };
        case 'display':
          hidden = value == 'none';
          block = value == 'block' || value == 'table' || value == 'flex';
        case 'visibility':
          hidden = hidden || value == 'hidden';
        case 'white-space':
          pre = value.startsWith('pre');
        case 'list-style' || 'list-style-type':
          noMarker = value.contains('none');
        case 'margin':
          final sides = value.split(RegExp(r'\s+'));
          marginTop = length(sides[0]);
          marginBottom = length(sides.length > 2 ? sides[2] : sides[0]);
          marginLeft = length(
            sides.length > 3
                ? sides[3]
                : sides.length > 1
                ? sides[1]
                : sides[0],
          );
        case 'margin-top':
          marginTop = length(value);
        case 'margin-bottom':
          marginBottom = length(value);
        case 'margin-left':
          marginLeft = length(value);
      }
    });
  }

  /// In units of the font size; null for what cannot be told (`auto`, `inherit`).
  static double? length(String value) {
    final match = RegExp(r'^(-?\d*\.?\d+)(em|rem|ex|px|pt|%|)$').firstMatch(value);
    if (match == null) return null;
    final number = double.tryParse(match[1]!);
    if (number == null) return null;
    return switch (match[2]) {
      'px' => number / 16,
      'pt' => number / 12,
      '%' => number / 100,
      'ex' => number / 2,
      '' => number == 0 ? 0 : null,
      _ => number,
    };
  }
}

class _Rule {
  const _Rule(this.tag, this.id, this.classes, this.declarations);
  final String? tag;
  final String? id;
  final Set<String> classes;
  final Map<String, String> declarations;

  int get weight => (id == null ? 0 : 100) + classes.length * 10 + (tag == null ? 0 : 1);

  bool matches(dom.Element e) =>
      (tag == null || tag == e.localName) && (id == null || id == e.id) && classes.every(e.classes.contains);
}

/// Simple selectors only (`p`, `.first`, `p.first`, `#id`), which is what books are made with; others are ignored.
class StyleSheet {
  const StyleSheet._(this._rules);
  static const empty = StyleSheet._([]);
  final List<_Rule> _rules;

  factory StyleSheet.parse(String source) {
    final css = source.replaceAll(RegExp(r'/\*.*?\*/', dotAll: true), '').replaceAll(RegExp(r'<!--|-->'), '');
    final rules = <_Rule>[];
    var at = 0;
    while (at < css.length) {
      final open = css.indexOf('{', at);
      if (open < 0) break;
      // The end of the block, with the nested ones of @media and the like.
      var depth = 1;
      var close = open + 1;
      while (close < css.length && depth > 0) {
        if (css[close] == '{') depth++;
        if (css[close] == '}') depth--;
        close++;
      }
      // `@charset "utf-8";` and `@import …;` end before the selector.
      final prelude = css.substring(at, open).split(';').last.trim();
      final body = css.substring(open + 1, depth == 0 ? close - 1 : close);
      at = close;
      if (prelude.startsWith('@')) continue;
      final declarations = declare(body);
      if (declarations.isEmpty) continue;
      for (final selector in prelude.split(',')) {
        final match = RegExp(r'^([a-zA-Z][\w-]*|\*)?(#[\w-]+)?((?:\.[\w-]+)*)$').firstMatch(selector.trim());
        if (match == null || match[0]!.isEmpty) continue;
        final tag = match[1]?.toLowerCase();
        rules.add(
          _Rule(tag == '*' ? null : tag, match[2]?.substring(1), {
            for (final name in match[3]!.split('.'))
              if (name.isNotEmpty) name,
          }, declarations),
        );
      }
    }
    return StyleSheet._(rules);
  }

  static StyleSheet merge(List<StyleSheet> sheets) {
    if (sheets.isEmpty) return empty;
    final rules = [for (final sheet in sheets) ...sheet._rules];
    // The more specific rule wins, the later one among equals.
    final order = List.generate(rules.length, (i) => i)
      ..sort((a, b) => rules[a].weight != rules[b].weight ? rules[a].weight - rules[b].weight : a - b);
    return StyleSheet._([for (final i in order) rules[i]]);
  }

  static Map<String, String> declare(String body) => {
    for (final part in body.split(';'))
      if (part.indexOf(':') case final colon when colon > 0)
        part.substring(0, colon).trim().toLowerCase(): part
            .substring(colon + 1)
            .replaceAll('!important', '')
            .trim()
            .toLowerCase(),
  };

  ElementCss of(dom.Element e) {
    final css = ElementCss();
    for (final rule in _rules) {
      if (rule.matches(e)) css.apply(rule.declarations);
    }
    final own = e.attributes['style'];
    if (own != null) css.apply(declare(own));
    final align = e.attributes['align'];
    if (align != null && css.align == null) css.apply({'text-align': align.toLowerCase()});
    return css;
  }
}
