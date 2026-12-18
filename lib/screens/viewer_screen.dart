import 'dart:convert';
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderEditable;
import 'package:flutter/services.dart';
import 'package:flutter_highlight/flutter_highlight.dart';
import 'package:flutter_highlight/themes/atom-one-dark.dart';
import 'package:flutter_highlight/themes/atom-one-light.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:highlight/highlight.dart' show highlight;
import 'package:highlight/languages/all.dart' show allLanguages;
import 'package:html/dom.dart' as dom;
import 'package:url_launcher/url_launcher.dart';

import '../services/blog_access.dart';
import '../services/blog_frontmatter.dart';
import '../services/blog_site.dart';
import '../services/github_account.dart';
import '../services/collab_session.dart';
import '../services/github_api.dart';
import '../services/github_link_rewriter.dart';
import '../services/hackmd_account.dart';
import '../services/hackmd_api.dart';
import '../services/local_file_saver.dart';
import '../services/markdown_editor_actions.dart';
import '../services/markdown_renderer.dart';
import '../services/note_cache.dart';
import '../services/reader_prefs.dart';
import '../services/recent_docs.dart';
import '../services/sync_history.dart';
import '../services/sync_prefs.dart';
import '../theme.dart';
import '../widgets/loader_ring.dart';
import 'conflict_screen.dart';
import 'github_account_screen.dart';
import 'hackmd_account_screen.dart';
import 'viewer/ai_assistant_sheet.dart';
import 'viewer/blog_info_sheet.dart';
import 'viewer/editor_toolbar.dart';
import 'viewer/markdown_list_formatter.dart';
import 'viewer/network_image_sniffer.dart';
import 'viewer/reader_settings_sheet.dart';

var _highlightLanguagesRegistered = false;

/// `highlight.parse` falls back to plain text for an unregistered language
/// rather than throwing, but it only knows about languages we've registered
/// — do it once, lazily, instead of at every `pre` block render.
void _ensureHighlightLanguagesRegistered() {
  if (_highlightLanguagesRegistered) return;
  highlight.registerLanguages(allLanguages);
  _highlightLanguagesRegistered = true;
}

class ViewerScreen extends StatefulWidget {
  final String title;
  final String content;
  final RecentDocSource source;
  final String? sourceRef;

  /// Where this content was fetched from within a GitHub repo, if it was —
  /// used to resolve the relative links/images inside it into absolute
  /// GitHub URLs. `null` for anything not opened via [GithubApi].
  final GithubLinkContext? githubLinkContext;

  /// The local file this doc was opened from, if any — the sandbox copy path
  /// (`file_picker`'s `path`) and/or the platform's original-file reference
  /// (`identifier`, an Android `content://` Uri or iOS NSURL). Used to offer
  /// "存回原檔" in place of a forced save-as.
  final String? localPath;
  final String? localUri;

  /// Owned by the Cloud route. Collaboration drafts never enter the paste/URL recents cache.
  final CollabSession? collaboration;

  const ViewerScreen({
    super.key,
    required this.title,
    required this.content,
    this.source = RecentDocSource.paste,
    this.sourceRef,
    this.githubLinkContext,
    this.localPath,
    this.localUri,
    this.collaboration,
  });

  @override
  State<ViewerScreen> createState() => _ViewerScreenState();
}

