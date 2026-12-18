/// A small, lossless frontmatter editor for the itouSouta.me blog posts.
///
/// It is deliberately *not* a YAML parser: the document is split into
/// top-level `key:` entries, and only the entries a caller actually changes
/// are rewritten. Everything else — unknown keys, comments, nested maps such
/// as `translations:`, folded scalars — round-trips byte for byte, so the
/// phone editor can never silently damage metadata it doesn't understand.
library;

final _keyLine = RegExp(r'^([A-Za-z_][A-Za-z0-9_-]*)[ \t]*:(.*)$');
final _frontmatterBlock = RegExp(
  r'^---[ \t]*\r?\n(?:([\s\S]*?)\r?\n)?---[ \t]*(?:\r?\n|$)',
);

class _Entry {
  final String? key; // null = comments/blank lines before the first key
  List<String> lines;

  _Entry(this.key, this.lines);

  /// Text after the first colon, trimmed, with a trailing ` # comment` of an
  /// unquoted value removed.
  String get inline {
    final match = _keyLine.firstMatch(lines.first);
    var value = (match?.group(2) ?? '').trim();
    if (!value.startsWith('"') && !value.startsWith("'")) {
      final hash = value.indexOf(' #');
      if (hash >= 0) value = value.substring(0, hash).trimRight();
    }
    return value;
  }
}

/// Quotes [value] as a YAML scalar only when plain style would be read as
/// something else (a number, a boolean, a list marker, a comment, ...).
String yamlScalar(String value) {
  final risky =
      value.isEmpty ||
      value != value.trim() ||
      RegExp('''^[-?:,\\[\\]{}#&*!|>'"%@`]''').hasMatch(value) ||
      value.contains(': ') ||
      value.contains(' #') ||
      value.endsWith(':') ||
      value.contains('\n') ||
      value.contains('\t') ||
      RegExp(
        r'^(true|false|null|yes|no|on|off|~|[-+]?[0-9][0-9_.,]*(e[-+]?\d+)?|0x[0-9a-f]+)$',
        caseSensitive: false,
      ).hasMatch(value);
  return risky ? _doubleQuote(value) : value;
}

String _doubleQuote(String value) {
  final escaped = value
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n')
      .replaceAll('\t', r'\t');
  return '"$escaped"';
}

String _unquote(String raw) {
  final value = raw.trim();
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    final inner = value.substring(1, value.length - 1);
    return inner.replaceAllMapped(RegExp(r'\\(.)'), (m) {
      switch (m.group(1)) {
        case 'n':
          return '\n';
        case 't':
          return '\t';
        default:
          return m.group(1)!;
      }
    });
  }
  if (value.length >= 2 && value.startsWith("'") && value.endsWith("'")) {
    return value.substring(1, value.length - 1).replaceAll("''", "'");
  }
  return value;
}

List<String> _splitFlowList(String inner) {
  final items = <String>[];
  final buf = StringBuffer();
  String? quote;
  for (var i = 0; i < inner.length; i++) {
    final ch = inner[i];
    if (quote != null) {
      buf.write(ch);
      if (ch == r'\' && quote == '"' && i + 1 < inner.length) {
        buf.write(inner[++i]);
      } else if (ch == quote) {
        quote = null;
      }
    } else if (ch == '"' || ch == "'") {
      quote = ch;
      buf.write(ch);
    } else if (ch == ',') {
      items.add(buf.toString());
      buf.clear();
    } else {
      buf.write(ch);
    }
  }
  items.add(buf.toString());
  return items.map(_unquote).where((s) => s.isNotEmpty).toList();
}

/// Formats [time] as the `+08:00` ISO string the site expects for `date`.
String taipeiIso(DateTime time) {
  final tw = time.toUtc().add(const Duration(hours: 8));
  String p(int n, [int width = 2]) => n.toString().padLeft(width, '0');
  return '${p(tw.year, 4)}-${p(tw.month)}-${p(tw.day)}'
      'T${p(tw.hour)}:${p(tw.minute)}:${p(tw.second)}+08:00';
}

class BlogDoc {
  final List<_Entry> _entries;
  final String body;
  final String _newline;

  /// Whether the source started with a complete `---` ... `---` block.
  final bool hasFrontmatter;

  BlogDoc._(this._entries, this.body, this._newline, this.hasFrontmatter);

  factory BlogDoc.parse(String text) {
    final newline = text.contains('\r\n') ? '\r\n' : '\n';
    final match = _frontmatterBlock.firstMatch(text);
    if (match == null) {
      return BlogDoc._([], text, newline, false);
    }
    final entries = <_Entry>[];
    final block = match.group(1);
    if (block != null) {
      for (final line in block.split(RegExp(r'\r?\n'))) {
        final key = _keyLine.firstMatch(line)?.group(1);
        if (key != null) {
          entries.add(_Entry(key, [line]));
        } else if (entries.isEmpty) {
          entries.add(_Entry(null, [line]));
        } else {
          entries.last.lines.add(line);
        }
      }
    }
    return BlogDoc._(entries, text.substring(match.end), newline, true);
  }

