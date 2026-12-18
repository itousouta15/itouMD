import 'package:flutter/material.dart';

import '../services/blog_frontmatter.dart';
import '../services/blog_site.dart';
import '../services/github_account.dart';
import '../services/github_api.dart';
import '../services/github_link_rewriter.dart';
import '../services/recent_docs.dart';
import '../theme.dart';
import '../widgets/loader_ring.dart';
import 'github_account_screen.dart';
import 'github_repo_picker_screen.dart';
import 'viewer_screen.dart';

/// Above this many Markdown files in a folder, titles are not pre-fetched
/// (one request per file); rows show the file name and load on tap.
const _maxMetadataFetch = 40;

class _Item {
  final String name;
  final String path;
  final bool isDir;
  final GithubFile? file;
  final String title;
  final String dateText;
  final DateTime? date;
  final bool draft;
  final bool pinned;
  final bool unlisted;

  const _Item({
    required this.name,
    required this.path,
    this.isDir = false,
    this.file,
    required this.title,
    this.dateText = '',
    this.date,
    this.draft = false,
    this.pinned = false,
    this.unlisted = false,
  });
}

/// Browses the Markdown files of a GitHub repo folder and opens them in the
/// regular viewer/editor, where "寫回 GitHub" commits straight to the default
/// branch. Starts at the itouSouta.me blog; any repo/folder can be browsed.
class BlogPostsScreen extends StatefulWidget {
  final String owner;
  final String repo;

  /// Folder inside the repo, no leading/trailing slash (`''` = repo root).
  final String dir;

  const BlogPostsScreen({
    super.key,
    this.owner = BlogSite.owner,
    this.repo = BlogSite.repo,
    this.dir = BlogSite.postsDir,
  });

  @override
  State<BlogPostsScreen> createState() => _BlogPostsScreenState();
}

class _BlogPostsScreenState extends State<BlogPostsScreen> {
  String? _token;
  String _branch = '';
  List<_Item> _items = [];
  bool _loading = true;
  bool _busy = false;
  bool _needsLogin = false;
  String? _error;
  int _loaded = 0;
  int _total = 0;

  /// The site's `content/blog` folder gets the strict-slug rules and the
  /// draft article template; everywhere else a plain Markdown file is made.
  bool get _isSiteBlogDir =>
      BlogSite.isPostLocation(widget.owner, widget.repo, '${widget.dir}/x.md');

