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
import 'viewer_screen.dart';

class _PostItem {
  final String name;
  final String path;
  final GithubFile? file;
  final String title;
  final String dateText;
  final DateTime? date;
  final bool draft;
  final bool pinned;
  final bool unlisted;

  const _PostItem({
    required this.name,
    required this.path,
    this.file,
    required this.title,
    this.dateText = '',
    this.date,
    this.draft = false,
    this.pinned = false,
    this.unlisted = false,
  });

  String get slug => name.substring(0, name.length - 3);
}

/// Lists the articles in the itouSouta.me repo (`content/blog/*.md`) and
/// opens them in the regular viewer/editor — where "寫回 GitHub" commits
/// straight to the default branch. Also creates new (draft) articles.
class BlogPostsScreen extends StatefulWidget {
  const BlogPostsScreen({super.key});

  @override
  State<BlogPostsScreen> createState() => _BlogPostsScreenState();
}

class _BlogPostsScreenState extends State<BlogPostsScreen> {
  String? _token;
  String _branch = '';
  List<_PostItem> _posts = [];
  bool _loading = true;
  bool _busy = false;
  bool _needsLogin = false;
  String? _error;
  int _loaded = 0;
  int _total = 0;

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
        BlogSite.owner,
        BlogSite.repo,
      );
      final entries = await GithubApi.listDirectory(
        token,
        BlogSite.owner,
        BlogSite.repo,
        BlogSite.postsDir,
        branch: _branch,
      );
      final files = entries
          .where((e) => !e.isDirectory && e.name.toLowerCase().endsWith('.md'))
          .toList();
      if (mounted) setState(() => _total = files.length);

      final items = <_PostItem>[];
      // A few at a time: fast enough, and gentle on the API rate limit.
      const batch = 4;
      for (var i = 0; i < files.length; i += batch) {
        final chunk = files.skip(i).take(batch);
        items.addAll(
          await Future.wait(chunk.map((e) => _fetchItem(token!, e))),
        );
        if (!mounted) return;
        setState(() => _loaded = items.length);
      }
      items.sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        final ad = a.date, bd = b.date;
        if (ad != null && bd != null) {
          final cmp = bd.compareTo(ad);
          if (cmp != 0) return cmp;
        } else if (ad != null || bd != null) {
          return ad == null ? 1 : -1;
        }
        return a.name.compareTo(b.name);
      });
      if (!mounted) return;
      setState(() {
        _posts = items;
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

  Future<_PostItem> _fetchItem(String token, GithubDirEntry entry) async {
    try {
      final file = await GithubApi.getFile(
        token,
        BlogSite.postRef(
          entry.name.substring(0, entry.name.length - 3),
          branch: _branch,
        ),
      );
      final doc = BlogDoc.parse(file.content);
      final title = doc.scalar('title').trim();
      final dateText = doc.scalar('date').trim();
      return _PostItem(
        name: entry.name,
        path: entry.path,
        file: file,
        title: title.isEmpty ? entry.name : title,
        dateText: dateText.length >= 10 ? dateText.substring(0, 10) : dateText,
        date: DateTime.tryParse(dateText),
        draft: doc.flag('draft'),
        pinned: doc.flag('pinned'),
        unlisted: doc.flag('unlisted'),
      );
    } catch (_) {
      return _PostItem(name: entry.name, path: entry.path, title: entry.name);
    }
  }

  Future<void> _open(GithubFile file, String path, String title) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ViewerScreen(
          title: title,
          content: file.content,
          source: RecentDocSource.url,
          sourceRef: BlogSite.blobUrl(_branch, path),
          githubLinkContext: GithubLinkContext.fromFile(
            BlogSite.owner,
            BlogSite.repo,
            file,
          ),
        ),
      ),
    );
    if (mounted) _load();
  }

  Future<void> _openItem(_PostItem item) async {
    final file = item.file;
    if (file != null) return _open(file, item.path, item.title);
    // The listing failed to load this one; try once more on demand.
    setState(() => _busy = true);
    try {
      final fresh = await GithubApi.getFile(
        _token!,
        BlogSite.postRef(item.slug, branch: _branch),
      );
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
      builder: (_) => _NewPostDialog(
        existing: _posts.map((p) => p.slug.toLowerCase()).toSet(),
      ),
    );
    if (input == null || _token == null) return;
    final (slug, title) = input;
    setState(() => _busy = true);
    try {
      final ref = BlogSite.postRef(slug, branch: _branch);
      await GithubApi.createFile(
        _token!,
        ref,
        newPostTemplate(title: title),
        message: '新增文章（草稿）：$slug',
      );
      final file = await GithubApi.getFile(_token!, ref);
      if (!mounted) return;
      await _open(file, ref.path, title);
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

  @override
  Widget build(BuildContext context) {
    final c = ItouColorsExt.of(context);
    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        title: const Text('我的部落格'),
        actions: [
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
              label: const Text('新增文章'),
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
    if (_posts.isEmpty) {
      return Center(
        child: Text('還沒有文章', style: TextStyle(color: c.mute, fontSize: 13)),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 96),
        itemCount: _posts.length,
        separatorBuilder: (_, _) => Divider(height: 1, color: c.border),
        itemBuilder: (context, index) {
          final post = _posts[index];
          return ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              post.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: c.text, fontSize: 14),
            ),
            subtitle: Text(
              [
                post.slug,
                if (post.dateText.isNotEmpty) post.dateText,
              ].join(' · '),
              style: TextStyle(color: c.mute, fontSize: 12),
            ),
            trailing: Wrap(
              spacing: 6,
              children: [
                if (post.pinned) _tag('置頂', c.blue),
                if (post.unlisted) _tag('不列出', c.dim),
                if (post.draft) _tag('草稿', ItouColors.warning),
              ],
            ),
            onTap: _busy ? null : () => _openItem(post),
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

class _NewPostDialog extends StatefulWidget {
  final Set<String> existing;

  const _NewPostDialog({required this.existing});

  @override
  State<_NewPostDialog> createState() => _NewPostDialogState();
}

class _NewPostDialogState extends State<_NewPostDialog> {
  final _slug = TextEditingController();
  final _title = TextEditingController();
  String? _slugError;
  String? _titleError;

  @override
  void dispose() {
    _slug.dispose();
    _title.dispose();
    super.dispose();
  }

  void _submit() {
    final slug = _slug.text.trim();
    final title = _title.text.trim();
    final slugError = !BlogSite.isValidSlug(slug)
        ? '只能用英數字、底線與連字號'
        : widget.existing.contains(slug.toLowerCase())
        ? '已經有同名的文章'
        : null;
    final titleError = title.isEmpty ? '請輸入標題' : null;
    if (slugError != null || titleError != null) {
      setState(() {
        _slugError = slugError;
        _titleError = titleError;
      });
      return;
    }
    Navigator.of(context).pop((slug, title));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新增文章'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _slug,
            autofocus: true,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: '檔名（網址）',
              helperText: '/writing/這一段，建立後不要改',
              errorText: _slugError,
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
        FilledButton(onPressed: _submit, child: const Text('建立草稿')),
      ],
    );
  }
}