class _ViewerScreenState extends State<ViewerScreen>
    with WidgetsBindingObserver {
  ReaderPrefs _prefs = const ReaderPrefs();
  // Parsing runs on a background isolate (see [convertMarkdownToHtml]) so
  // opening a large document doesn't freeze the navigation transition; null
  // just means "still converting", shown as a loading state below.
  String? _html;
  int _renderVersion = 0;
  bool _receivingCollaboration = false;
  bool _leaving = false;
  late String _content = widget.content;
  late final _editController = TextEditingController(text: widget.content);
  final _editFocusNode = FocusNode();
  // Syncs the editor's inner scroll position to the line-number gutter.
  final _editScrollController = ScrollController();
  // The reader view's scroll position — used to jump back to the line that
  // was being edited after leaving edit mode.
  final _readerScrollController = ScrollController();
  int _lineCount = 1;
  // The markdown line to land on when the reader re-renders after editing.
  int? _scrollToLine;
  bool _editing = false;
  bool _syncingToHackmd = false;
  bool _syncingToGithub = false;
  // Resolved lazily on first sync/open-refresh (custom-aliased HackMD URLs
  // need a notes-list lookup to find their real id, and team notes need the
  // team path too) and cached so repeat syncs don't re-fetch everything.
  ResolvedNote? _hackmdResolved;
  // The cloud copy this viewer was *loaded* with (`widget.content`). The
  // sync conflict check compares the current remote against this — not
  // against the user's in-progress edits — so editing locally without
  // anyone else touching the note still syncs cleanly. Deliberately NOT
  // updated by the open-time auto-refresh: if the remote changed after this
  // note was loaded, the conflict warning must still fire, even when the
  // app already auto-loaded the newer copy.
  late String _baselineContent = widget.content;

  /// The most recent text known to be saved back to the original local file
  /// (starts as the content the file had when opened). "完成編輯" only
  /// writes back when the edited text differs from this, so re-saving the
  /// same text is skipped but a change back to the originally-opened content
  /// is still written.
  late String _lastSavedContent = widget.content;

  /// Whether this doc was fetched from a `hackmd.io` URL — the only source
  /// a "sync back to the cloud" action makes sense for.
  bool get _isHackmdDoc {
    final ref = widget.sourceRef;
    if (widget.source != RecentDocSource.url || ref == null) return false;
    return Uri.tryParse(ref)?.host == 'hackmd.io';
  }

  /// Whether this doc was fetched from a `github.com` URL — the only source
  /// a "write back to GitHub" action makes sense for.
  bool get _isGithubDoc {
    final ref = widget.sourceRef;
    if (widget.source != RecentDocSource.url || ref == null) return false;
    return GithubApi.parseUrl(ref) != null;
  }

  /// Whether the signed-in GitHub account owns the blog; resolved once in
  /// [initState] for GitHub documents (see [BlogAccess]).
  bool _blogOwner = false;

  /// The GitHub file this doc was opened from, when it is a Markdown file
  /// and the signed-in account is the owner — it then gets frontmatter
  /// editing and image upload, in any repo.
  GithubFileRef? get _ownerArticle {
    if (!_blogOwner || !_isGithubDoc) return null;
    final target = GithubApi.parseUrl(widget.sourceRef!);
    if (target == null || !target.path.toLowerCase().endsWith('.md')) {
      return null;
    }
    return target;
  }

  bool get _isOwnerArticle => _ownerArticle != null;

  /// Additionally an article of the itouSouta.me site (`content/blog/*.md`):
  /// a commit there is checked so it cannot break the site build.
  bool get _isSiteBlogPost {
    final target = _ownerArticle;
    return target != null && BlogSite.isPostRef(target);
  }

  /// Whether this doc was opened from a file on the device (vs. pasted or
  /// fetched from a URL) — the only source a "存回原檔" action makes sense
  /// for.
  bool get _isLocalFile => widget.localPath != null || widget.localUri != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.collaboration?.addListener(_collaborationChanged);
    ReaderPrefs.load().then((loaded) {
      if (mounted) setState(() => _prefs = loaded);
    });
    _editController.addListener(_onEditChanged);
    _render(_content);
    _maybeRefreshFromCloud();
    if (_isGithubDoc) {
      BlogAccess.isOwner().then((owner) {
        if (mounted && owner) setState(() => _blogOwner = true);
      });
    }
  }

  /// Keeps the line-number gutter's count in sync with the edited text.
  void _onEditChanged() {
    final count = '\n'.allMatches(_editController.text).length + 1;
    if (count != _lineCount) setState(() => _lineCount = count);
    if (!_receivingCollaboration && _editing) {
      widget.collaboration?.edit(_editController.text);
    }
  }

  // Gutter text: each logical line's number, followed by blank rows for every
  // extra visual row that line wraps onto in the editor.
  final _editFieldKey = GlobalKey();
  String? _measuredText;
  double? _measuredWidth;
  String? _measuredGutter;
  double _latestGutterWidth = 0;
  bool _measureScheduled = false;

  RenderEditable? _findEditable(RenderObject? r) {
    if (r == null) return null;
    if (r is RenderEditable) return r;
    RenderEditable? found;
    r.visitChildren((child) => found ??= _findEditable(child));
    return found;
  }

  /// Asks the real editor where each logical line starts (caret position),
  /// so the gutter matches the actual wrapping instead of an estimate.
  String? _measureGutter(RenderEditable render, String text) {
    final lh = render.preferredLineHeight;
    if (lh <= 0) return null;
    final lines = text.split('\n');
    final tops = <double>[];
    var off = 0;
    for (final line in lines) {
      tops.add(render.getLocalRectForCaret(TextPosition(offset: off)).top);
      off += line.length + 1;
    }
    final endTop = render
        .getLocalRectForCaret(TextPosition(offset: text.length))
        .top;
    final buf = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      if (i > 0) buf.write('\n');
      buf.write(i + 1);
      final rows = i < lines.length - 1
          ? ((tops[i + 1] - tops[i]) / lh).round()
          : ((endTop - tops[i]) / lh).round() + 1;
      for (var r = 1; r < rows; r++) {
        buf.write('\n');
      }
    }
    return buf.toString();
  }

  void _scheduleGutterMeasure(String text, double width) {
    _latestGutterWidth = width;
    if (text == _measuredText && width == _measuredWidth) return;
    if (_measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted || !_editing) return;
      final render = _findEditable(
        _editFieldKey.currentContext?.findRenderObject(),
      );
      if (render == null || !render.hasSize) return;
      final cur = _editController.text;
      String? result;
      try {
        result = _measureGutter(render, cur);
      } catch (_) {
        return;
      }
      if (result == null) return;
      _measuredText = cur;
      _measuredWidth = _latestGutterWidth;
      _measuredGutter = result;
      setState(() {});
    });
  }

  /// Gutter text from the editor's real layout. `layoutKey` only identifies
  /// when the layout may have changed (screen size / font size) so it gets
  /// re-measured; it is never used to compute wrapping. Until the next
  /// measurement lands (one frame), the previous result stays on screen.
  String _gutterText(String text, double layoutKey) {
    _scheduleGutterMeasure(text, layoutKey);
    return _measuredGutter ?? '1';
  }

  void _collaborationChanged() {
    if (!mounted) return;
    final text = widget.collaboration!.draft.text;
    if (_editController.text != text) {
      _receivingCollaboration = true;
      _editController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      _receivingCollaboration = false;
      _content = text;
      if (!_editing) _render(text);
    }
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && widget.collaboration != null) {
      unawaited(widget.collaboration!.flush());
    }
  }

  Future<void> _leaveCollaboration() async {
    if (_leaving) return;
    final session = widget.collaboration!;
    if (session.busy) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('同步進行中，請稍候；連線會在逾時後結束。')));
      return;
    }
    setState(() => _leaving = true);
    final saved = await session.flush();
    if (!mounted) return;
    setState(() => _leaving = false);
    if (!saved) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('草稿尚未存妥，請重試或先另存新檔。')));
      return;
    }
    // The draft is safely stored, but only pop if this screen is still on top:
    // a route pushed while the save was pending must not be dismissed instead.
    if (ModalRoute.of(context)?.isCurrent ?? false) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _syncCollaboration() async {
    await widget.collaboration!.synchronize((base, local, remote) async {
      if (!mounted) return null;
      final outcome = await Navigator.of(context).push<MergeOutcome>(
        MaterialPageRoute(
          builder: (_) => ConflictScreen(
            base: base,
            local: local,
            remote: remote,
            allowOverwrite: false,
          ),
        ),
      );
      return mounted ? outcome?.text : null;
    });
  }

  /// 1-based line number of [offset] within [text].
  static int _lineOfOffset(String text, int offset) {
    if (offset < 0) return 1;
    final clamped = offset > text.length ? text.length : offset;
    return '\n'.allMatches(text.substring(0, clamped)).length + 1;
  }

  /// Character offset of the start of 1-based [line] within [text] — the
  /// inverse of [_lineOfOffset].
  static int _offsetOfLine(String text, int line) {
    if (line <= 1) return 0;
    var seen = 1;
    for (var i = 0; i < text.length; i++) {
      if (text[i] == '\n') {
        seen++;
        if (seen == line) return i + 1;
      }
    }
    return text.length;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.collaboration?.removeListener(_collaborationChanged);
    _editController.removeListener(_onEditChanged);
    _editController.dispose();
    _editFocusNode.dispose();
    _editScrollController.dispose();
    _readerScrollController.dispose();
    super.dispose();
  }

  /// Pulls the freshest cloud copy of a HackMD note when the doc is opened,
  /// so the user always sees the latest content even if a recent-docs copy
  /// is stale. Only refreshes when the doc is a HackMD note, the account is
  /// linked, and the user hasn't already started editing the cached copy.
  /// Failures (offline, note not owned by this account) are silent — the
  /// cached copy stays. The refresh updates what's displayed but NOT
  /// [_baselineContent], so the sync conflict check can still warn when the
  /// remote moved on after this note was loaded.
  Future<void> _maybeRefreshFromCloud() async {
    if (!_isHackmdDoc) return;
    final autoRefresh = await SyncPrefs.autoRefreshOnOpen;
    if (!mounted) return;
    if (!autoRefresh) return;
    final token = await HackmdAccount.getToken();
    if (!mounted) return;
    if (token == null || token.isEmpty) return;

    try {
      final uri = Uri.parse(widget.sourceRef!);
      final resolved = await HackmdApi.resolveNoteId(token, uri);
      if (resolved == null) return;
      _hackmdResolved = resolved;
      final note = resolved.teamPath != null
          ? await HackmdApi.getTeamNote(
              token,
              resolved.teamPath!,
              resolved.noteId,
            )
          : await HackmdApi.getNote(token, resolved.noteId);
      if (!mounted || _editing) return;
      NoteCache.saveNote(widget.sourceRef!, widget.title, note.content);
      if (note.content != _content) {
        setState(() {
          _content = note.content;
          _editController.text = note.content;
        });
        _render(note.content);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已更新為最新內容 (｡•ᴗ•｡)')));
      }
    } on HackmdApiException {
      await _tryOfflineNote();
    } catch (_) {
      await _tryOfflineNote();
    }
  }

  /// Falls back to the offline cache when the cloud fetch fails, so an
  /// offline reopen still shows the last known content. Display only — the
  /// baseline (and therefore the sync conflict check) is untouched.
  Future<void> _tryOfflineNote() async {
    if (!mounted || _editing) return;
    final cached = await NoteCache.loadNote(widget.sourceRef!);
    if (!mounted || cached == null) return;
    if (cached.content == _content) return;
    setState(() {
      _content = cached.content;
      _editController.text = cached.content;
    });
    _render(cached.content);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('離線版本（無法連到 HackMD）(´;ω;`)')));
  }

  /// Applies a pure [EditResult] to the controller and hands focus straight
  /// back to the field, since tapping a toolbar button would otherwise steal
  /// focus from the [TextField] and dismiss the keyboard.
  void _applyEditResult(EditResult result) {
    _editController.value = TextEditingValue(
      text: result.text,
      selection: TextSelection(
        baseOffset: result.selectionStart,
        extentOffset: result.selectionEnd,
      ),
    );
    _editFocusNode.requestFocus();
  }

  int get _safeCursor {
    final offset = _editController.selection.baseOffset;
    return offset < 0 ? _editController.text.length : offset;
  }

  (int, int) get _safeSelection {
    final sel = _editController.selection;
    if (!sel.isValid) {
      final end = _editController.text.length;
      return (end, end);
    }
    return (sel.start, sel.end);
  }

  void _toolbarWrap(String prefix, [String? suffix]) {
    final (start, end) = _safeSelection;
    _applyEditResult(
      wrapSelection(_editController.text, start, end, prefix, suffix),
    );
  }

  void _toolbarLinePrefix(String prefix) {
    _applyEditResult(
      toggleLinePrefix(_editController.text, _safeCursor, prefix),
    );
  }

  void _toolbarHeading() {
    _applyEditResult(cycleHeading(_editController.text, _safeCursor));
  }

  void _toolbarLink() {
    final (start, end) = _safeSelection;
    _applyEditResult(insertLink(_editController.text, start, end));
  }

  bool _uploadingImage = false;

  /// Picks an image, commits it to the document's repo (see
  /// [BlogSite.imageDestination]) and inserts the Markdown that points at it.
  Future<void> _toolbarImage() async {
    if (_uploadingImage) return;
    final ref = widget.sourceRef;
    final target = ref == null ? null : GithubApi.parseUrl(ref);
    if (target == null) return;
    final messenger = ScaffoldMessenger.of(context);

    final token = await GithubAccount.getToken();
    if (!mounted) return;
    if (token == null || token.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('還沒連結 GitHub 帳號')));
      return;
    }

    final picked = await FilePicker.pickFiles(
      type: FileType.image,
      withData: true,
    );
    if (picked == null || picked.files.isEmpty || !mounted) return;
    final file = picked.files.single;
    final bytes = file.bytes;
    if (bytes == null) {
      messenger.showSnackBar(const SnackBar(content: Text('讀不到這張圖片 (´;ω;`)')));
      return;
    }
    const maxBytes = 10 * 1024 * 1024;
    if (bytes.length > maxBytes) {
      messenger.showSnackBar(
        const SnackBar(content: Text('圖片超過 10 MB，請先壓縮再上傳 (´;ω;`)')),
      );
      return;
    }

    final name = BlogSite.imageFileName(file.name, DateTime.now());
    final destination = BlogSite.imageDestination(target, name);
    final kb = (bytes.length / 1024).round();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('上傳圖片'),
        content: Text(
          '將 commit 到 ${target.owner}/${target.repo}：\n'
          '${destination.dir}/$name\n（$kb KB）',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('上傳'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _uploadingImage = true);
    messenger.showSnackBar(
      const SnackBar(content: Text('上傳圖片中…'), duration: Duration(seconds: 30)),
    );
    try {
      await GithubApi.createBinaryFile(
        token,
        GithubFileRef(
          owner: target.owner,
          repo: target.repo,
          branch: target.branch,
          path: '${destination.dir}/$name',
        ),
        bytes,
        message: '上傳圖片：$name',
      );
      if (!mounted) return;
      final (start, end) = _safeSelection;
      _applyEditResult(
        insertImage(_editController.text, start, end, destination.url),
      );
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('圖片已上傳並插入 (｡•ᴗ•｡)')));
    } on GithubApiException catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('上傳失敗，再試一次看看 (´;ω;`)')));
    } finally {
      if (mounted) setState(() => _uploadingImage = false);
    }
  }

  /// Opens the frontmatter form for a blog post and applies the result to
  /// whichever of the editor / reader currently holds the text.
  Future<void> _editBlogInfo() async {
    final text = _editing ? _editController.text : _content;
    final next = await showBlogInfoSheet(context, text: text);
    if (next == null || next == text || !mounted) return;
    if (_editing) {
      _editController.text = next;
    } else {
      setState(() => _content = next);
      _render(next);
    }
  }

  /// Blocks a write-back that would break the site build. Returns whether
  /// it is safe to continue; otherwise explains what to fix.
  Future<bool> _blogPostIsCommittable(
    BuildContext context,
    String text,
    String path,
  ) async {
    final errors = validateBlogPost(text: text, path: path);
    if (errors.isEmpty) return true;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('文章格式有問題'),
        content: Text(
          '這樣寫回會讓網站建置失敗或文章消失：\n\n'
          '${errors.map((e) => '• $e').join('\n')}\n\n'
          '可用右上角「更多 → 文章資訊」修正。',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('返回修改'),
          ),
        ],
      ),
    );
    return false;
  }

  void _toolbarCodeBlock() {
    final (start, end) = _safeSelection;
    _applyEditResult(insertCodeBlock(_editController.text, start, end));
  }

  void _render(String markdown) {
    final version = ++_renderVersion;
    _html = null;
    compute(convertMarkdownToHtml, markdown).then((html) {
      if (!mounted || version != _renderVersion) return;
      final ctx = widget.githubLinkContext;
      final rendered = ctx == null
          ? html
          : rewriteGithubRelativeLinks(html, ctx);
      setState(() => _html = rendered);
      // Land the reader on the line that was being edited. Rendered block
      // heights vary (images, LaTeX, code), so this is an approximate
      // position by line fraction — close enough to find your place.
      final target = _scrollToLine;
      if (target == null) return;
      _scrollToLine = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_readerScrollController.hasClients) return;
        final total = '\n'.allMatches(markdown).length + 1;
        final fraction = ((target.clamp(1, total) - 1) / total).clamp(0.0, 1.0);
        _readerScrollController.jumpTo(
          _readerScrollController.position.maxScrollExtent * fraction,
        );
      });
    });
  }

  /// Leaves edit mode, re-renders the preview from the edited text, and
  /// persists the change to the recent-docs entry (matched by title+source)
  /// so reopening the doc later — from "最近開啟" — shows the edit. When the
  /// doc was opened from a local file (Android/desktop), the edited text is
  /// also written straight back to the original file, so re-picking the same
  /// file shows the update. iOS can't write back (system limitation) and
  /// keeps requiring 另存新檔.
  Future<void> _applyEdit() async {
    final edited = _editController.text;
    _scrollToLine = _lineOfOffset(edited, _editController.selection.baseOffset);
    if (widget.collaboration != null) {
      final session = widget.collaboration!;
      session.edit(edited);
      // Only leave edit mode once the draft is safely on disk; otherwise keep
      // the editor open so the unsaved text is never lost.
      if (!await session.flush()) {
        if (mounted) setState(() {});
        return;
      }
      if (!mounted) return;
      setState(() {
        _editing = false;
        _content = edited;
      });
      _render(edited);
      return;
    }
    setState(() {
      _editing = false;
      _content = edited;
    });
    _render(edited);
    await RecentDocs.add(
      RecentDoc(
        title: widget.title,
        content: edited,
        source: widget.source,
        sourceRef: widget.sourceRef,
        localPath: widget.localPath,
        localUri: widget.localUri,
        openedAt: DateTime.now(),
      ),
    );
    // Auto-save back to the original file on "完成編輯". Skipped when the
    // text hasn't changed since the last save, and on platforms that can't
    // write back (iOS) — the file there is only updated via 另存新檔.
    if (!_isLocalFile || edited == _lastSavedContent) return;
    final result = await LocalFileSaver.writeBack(
      path: widget.localPath,
      identifier: widget.localUri,
      text: edited,
    );
    if (!mounted) return;
    switch (result) {
      case LocalSaveResult.saved:
        _lastSavedContent = edited;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已存回原檔：${widget.title} (｡•ᴗ•｡)')),
        );
      case LocalSaveResult.failed:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('存回原檔失敗，請按「存回原檔」重試或改用「另存新檔」(´;ω;`)')),
        );
      case LocalSaveResult.unsupported:
        break;
    }
  }

  /// Enters edit mode with the cursor placed at roughly the line the
  /// reader was scrolled to. Without this, autofocusing a fresh [TextField]
  /// with no explicit selection parks the cursor — and the initial scroll
  /// position — at the very end of the document.
  void _enterEdit() {
    _editController.text = _content;
    final controller = _readerScrollController;
    if (controller.hasClients && controller.position.maxScrollExtent > 0) {
      final fraction = (controller.offset / controller.position.maxScrollExtent)
          .clamp(0.0, 1.0);
      final total = '\n'.allMatches(_content).length + 1;
      final line = (fraction * total).round() + 1;
      final offset = _offsetOfLine(_content, line.clamp(1, total));
      _editController.selection = TextSelection.collapsed(
        offset: offset.clamp(0, _content.length),
      );
    }
    setState(() => _editing = true);
  }

  Future<void> _saveAs(BuildContext context) async {
    final text = _editing ? _editController.text : _content;
    final safeTitle = widget.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    try {
      final path = await FilePicker.saveFile(
        dialogTitle: '另存新檔',
        fileName: safeTitle.toLowerCase().endsWith('.md')
            ? safeTitle
            : '$safeTitle.md',
        type: FileType.custom,
        allowedExtensions: ['md'],
        bytes: Uint8List.fromList(utf8.encode(text)),
      );
      if (!context.mounted) return;
      if (path == null) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已另存新檔 (｡•ᴗ•｡)')));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('儲存失敗，再試一次看看 (´;ω;`)')));
    }
  }

  /// Writes the edited content back to the file it was opened from, instead
  /// of forcing a save-as copy. Overwriting the original is destructive, so
  /// confirm first. Platforms that can't write back (iOS) fall back to a
  /// snackbar pointing at 另存新檔 rather than silently writing to the
  /// sandbox copy.
  Future<void> _saveInPlace(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('存回原檔'),
        content: const Text('直接覆寫原本的檔案？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('覆寫'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final text = _editing ? _editController.text : _content;
    final result = await LocalFileSaver.writeBack(
      path: widget.localPath,
      identifier: widget.localUri,
      text: text,
    );
    if (!context.mounted) return;
    switch (result) {
      case LocalSaveResult.saved:
        _lastSavedContent = text;
        await RecentDocs.add(
          RecentDoc(
            title: widget.title,
            content: text,
            source: widget.source,
            sourceRef: widget.sourceRef,
            localPath: widget.localPath,
            localUri: widget.localUri,
            openedAt: DateTime.now(),
          ),
        );
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已存回原檔：${widget.title} (｡•ᴗ•｡)')),
        );
      case LocalSaveResult.failed:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('存回原檔失敗，請改用「另存新檔」(´;ω;`)')),
        );
      case LocalSaveResult.unsupported:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('這個裝置無法直接寫回原檔，請用「另存新檔」儲存 (´;ω;`)')),
        );
    }
  }

  /// Asks for the commit message to attach to a GitHub write-back, prefilled
  /// with the app's default. Returns `null` if the user cancels.
  Future<String?> _askCommitMessage(BuildContext context) async {
    final blogPath = _isSiteBlogPost ? _ownerArticle?.path : null;
    final controller = TextEditingController(
      text: blogPath == null
          ? '編輯自 itouMD'
          : '編輯文章：${blogPath.split('/').last.replaceFirst(RegExp(r'\.md$', caseSensitive: false), '')}',
    );
    final message = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Commit message'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(hintText: '寫一段 commit message…'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('寫回 GitHub'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (message == null || message.isEmpty) return null;
    return message;
  }

  Future<void> _syncToHackmd(BuildContext context) async {
    final ref = widget.sourceRef;
    final uri = ref == null ? null : Uri.tryParse(ref);
    if (uri == null) return;

    final token = await HackmdAccount.getToken();
    if (!context.mounted) return;
    if (token == null || token.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('還沒連結 HackMD 帳號'),
          action: SnackBarAction(
            label: '設定',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const HackmdAccountScreen()),
            ),
          ),
        ),
      );
      return;
    }

    setState(() => _syncingToHackmd = true);
    try {
      var resolved = _hackmdResolved;
      resolved ??= await HackmdApi.resolveNoteId(token, uri);
      if (resolved == null) {
        throw HackmdApiException('在你的 HackMD 帳號裡找不到這篇筆記 (´;ω;`)');
      }
      _hackmdResolved = resolved;

      final remote = resolved.teamPath != null
          ? await HackmdApi.getTeamNote(
              token,
              resolved.teamPath!,
              resolved.noteId,
            )
          : await HackmdApi.getNote(token, resolved.noteId);

      // The remote moved on since we opened this doc (edited on the web, on
      // another device, by a teammate...). Overwriting blindly would destroy
      // those newer changes, so show the diff-and-merge screen unless the
      // user configured a default.
      var text = _editing ? _editController.text : _content;
      var merged = false;
      if (remote.content != _baselineContent) {
        final resolution = await SyncPrefs.conflictResolution;
        if (!context.mounted) return;
        switch (resolution) {
          case ConflictResolution.cancel:
            return;
          case ConflictResolution.ask:
            final outcome = await Navigator.of(context).push<MergeOutcome>(
              MaterialPageRoute(
                builder: (_) => ConflictScreen(
                  base: _baselineContent,
                  local: text,
                  remote: remote.content,
                ),
              ),
            );
            if (!context.mounted) return;
            if (outcome == null) return;
            text = outcome.text;
            merged = outcome.action == MergeAction.merged;
          case ConflictResolution.overwrite:
            break;
        }
      }

      if (resolved.teamPath != null) {
        await HackmdApi.updateTeamNoteContent(
          token,
          resolved.teamPath!,
          resolved.noteId,
          text,
        );
      } else {
        await HackmdApi.updateNoteContent(token, resolved.noteId, text);
      }
      _baselineContent = text;
      NoteCache.saveNote(widget.sourceRef!, widget.title, text);
      final pushedAt = DateTime.now();
      await SyncHistory.saveUndo(
        UndoSlot(
          noteId: resolved.noteId,
          teamPath: resolved.teamPath,
          title: widget.title,
          priorContent: remote.content,
          pushedAt: pushedAt,
        ),
      );
      await SyncHistory.add(
        SyncEntry(
          noteId: resolved.noteId,
          teamPath: resolved.teamPath,
          title: widget.title,
          action: merged ? SyncAction.merged : SyncAction.overwrite,
          pushedAt: pushedAt,
        ),
      );
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            merged ? '已合併並同步到 HackMD (｡•ᴗ•｡)' : '已同步到 HackMD (｡•ᴗ•｡)',
          ),
          duration: const Duration(seconds: 10),
          action: SnackBarAction(
            label: '復原',
            onPressed: () => _undoSync(context),
          ),
        ),
      );
    } on HackmdApiException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('同步失敗，再試一次看看 (´;ω;`)')));
    } finally {
      if (mounted) setState(() => _syncingToHackmd = false);
    }
  }

  /// Restores the cloud note to the content it had before the last sync
  /// push (the "復原" action on the sync success snackbar). Saves the undo
  /// slot before pushing so this works even after the app was restarted.
  Future<void> _undoSync(BuildContext context) async {
    final token = await HackmdAccount.getToken();
    if (!context.mounted) return;
    if (token == null || token.isEmpty) return;
    final slot = await SyncHistory.loadUndo();
    if (!context.mounted) return;
    if (slot == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('沒有可復原的同步 (´;ω;`)')));
      return;
    }
    try {
      if (slot.teamPath != null) {
        await HackmdApi.updateTeamNoteContent(
          token,
          slot.teamPath!,
          slot.noteId,
          slot.priorContent,
        );
      } else {
        await HackmdApi.updateNoteContent(
          token,
          slot.noteId,
          slot.priorContent,
        );
      }
      await SyncHistory.clearUndo();
      if (!mounted) return;
      setState(() {
        _content = slot.priorContent;
        _baselineContent = slot.priorContent;
        _editController.text = slot.priorContent;
      });
      _render(slot.priorContent);
      NoteCache.saveNote(widget.sourceRef!, slot.title, slot.priorContent);
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已復原同步 (｡•ᴗ•｡)')));
    } on HackmdApiException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('復原失敗，再試一次看看 (´;ω;`)')));
    }
  }

  /// Pushes local edits back to a file that was opened from a `github.com`
  /// URL, mirroring the HackMD sync flow: fetch the current remote (with
  /// its SHA), diff against the baseline with the shared three-way merge
  /// screen when it moved, then write back via the Contents API carrying
  /// the SHA so concurrent changes fail loudly instead of silently
  /// overwriting.
  Future<void> _syncToGithub(BuildContext context) async {
    final ref = widget.sourceRef;
    final target = ref == null ? null : GithubApi.parseUrl(ref);
    if (target == null) return;

    final token = await GithubAccount.getToken();
    if (!context.mounted) return;
    if (token == null || token.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('還沒連結 GitHub 帳號'),
          action: SnackBarAction(
            label: '設定',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const GithubAccountScreen()),
            ),
          ),
        ),
      );
      return;
    }

    if (_isSiteBlogPost &&
        !await _blogPostIsCommittable(
          context,
          _editing ? _editController.text : _content,
          target.path,
        )) {
      return;
    }
    if (!context.mounted) return;

    final message = await _askCommitMessage(context);
    if (!context.mounted) return;
    if (message == null) return;

    setState(() => _syncingToGithub = true);
    try {
      final remote = await GithubApi.getFile(token, target);

      var text = _editing ? _editController.text : _content;
      var merged = false;
      if (remote.content != _baselineContent) {
        final resolution = await SyncPrefs.conflictResolution;
        if (!context.mounted) return;
        switch (resolution) {
          case ConflictResolution.cancel:
            return;
          case ConflictResolution.ask:
            final outcome = await Navigator.of(context).push<MergeOutcome>(
              MaterialPageRoute(
                builder: (_) => ConflictScreen(
                  base: _baselineContent,
                  local: text,
                  remote: remote.content,
                ),
              ),
            );
            if (!context.mounted) return;
            if (outcome == null) return;
            text = outcome.text;
            merged = outcome.action == MergeAction.merged;
          case ConflictResolution.overwrite:
            break;
        }
      }

      // A merge can change the text, so check again before committing.
      if (!context.mounted) return;
      if (merged && _isSiteBlogPost) {
        if (!await _blogPostIsCommittable(context, text, target.path)) return;
        if (!context.mounted) return;
      }

      await GithubApi.updateFile(
        token,
        target,
        text,
        sha: remote.sha,
        branch: target.branch.isEmpty ? null : target.branch,
        message: message,
      );
      _baselineContent = text;
      NoteCache.saveNote(widget.sourceRef!, widget.title, text);
      final pushedAt = DateTime.now();
      final noteId = 'github:${target.owner}/${target.repo}:${target.path}';
      await SyncHistory.saveUndo(
        UndoSlot(
          noteId: noteId,
          title: widget.title,
          priorContent: remote.content,
          pushedAt: pushedAt,
        ),
      );
      await SyncHistory.add(
        SyncEntry(
          noteId: noteId,
          title: widget.title,
          action: merged ? SyncAction.merged : SyncAction.overwrite,
          pushedAt: pushedAt,
        ),
      );
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            merged ? '已合併並寫回 GitHub (｡•ᴗ•｡)' : '已寫回 GitHub (｡•ᴗ•｡)',
          ),
          duration: const Duration(seconds: 10),
          action: SnackBarAction(
            label: '復原',
            onPressed: () => _undoGithubSync(context),
          ),
        ),
      );
    } on GithubApiException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('寫回失敗，再試一次看看 (´;ω;`)')));
    } finally {
      if (mounted) setState(() => _syncingToGithub = false);
    }
  }

  /// Restores the GitHub file to the content it had before the last
  /// write-back (the "復原" action on the success snackbar).
  Future<void> _undoGithubSync(BuildContext context) async {
    final token = await GithubAccount.getToken();
    if (!context.mounted) return;
    if (token == null || token.isEmpty) return;
    final slot = await SyncHistory.loadUndo();
    if (!context.mounted) return;
    if (slot == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('沒有可復原的寫回 (´;ω;`)')));
      return;
    }
    final target = GithubApi.parseUrl(widget.sourceRef!);
    if (target == null) return;
    try {
      final current = await GithubApi.getFile(token, target);
      await GithubApi.updateFile(
        token,
        target,
        slot.priorContent,
        sha: current.sha,
        branch: target.branch.isEmpty ? null : target.branch,
      );
      await SyncHistory.clearUndo();
      if (!mounted) return;
      setState(() {
        _content = slot.priorContent;
        _baselineContent = slot.priorContent;
        _editController.text = slot.priorContent;
      });
      _render(slot.priorContent);
      NoteCache.saveNote(widget.sourceRef!, slot.title, slot.priorContent);
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已復原寫回 (｡•ᴗ•｡)')));
    } on GithubApiException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('復原失敗，再試一次看看 (´;ω;`)')));
    }
  }

  void _updatePrefs(ReaderPrefs next) {
    setState(() => _prefs = next);
    next.save();
  }

  /// Renders as `rgba(...)` rather than hex — several of our theme tokens
  /// (border, border2, ...) are intentionally translucent, and a plain hex
  /// string silently drops the alpha channel, turning them fully opaque.
  static String _hex(Color c) {
    int ch(double v) => (v * 255.0).round().clamp(0, 255);
    final a = (c.a).clamp(0.0, 1.0);
    return 'rgba(${ch(c.r)}, ${ch(c.g)}, ${ch(c.b)}, ${a.toStringAsFixed(3)})';
  }

  /// Maps a GitHub-alert (`markdown-alert-note`) or HackMD-container
  /// (`hackmd-callout-info`) class string to a themed accent colour.
  static String? _calloutColor(
    String cls, {
    required String blueHex,
    required String purpleHex,
    required String successHex,
    required String warningHex,
    required String dangerHex,
  }) {
    if (cls.contains('-note') || cls.contains('-info')) return blueHex;
    if (cls.contains('-tip') || cls.contains('-success')) return successHex;
    if (cls.contains('-important')) return purpleHex;
    if (cls.contains('-warning')) return warningHex;
    if (cls.contains('-caution') || cls.contains('-danger')) return dangerHex;
    return null;
  }

  /// Renders a fenced code block (`<pre><code class="language-xxx">`) with
  /// syntax highlighting when a language was declared on the fence. Falls
  /// back to `null` (plain `customStylesBuilder`-styled text) for
  /// language-less blocks — `highlight`'s auto-detect scans every
  /// registered language synchronously on the UI thread, which is both
  /// slow for no real benefit and prone to mis-guessing plain output/trees
  /// as some obscure language.
  Widget? _buildHighlightedCode({
    required dom.Element element,
    required bool isDark,
    required TextStyle mono,
    required double base,
    required ItouColors c,
  }) {
    final codeEl = element.children
        .where((e) => e.localName == 'code')
        .firstOrNull;
    if (codeEl == null) return null;

    final cls = codeEl.attributes['class'] ?? '';
    final langMatch = RegExp(r'language-(\S+)').firstMatch(cls);
    final lang = langMatch?.group(1);
    if (lang == null) return null;

    _ensureHighlightLanguagesRegistered();

    final baseTheme = isDark ? atomOneDarkTheme : atomOneLightTheme;
    final theme = Map<String, TextStyle>.from(baseTheme)
      ..['root'] = baseTheme['root']!.copyWith(
        backgroundColor: Colors.transparent,
      );

    final codeText = codeEl.text;
    final lineCount = '\n'.allMatches(codeText).length + 1;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: c.inset,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.zero,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 12),
                child: Text(
                  lang,
                  style: TextStyle(
                    color: c.mute,
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '複製程式碼',
                icon: Icon(Icons.copy_all_outlined, size: 16, color: c.dim),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: codeText));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('程式碼已複製 (｡•ᴗ•｡)')),
                  );
                },
              ),
            ],
          ),
          Divider(height: 1, thickness: 1, color: c.border),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                padding: const EdgeInsets.symmetric(vertical: 12),
                decoration: BoxDecoration(
                  color: c.inset,
                  border: Border(right: BorderSide(color: c.border)),
                ),
                child: Text(
                  List.generate(lineCount, (i) => '${i + 1}').join('\n'),
                  textAlign: TextAlign.center,
                  style: mono.copyWith(
                    fontSize: base - 2,
                    height: 1.5,
                    color: c.mute,
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.all(12),
                  child: HighlightView(
                    codeText,
                    language: lang,
                    theme: theme,
                    textStyle: mono.copyWith(fontSize: base - 2, height: 1.5),
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Collaboration documents never pop straight away; every back gesture
      // first flushes the local draft through _leaveCollaboration.
      canPop: widget.collaboration == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.collaboration != null) _leaveCollaboration();
      },
      child: _buildViewer(context),
    );
  }

  Widget _buildViewer(BuildContext context) {
    final html = _html;
    if (html == null) {
      return Scaffold(
        appBar: AppBar(
          title: Text(widget.title, overflow: TextOverflow.ellipsis),
        ),
        body: const Center(child: LoaderRing()),
      );
    }

    final c = ItouColorsExt.of(context);
    final brightness = Theme.of(context).brightness;
    final isDark = brightness == Brightness.dark;
    final family = _prefs.fontFamily.textStyle();
    final mono = ReaderFontFamily.mono.textStyle();
    final textColor = _prefs.textColor.resolve(
      c,
      brightness,
      _prefs.customColor,
    );
    final base = _prefs.fontSize;

    final textHex = _hex(textColor);
    final dimHex = _hex(c.dim);
    final muteHex = _hex(c.mute);
    final blueHex = _hex(c.blue);
    final purpleHex = _hex(c.purple);
    final panelHex = _hex(c.panel);
    final insetHex = _hex(c.inset);
    final borderHex = _hex(c.border);
    final border2Hex = _hex(c.border2);
    final successHex = ItouColors.hex6(ItouColors.success);
    final warningHex = ItouColors.hex6(ItouColors.warning);
    final dangerHex = ItouColors.hex6(ItouColors.danger);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              widget.collaboration != null
                  ? '本機協作 · 手動快照同步'
                  : _isHackmdDoc
                  ? 'HackMD 筆記'
                  : _isSiteBlogPost
                  ? '部落格文章 · GitHub'
                  : _isGithubDoc
                  ? 'GitHub 文件'
                  : _isLocalFile
                  ? '本機檔案'
                  : 'Markdown 文件',
              style: TextStyle(color: c.dim, fontSize: 11),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _editing ? '完成編輯' : '編輯',
            icon: Icon(
              _editing ? Icons.check_rounded : Icons.edit_outlined,
              color: c.blue,
            ),
            onPressed: _editing ? _applyEdit : _enterEdit,
          ),
          if (_isLocalFile)
            IconButton(
              tooltip: '存回原檔',
              icon: Icon(Icons.save_outlined, color: c.blue),
              onPressed: () => _saveInPlace(context),
            ),
          if (_isHackmdDoc)
            IconButton(
              tooltip: '同步到 HackMD',
              icon: _syncingToHackmd
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(Icons.cloud_upload_outlined, color: c.blue),
              onPressed: _syncingToHackmd ? null : () => _syncToHackmd(context),
            ),
          if (_isGithubDoc)
            IconButton(
              tooltip: '寫回 GitHub',
              icon: _syncingToGithub
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(Icons.upload_outlined, color: c.blue),
              onPressed: _syncingToGithub ? null : () => _syncToGithub(context),
            ),
          PopupMenuButton<String>(
            tooltip: '更多操作',
            icon: const Icon(Icons.more_vert_rounded),
            color: c.panel,
            onSelected: (value) {
              switch (value) {
                case 'saveAs':
                  _saveAs(context);
                case 'settings':
                  _openReaderSettings(context);
                case 'copy':
                  _copyRaw(context);
                case 'ai':
                  _openAiAssistant();
                case 'blogInfo':
                  _editBlogInfo();
                case 'openHackmd':
                  launchUrl(Uri.parse(widget.sourceRef!));
              }
            },
            itemBuilder: (_) => [
              if (_isOwnerArticle)
                const PopupMenuItem(value: 'blogInfo', child: Text('文章資訊')),
              const PopupMenuItem(value: 'saveAs', child: Text('另存新檔')),
              if (_editing)
                const PopupMenuItem(value: 'ai', child: Text('AI 助理')),
              if (!_editing)
                const PopupMenuItem(value: 'settings', child: Text('閱讀設定')),
              const PopupMenuItem(value: 'copy', child: Text('複製原始碼')),
              if (_isHackmdDoc)
                const PopupMenuItem(
                  value: 'openHackmd',
                  child: Text('在 HackMD 開啟'),
                ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: widget.collaboration == null
          ? null
          : _collaborationBar(),
      // The reader content and editor keep their own explicit font sizes —
      // the app-level UI text scale must not touch them.
      body: MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
        child: _editing
            ? Column(
                children: [
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Line-number gutter. The numbers are sized with the
                        // same strut metrics as the editor text so they align
                        // line-by-line, and their vertical scroll position is
                        // driven by the editor's own scrolling below. Wrapped
                        // (overlong) lines count once — logical lines, not
                        // visual rows.
                        Container(
                          width: 44,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            color: c.inset,
                            border: Border(right: BorderSide(color: c.border)),
                          ),
                          child: ClipRect(
                            child: OverflowBox(
                              alignment: Alignment.topCenter,
                              minHeight: 0,
                              maxHeight: double.infinity,
                              // Follows the editor's scroll offset every
                              // frame (no scroll-end lag).
                              child: AnimatedBuilder(
                                animation: _editScrollController,
                                builder: (context, child) =>
                                    Transform.translate(
                                      offset: Offset(
                                        0,
                                        -(_editScrollController.hasClients
                                            ? _editScrollController.offset
                                            : 0.0),
                                      ),
                                      child: child,
                                    ),
                                child: LayoutBuilder(
                                  builder: (context, box) {
                                    // Only a re-measure trigger, not a width.
                                    final layoutKey =
                                        MediaQuery.sizeOf(context).width +
                                        base * 1000;
                                    final editorStyle = mono.copyWith(
                                      fontSize: base - 1,
                                      height: 1.5,
                                    );
                                    return ListenableBuilder(
                                      listenable: _editController,
                                      builder: (context, _) => Text(
                                        _gutterText(
                                          _editController.text,
                                          layoutKey,
                                        ),
                                        textAlign: TextAlign.center,
                                        strutStyle: StrutStyle(
                                          fontSize: base - 1,
                                          height: 1.5,
                                          forceStrutHeight: true,
                                        ),
                                        style: editorStyle.copyWith(
                                          color: c.mute,
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                          ),
                        ),
                        Expanded(
                          child: KeyedSubtree(
                            key: const ValueKey('editor-pane'),
                            child: Container(
                              color: c.bg,
                              padding: const EdgeInsets.fromLTRB(8, 10, 12, 10),
                              child: TextField(
                                key: _editFieldKey,
                                controller: _editController,
                                scrollController: _editScrollController,
                                focusNode: _editFocusNode,
                                autofocus: true,
                                maxLines: null,
                                expands: true,
                                textAlignVertical: TextAlignVertical.top,
                                keyboardType: TextInputType.multiline,
                                inputFormatters: [
                                  MarkdownListContinuationFormatter(),
                                ],
                                // A fixed line box lets the gutter numbers
                                // stay pixel-aligned with the text lines.
                                strutStyle: StrutStyle(
                                  fontSize: base - 1,
                                  height: 1.5,
                                  forceStrutHeight: true,
                                ),
                                style: mono.copyWith(
                                  color: c.text,
                                  fontSize: base - 1,
                                  height: 1.5,
                                ),
                                decoration: const InputDecoration(
                                  border: InputBorder.none,
                                  contentPadding: EdgeInsets.zero,
                                ),
                                contextMenuBuilder: (context, editableTextState) {
                                  final items =
                                      editableTextState.contextMenuButtonItems;
                                  items.insert(
                                    0,
                                    ContextMenuButtonItem(
                                      label: 'AI 助理',
                                      onPressed: () {
                                        editableTextState.hideToolbar();
                                        _openAiAssistant();
                                      },
                                    ),
                                  );
                                  return AdaptiveTextSelectionToolbar.buttonItems(
                                    anchors:
                                        editableTextState.contextMenuAnchors,
                                    buttonItems: items,
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  EditorToolbar(
                    c: c,
                    onHeading: _toolbarHeading,
                    onBold: () => _toolbarWrap('**'),
                    onItalic: () => _toolbarWrap('_'),
                    onStrikethrough: () => _toolbarWrap('~~'),
                    onInlineCode: () => _toolbarWrap('`'),
                    onCodeBlock: _toolbarCodeBlock,
                    onQuote: () => _toolbarLinePrefix('> '),
                    onBulletList: () => _toolbarLinePrefix('- '),
                    onNumberedList: () => _toolbarLinePrefix('1. '),
                    onTaskList: () => _toolbarLinePrefix('- [ ] '),
                    onLink: _toolbarLink,
                    onAi: _openAiAssistant,
                    onImage: _isOwnerArticle ? _toolbarImage : null,
                  ),
                ],
              )
            : Container(
                color: c.bg,
                child: SelectionArea(
                  child: SingleChildScrollView(
                    controller: _readerScrollController,
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 40),
                    child: HtmlWidget(
                      html,
                      factoryBuilder: () =>
                          SvgAwareWidgetFactory(onImageTap: _showImagePreview),
                      textStyle: family.copyWith(
                        color: textColor,
                        fontSize: base,
                        height: 1.65,
                      ),
                      onTapUrl: (url) async {
                        final uri = Uri.tryParse(url);
                        if (uri != null) await launchUrl(uri);
                        return true;
                      },
                      customWidgetBuilder: (element) {
                        if (element.localName == 'pre') {
                          return _buildHighlightedCode(
                            element: element,
                            isDark: isDark,
                            mono: mono,
                            base: base,
                            c: c,
                          );
                        }
                        if (element.localName != 'x-latex') return null;
                        final encoded = element.attributes['data-tex'] ?? '';
                        final display =
                            element.attributes['data-mode'] == 'display';
                        String tex;
                        try {
                          tex = utf8.decode(base64Decode(encoded));
                        } catch (_) {
                          tex = '';
                        }
                        final mathWidget = Math.tex(
                          tex,
                          mathStyle: display
                              ? MathStyle.display
                              : MathStyle.text,
                          textStyle: family.copyWith(
                            color: textColor,
                            fontSize: base,
                          ),
                          onErrorFallback: (err) => Text(
                            '⚠ LaTeX 語法錯誤',
                            style: TextStyle(color: c.mute, fontSize: base - 2),
                          ),
                        );
                        if (!display) return mathWidget;
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Center(child: mathWidget),
                        );
                      },
                      customStylesBuilder: (element) {
                        switch (element.localName) {
                          case 'x-latex':
                            return element.attributes['data-mode'] == 'display'
                                ? {'display': 'block'}
                                : null;
                          case 'h1':
                            return {
                              'color': textHex,
                              'font-family': family.fontFamily ?? '',
                              'font-size': '${base + 10.5}px',
                              'font-weight': '700',
                              'border-bottom': '1px solid $border2Hex',
                              'padding': '0 0 8px 0',
                              'margin': '4px 0 14px 0',
                            };
                          case 'h2':
                            return {
                              'color': textHex,
                              'font-family': family.fontFamily ?? '',
                              'font-size': '${base + 5.5}px',
                              'font-weight': '700',
                              'border-bottom': '1px solid $border2Hex',
                              'padding': '0 0 6px 0',
                              'margin': '4px 0 12px 0',
                            };
                          case 'h3':
                            return {
                              'color': textHex,
                              'font-family': family.fontFamily ?? '',
                              'font-size': '${base + 2.5}px',
                              'font-weight': '600',
                            };
                          case 'h4':
                            return {'color': textHex, 'font-weight': '600'};
                          case 'h5':
                            return {
                              'color': dimHex,
                              'font-size': '${base - 1.5}px',
                              'font-weight': '600',
                            };
                          case 'h6':
                            return {
                              'color': muteHex,
                              'font-size': '${base - 2.5}px',
                              'font-weight': '600',
                            };
                          case 'p':
                            final cls = element.attributes['class'] ?? '';
                            if (cls.contains('-title')) {
                              final calloutHex = _calloutColor(
                                cls,
                                blueHex: blueHex,
                                purpleHex: purpleHex,
                                successHex: successHex,
                                warningHex: warningHex,
                                dangerHex: dangerHex,
                              );
                              return {
                                'color': calloutHex ?? textHex,
                                'font-weight': '700',
                                'margin': '0 0 4px 0',
                              };
                            }
                            return {'color': textHex};
                          case 'li':
                            return {'color': textHex};
                          case 'div':
                            {
                              final cls = element.attributes['class'] ?? '';
                              final calloutHex = _calloutColor(
                                cls,
                                blueHex: blueHex,
                                purpleHex: purpleHex,
                                successHex: successHex,
                                warningHex: warningHex,
                                dangerHex: dangerHex,
                              );
                              if (calloutHex == null) return null;
                              return {
                                'border-left': '3px solid $calloutHex',
                                'background-color': panelHex,
                                'padding': '10px 14px',
                                'margin': '8px 0',
                                'color': textHex,
                              };
                            }
                          case 'strong':
                          case 'b':
                            return {'color': textHex, 'font-weight': '700'};
                          case 'em':
                          case 'i':
                            return {'color': dimHex};
                          case 'del':
                          case 's':
                            return {'color': dimHex};
                          case 'blockquote':
                            return {
                              'border-left': '3px solid $blueHex',
                              'background-color': panelHex,
                              'padding': '10px 14px',
                              'margin': '8px 0',
                              'color': dimHex,
                            };
                          case 'code':
                            return {
                              'color': purpleHex,
                              'background-color': insetHex,
                              'font-family': mono.fontFamily ?? '',
                              'font-size': '${base - 2}px',
                            };
                          case 'pre':
                            return {
                              'background-color': insetHex,
                              'border': '1px solid $borderHex',
                              'padding': '12px',
                            };
                          case 'a':
                            return {'color': blueHex};
                          case 'hr':
                            return {
                              'border': 'none',
                              'border-top': '1px solid $border2Hex',
                            };
                          case 'th':
                            return {
                              'color': textHex,
                              'font-family': mono.fontFamily ?? '',
                              'font-weight': '600',
                              'font-size': '${base - 3}px',
                              'letter-spacing': '0.4px',
                              'border': 'none',
                              'border-bottom': '2px solid $blueHex',
                              'padding': '9px 12px',
                              'text-align': 'left',
                            };
                          case 'td':
                            return {
                              'color': textHex,
                              'font-size': '${base - 2}px',
                              'border': 'none',
                              'border-bottom': '1px solid $borderHex',
                              'padding': '9px 12px',
                            };
                          case 'tr':
                            {
                              final parent = element.parent;
                              if (parent == null ||
                                  parent.localName != 'tbody') {
                                return null;
                              }
                              final rows = parent.children
                                  .where((e) => e.localName == 'tr')
                                  .toList();
                              final rowIndex = rows.indexOf(element);
                              if (rowIndex >= 0 && rowIndex.isOdd) {
                                return {'background-color': insetHex};
                              }
                              return null;
                            }
                          case 'table':
                            return {'border': 'none'};
                        }
                        return null;
                      },
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _collaborationBar() {
    final session = widget.collaboration!;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${session.draft.endpoint.server} · ${session.draft.endpoint.room}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              '${session.localStatus} · ${session.dirty ? '有待同步編輯' : '快照模式'}',
              style: TextStyle(
                color: session.localError == null
                    ? null
                    : Theme.of(context).colorScheme.error,
              ),
            ),
            Text(session.message, maxLines: 3, overflow: TextOverflow.ellipsis),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: (session.busy || _leaving)
                      ? null
                      : _syncCollaboration,
                  icon: session.busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync),
                  label: const Text('同步 / 重試'),
                ),
                if (session.localError != null)
                  TextButton(
                    onPressed: () => session.flush(),
                    child: const Text('重試本機儲存'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Opens a fullscreen, pinch-zoomable view of a network image tapped in
  /// the rendered document. Tap anywhere to close.
  void _showImagePreview(String url) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(12),
        child: GestureDetector(
          onTap: () => Navigator.of(ctx).pop(),
          child: InteractiveViewer(
            maxScale: 5,
            child: Center(child: SniffedNetworkImage(url: url)),
          ),
        ),
      ),
    );
  }

  void _copyRaw(BuildContext context) {
    Clipboard.setData(
      ClipboardData(text: _editing ? _editController.text : _content),
    );
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('原始 Markdown 已複製到剪貼簿 (｡•ᴗ•｡)')),
    );
  }

  void _openReaderSettings(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) {
        return ReaderSettingsSheet(prefs: _prefs, onChanged: _updatePrefs);
      },
    );
  }

  /// Opens the AI writing assistant for the current edit session. Returns
  /// the (result, target range) pair so the caller can splice the AI output
  /// into the controller — selection stays selected-text-only, otherwise
  /// the whole document is replaced.
  Future<void> _openAiAssistant() async {
    final sel = _editController.selection;
    final hasSelection = sel.isValid && !sel.isCollapsed;
    final result = await showModalBottomSheet<(String, TextRange)>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) => AiAssistantSheet(
        docText: _editController.text,
        selection: sel,
        hasSelection: hasSelection,
      ),
    );
    if (result == null || !mounted) return;
    final (newText, range) = result;
    final text = _editController.text;
    final replaced = text.replaceRange(range.start, range.end, newText);
    _editController.value = TextEditingValue(
      text: replaced,
      selection: TextSelection.collapsed(offset: range.start + newText.length),
    );
    _editFocusNode.requestFocus();
  }
}