  String get _screenTitle {
    if (_isSiteBlogDir && widget.dir == BlogSite.postsDir) return '我的部落格';
    return widget.dir.isEmpty ? widget.repo : '${widget.repo}/${widget.dir}';
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _needsLogin = false;
      _loaded = 0;
      _total = 0;
    });
    try {
      String? token;
      try {
        token = await GithubAccount.getToken();
      } catch (_) {
        token = null;
      }
      if (token == null || token.isEmpty) {
        if (!mounted) return;
        setState(() {
          _needsLogin = true;
          _loading = false;
        });
        return;
      }
      _token = token;
      _branch = await GithubApi.getDefaultBranch(
        token,
        widget.owner,
        widget.repo,
      );
      final entries = await GithubApi.listDirectory(
        token,
        widget.owner,
        widget.repo,
        widget.dir,
        branch: _branch,
      );
      final dirs =
          entries
              .where((e) => e.isDirectory)
              .map(
                (e) => _Item(
                  name: e.name,
                  path: e.path,
                  isDir: true,
                  title: e.name,
                ),
              )
              .toList()
            ..sort(
              (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
            );
      final files = entries
          .where((e) => !e.isDirectory && e.name.toLowerCase().endsWith('.md'))
          .toList();
      final fetchMeta = files.length <= _maxMetadataFetch;
      if (mounted) setState(() => _total = fetchMeta ? files.length : 0);

      final docs = <_Item>[];
      if (fetchMeta) {
        // A few at a time: fast enough, and gentle on the API rate limit.
        const batch = 4;
        for (var i = 0; i < files.length; i += batch) {
          final chunk = files.skip(i).take(batch);
          docs.addAll(
            await Future.wait(chunk.map((e) => _fetchItem(token!, e))),
          );
          if (!mounted) return;
          setState(() => _loaded = docs.length);
        }
      } else {
        docs.addAll(
          files.map((e) => _Item(name: e.name, path: e.path, title: e.name)),
        );
      }
      docs.sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        final ad = a.date, bd = b.date;
        if (ad != null && bd != null) {
          final cmp = bd.compareTo(ad);
          if (cmp != 0) return cmp;
        } else if (ad != null || bd != null) {
          return ad == null ? 1 : -1;
        }
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      if (!mounted) return;
      setState(() {
        _items = [...dirs, ...docs];
        _loading = false;
      });
    } on GithubApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = '讀不到文章清單，再試一次看看 (´;ω;`)';
        _loading = false;
      });
    }
  }

  GithubFileRef _ref(String path) => GithubFileRef(
    owner: widget.owner,
    repo: widget.repo,
    branch: _branch,
    path: path,
  );

  Future<_Item> _fetchItem(String token, GithubDirEntry entry) async {
    try {
      final file = await GithubApi.getFile(token, _ref(entry.path));
      final doc = BlogDoc.parse(file.content);
      var title = doc.scalar('title').trim();
      if (title.isEmpty) {
        final heading = RegExp(
          r'^#\s+(.+)$',
          multiLine: true,
        ).firstMatch(doc.body);
        title = heading?.group(1)?.trim() ?? entry.name;
      }
      final dateText = doc.scalar('date').trim();
      return _Item(
        name: entry.name,
        path: entry.path,
        file: file,
        title: title,
        dateText: dateText.length >= 10 ? dateText.substring(0, 10) : dateText,
        date: DateTime.tryParse(dateText),
        draft: doc.flag('draft'),
        pinned: doc.flag('pinned'),
        unlisted: doc.flag('unlisted'),
      );
    } catch (_) {
      return _Item(name: entry.name, path: entry.path, title: entry.name);
    }
  }

  Future<void> _open(GithubFile file, String path, String title) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ViewerScreen(
          title: title,
          content: file.content,
          source: RecentDocSource.url,
          sourceRef: BlogSite.blobUrl(widget.owner, widget.repo, _branch, path),
          githubLinkContext: GithubLinkContext.fromFile(
            widget.owner,
            widget.repo,
            file,
          ),
        ),
      ),
    );
    if (mounted) _load();
  }

  Future<void> _openItem(_Item item) async {
    if (item.isDir) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => BlogPostsScreen(
            owner: widget.owner,
            repo: widget.repo,
            dir: item.path,
          ),
        ),
      );
      return;
    }
    final file = item.file;
    if (file != null) return _open(file, item.path, item.title);
    // Not pre-fetched (large folder, or the listing failed): fetch on demand.
    setState(() => _busy = true);
    try {
      final fresh = await GithubApi.getFile(_token!, _ref(item.path));
      if (!mounted) return;
      await _open(fresh, item.path, item.title);
    } on GithubApiException catch (e) {
      _toast(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _createPost() async {
    final input = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _NewFileDialog(
        strictSlug: _isSiteBlogDir,
        existing: _items.map((p) => p.name.toLowerCase()).toSet(),
      ),
    );
    if (input == null || _token == null) return;
    final (fileName, title) = input;
    final path = widget.dir.isEmpty ? fileName : '${widget.dir}/$fileName';
    setState(() => _busy = true);
    try {
      final ref = _ref(path);
      await GithubApi.createFile(
        _token!,
        ref,
        _isSiteBlogDir ? newPostTemplate(title: title) : '# $title\n\n',
        message: _isSiteBlogDir ? '新增文章（草稿）：$fileName' : '新增 $fileName',
      );
      final file = await GithubApi.getFile(_token!, ref);
      if (!mounted) return;
      await _open(file, path, title);
    } on GithubApiException catch (e) {
      _toast(e.message);
    } catch (_) {
      _toast('新增失敗，再試一次看看 (´;ω;`)');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _login() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const GithubAccountScreen()),
    );
    if (mounted) _load();
  }

  Future<void> _switchRepo() async {
    final token = _token;
    if (token == null) return;
    final picked = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => GithubRepoPickerScreen(token: token)),
    );
    if (picked == null || !mounted) return;
    final parts = picked.split('/');
    if (parts.length != 2) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            BlogPostsScreen(owner: parts[0], repo: parts[1], dir: ''),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = ItouColorsExt.of(context);
    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        title: Text(_screenTitle, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '切換 Repo',
            icon: const Icon(Icons.folder_open_outlined),
            onPressed: _token == null || _busy ? null : _switchRepo,
          ),
          IconButton(
            tooltip: '重新整理',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _loading || _busy ? null : _load,
          ),
        ],
      ),
      floatingActionButton: _token == null || _loading
          ? null
          : FloatingActionButton.extended(
              onPressed: _busy ? null : _createPost,
              icon: const Icon(Icons.edit_note_rounded),
              label: Text(_isSiteBlogDir ? '新增文章' : '新增 Markdown'),
            ),
      body: Stack(
        children: [
          _buildBody(c),
          if (_busy)
            const Positioned.fill(
              child: ColoredBox(
                color: Color(0x55000000),
                child: Center(child: LoaderRing()),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBody(ItouColors c) {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const LoaderRing(),
            if (_total > 0) ...[
              const SizedBox(height: 12),
              Text(
                '讀取文章 $_loaded/$_total',
                style: TextStyle(color: c.dim, fontSize: 12),
              ),
            ],
          ],
        ),
      );
    }
    if (_needsLogin || _error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _needsLogin ? '編輯文章需要先連結 GitHub 帳號' : _error!,
                textAlign: TextAlign.center,
                style: _needsLogin
                    ? TextStyle(color: c.dim, fontSize: 13)
                    : const TextStyle(color: ItouColors.danger, fontSize: 13),
              ),
              const SizedBox(height: 16),
              _needsLogin
                  ? FilledButton(onPressed: _login, child: const Text('連結帳號'))
                  : OutlinedButton(onPressed: _load, child: const Text('重試')),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: Text(
          '這裡沒有 Markdown 檔案或資料夾',
          style: TextStyle(color: c.mute, fontSize: 13),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 96),
        itemCount: _items.length,
        separatorBuilder: (_, _) => Divider(height: 1, color: c.border),
        itemBuilder: (context, index) {
          final item = _items[index];
          if (item.isDir) {
            return ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.folder_outlined, size: 20, color: c.dim),
              title: Text(
                item.name,
                style: TextStyle(color: c.text, fontSize: 14),
              ),
              onTap: _busy ? null : () => _openItem(item),
            );
          }
          return ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: c.text, fontSize: 14),
            ),
            subtitle: Text(
              [
                item.name,
                if (item.dateText.isNotEmpty) item.dateText,
              ].join(' · '),
              style: TextStyle(color: c.mute, fontSize: 12),
            ),
            trailing: Wrap(
              spacing: 6,
              children: [
                if (item.pinned) _tag('置頂', c.blue),
                if (item.unlisted) _tag('不列出', c.dim),
                if (item.draft) _tag('草稿', ItouColors.warning),
              ],
            ),
            onTap: _busy ? null : () => _openItem(item),
          );
        },
      ),
    );
  }

  Widget _tag(String label, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(border: Border.all(color: color)),
    child: Text(label, style: TextStyle(color: color, fontSize: 11)),
  );
}

