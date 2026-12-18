import 'package:flutter/material.dart';

import '../../services/blog_frontmatter.dart';
import '../../theme.dart';

/// Edits a blog post's frontmatter through a form instead of raw YAML.
/// Resolves with the full document text (frontmatter rewritten, body
/// untouched), or `null` when dismissed.
Future<String?> showBlogInfoSheet(
  BuildContext context, {
  required String text,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _BlogInfoSheet(text: text),
  );
}

List<String> _splitTerms(String input) => input
    .split(RegExp(r'[,，、]'))
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .toList();

class _BlogInfoSheet extends StatefulWidget {
  final String text;

  const _BlogInfoSheet({required this.text});

  @override
  State<_BlogInfoSheet> createState() => _BlogInfoSheetState();
}

class _BlogInfoSheetState extends State<_BlogInfoSheet> {
  late final BlogDoc _doc = BlogDoc.parse(widget.text);
  late final _title = TextEditingController(text: _doc.scalar('title'));
  late final _description = TextEditingController(
    text: _doc.scalar('description'),
  );
  late final _date = TextEditingController(text: _doc.scalar('date'));
  late final _categories = TextEditingController(
    text: _doc.list('categories').join(', '),
  );
  late final _tags = TextEditingController(text: _doc.list('tags').join(', '));
  late final _cover = TextEditingController(text: _doc.scalar('cover'));
  late bool _draft = _doc.flag('draft');
  late bool _pinned = _doc.flag('pinned');
  late bool _unlisted = _doc.flag('unlisted');
  String? _titleError;
  String? _dateError;

  @override
  void dispose() {
    for (final c in [_title, _description, _date, _categories, _tags, _cover]) {
      c.dispose();
    }
    super.dispose();
  }

  void _apply() {
    final title = _title.text.trim();
    final date = _date.text.trim();
    final titleError = title.isEmpty && !_draft ? '標題不能是空的' : null;
    final dateError = date.isEmpty
        ? (_draft ? null : '請填發佈日期')
        : (DateTime.tryParse(date) == null
              ? '格式不正確，例：2026-12-18T20:00:00+08:00'
              : null);
    if (titleError != null || dateError != null) {
      setState(() {
        _titleError = titleError;
        _dateError = dateError;
      });
      return;
    }
    _doc.setScalar('title', title);
    _doc.setScalar('date', date, alwaysQuote: true);
    _doc.setScalar('description', _description.text.trim());
    _doc.setList('categories', _splitTerms(_categories.text));
    _doc.setList('tags', _splitTerms(_tags.text));
    _doc.setScalar('cover', _cover.text.trim());
    _doc.setFlag('draft', _draft);
    _doc.setFlag('pinned', _pinned);
    _doc.setFlag('unlisted', _unlisted);
    Navigator.of(context).pop(_doc.serialize());
  }

  @override
  Widget build(BuildContext context) {
    final c = ItouColorsExt.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('文章資訊', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                '修改文章開頭的設定（frontmatter），不影響內文。',
                style: TextStyle(color: c.dim, fontSize: 12),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _title,
                decoration: InputDecoration(
                  labelText: '標題',
                  errorText: _titleError,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _date,
                keyboardType: TextInputType.datetime,
                decoration: InputDecoration(
                  labelText: '發佈日期',
                  helperText: '台北時間，結尾保留 +08:00',
                  errorText: _dateError,
                  suffixIcon: IconButton(
                    tooltip: '設為現在',
                    icon: const Icon(Icons.schedule_rounded),
                    onPressed: () => setState(() {
                      _date.text = taipeiIso(DateTime.now());
                      _dateError = null;
                    }),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _description,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '摘要（選填）',
                  helperText: '留空會自動從內文產生',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _categories,
                decoration: const InputDecoration(
                  labelText: '分類',
                  helperText: '用逗號分隔',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _tags,
                decoration: const InputDecoration(
                  labelText: '標籤',
                  helperText: '用逗號分隔',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _cover,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: '封面圖（選填）',
                  helperText: '例：/assets/blog/my-cover.webp',
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('草稿'),
                subtitle: const Text('開啟時不會在網站上出現'),
                value: _draft,
                onChanged: (v) => setState(() => _draft = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('置頂'),
                value: _pinned,
                onChanged: (v) => setState(() => _pinned = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('不公開列出'),
                subtitle: const Text('知道網址才看得到，不進列表與搜尋'),
                value: _unlisted,
                onChanged: (v) => setState(() => _unlisted = v),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: _apply,
                      child: const Text('套用'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