  _Entry? _find(String key) {
    for (final entry in _entries) {
      if (entry.key == key) return entry;
    }
    return null;
  }

  bool has(String key) => _find(key) != null;

  /// The scalar value of [key], or `''` when missing.
  String scalar(String key) {
    final entry = _find(key);
    if (entry == null) return '';
    final inline = entry.inline;
    if (RegExp(r'^[|>][+-]?$').hasMatch(inline)) {
      final rest = entry.lines
          .skip(1)
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty);
      return rest.join(inline.startsWith('>') ? ' ' : '\n');
    }
    return _unquote(inline);
  }

  bool flag(String key) => scalar(key).toLowerCase() == 'true';

  List<String> list(String key) {
    final entry = _find(key);
    if (entry == null) return const [];
    final inline = entry.inline;
    if (inline.startsWith('[') && inline.endsWith(']')) {
      return _splitFlowList(inline.substring(1, inline.length - 1));
    }
    if (inline.isNotEmpty) return [_unquote(inline)];
    return [
      for (final line in entry.lines.skip(1))
        if (RegExp(r'^\s*-\s+(.*)$').firstMatch(line) case final m?)
          _unquote(m.group(1)!),
    ].where((s) => s.isNotEmpty).toList();
  }

  void _put(String key, List<String>? lines) {
    final entry = _find(key);
    if (lines == null) {
      _entries.removeWhere((e) => e.key == key);
    } else if (entry != null) {
      entry.lines = lines;
    } else {
      _entries.add(_Entry(key, lines));
    }
  }

  /// Sets [key] to [value]; an empty value removes the key. Unchanged values
  /// are left untouched so exotic YAML (folded scalars, comments) survives.
  void setScalar(String key, String value, {bool alwaysQuote = false}) {
    if (has(key) && scalar(key) == value) return;
    if (value.isEmpty) {
      _put(key, null);
      return;
    }
    _put(key, [
      '$key: ${alwaysQuote ? _doubleQuote(value) : yamlScalar(value)}',
    ]);
  }

  void setList(String key, List<String> items) {
    final cleaned = items.map((s) => s.trim()).where((s) => s.isNotEmpty);
    final next = cleaned.toList();
    if (has(key) && _sameList(list(key), next)) return;
    if (next.isEmpty) {
      _put(key, null);
      return;
    }
    _put(key, ['$key:', for (final item in next) '  - ${yamlScalar(item)}']);
  }

  /// `true` writes `key: true`; `false` writes `key: false` only if the key
  /// already exists (so toggling off keeps an explicit `draft: false`).
  void setFlag(String key, bool value) {
    if (flag(key) == value) return; // a missing key already means false
    _put(key, ['$key: $value']);
  }

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  String serialize() {
    final nl = _newline;
    final lines = [for (final entry in _entries) ...entry.lines];
    final head = lines.isEmpty
        ? '---$nl---$nl'
        : '---$nl${lines.join(nl)}$nl---$nl';
    return '$head$body';
  }
}

/// Blocking problems that would make the site build fail (or hide the post)
/// if [text] were committed to `content/blog/<slug>.md`. Drafts only need a
/// valid filename — the site skips them before checking title and date.
List<String> validateBlogPost({required String text, required String path}) {
  final errors = <String>[];
  final file = path.split('/').last;
  final slug = file.toLowerCase().endsWith('.md')
      ? file.substring(0, file.length - 3)
      : file;
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(slug) ||
      !file.toLowerCase().endsWith('.md')) {
    errors.add('檔名「$file」只能用英數字、底線與連字號，且副檔名要是 .md');
  }
  final doc = BlogDoc.parse(text);
  if (doc.hasFrontmatter && doc.flag('draft')) return errors;
  if (!doc.hasFrontmatter) {
    errors.add('開頭缺少 frontmatter（--- 包起來的設定區塊）');
    return errors;
  }
  if (doc.scalar('title').trim().isEmpty) errors.add('缺少 title（文章標題）');
  final date = doc.scalar('date').trim();
  if (date.isEmpty) {
    errors.add('缺少 date（發佈日期）');
  } else if (DateTime.tryParse(date) == null) {
    errors.add('date 格式不正確：$date（例：2026-12-18T20:00:00+08:00）');
  }
  return errors;
}

/// The initial content of a new post: a draft, so nothing goes live until
/// the author turns `draft` off.
String newPostTemplate({required String title, DateTime? now}) {
  final doc = BlogDoc.parse('');
  doc.setScalar('title', title);
  doc.setScalar('date', taipeiIso(now ?? DateTime.now()), alwaysQuote: true);
  doc.setFlag('draft', true);
  return '${doc.serialize()}\n開始寫吧。\n';
}