class _NewFileDialog extends StatefulWidget {
  final bool strictSlug;
  final Set<String> existing;

  const _NewFileDialog({required this.strictSlug, required this.existing});

  @override
  State<_NewFileDialog> createState() => _NewFileDialogState();
}

class _NewFileDialogState extends State<_NewFileDialog> {
  final _name = TextEditingController();
  final _title = TextEditingController();
  String? _nameError;
  String? _titleError;

  @override
  void dispose() {
    _name.dispose();
    _title.dispose();
    super.dispose();
  }

  void _submit() {
    var name = _name.text.trim();
    if (name.toLowerCase().endsWith('.md')) {
      name = name.substring(0, name.length - 3);
    }
    final title = _title.text.trim();
    final fileName = '$name.md';
    final nameError = name.isEmpty || name.contains('/')
        ? '請輸入檔名（不含資料夾）'
        : widget.strictSlug && !BlogSite.isValidSlug(name)
        ? '只能用英數字、底線與連字號'
        : widget.existing.contains(fileName.toLowerCase())
        ? '已經有同名的檔案'
        : null;
    final titleError = title.isEmpty ? '請輸入標題' : null;
    if (nameError != null || titleError != null) {
      setState(() {
        _nameError = nameError;
        _titleError = titleError;
      });
      return;
    }
    Navigator.of(context).pop((fileName, title));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.strictSlug ? '新增文章' : '新增 Markdown'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: widget.strictSlug ? '檔名（網址）' : '檔名',
              helperText: widget.strictSlug
                  ? '/writing/這一段，建立後不要改'
                  : '會自動加上 .md',
              errorText: _nameError,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _title,
            decoration: InputDecoration(
              labelText: '標題',
              errorText: _titleError,
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.strictSlug ? '建立草稿' : '建立'),
        ),
      ],
    );
  }
}
