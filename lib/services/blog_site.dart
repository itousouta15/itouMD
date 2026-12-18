import 'github_api.dart';

/// Where the itouSouta.me blog lives, and the conventions its content
/// directory expects (see `docs/blog-migration.md` in that repo).
class BlogSite {
  static const owner = 'itousouta15';
  static const repo = 'itouSouta.me';
  static const postsDir = 'content/blog';
  static const imagesDir = 'public/assets/blog';

  /// How the site refers to an uploaded image from inside an article.
  static const imageUrlPrefix = '/assets/blog';

  static final _slug = RegExp(r'^[A-Za-z0-9_-]+$');

  /// The filename is the canonical slug, so it must be plain ASCII.
  static bool isValidSlug(String slug) => _slug.hasMatch(slug);

  /// Whether [path] in `owner/repo` is a blog article (`content/blog/*.md`,
  /// including the `en/` translations).
  static bool isPostLocation(String o, String r, String path) {
    if (o.toLowerCase() != owner.toLowerCase()) return false;
    if (r.toLowerCase() != repo.toLowerCase()) return false;
    return path.startsWith('$postsDir/') && path.toLowerCase().endsWith('.md');
  }

  static bool isPostRef(GithubFileRef ref) =>
      isPostLocation(ref.owner, ref.repo, ref.path);

  static GithubFileRef postRef(String slug, {String branch = ''}) =>
      GithubFileRef(
        owner: owner,
        repo: repo,
        branch: branch,
        path: '$postsDir/$slug.md',
      );

  /// Where an image uploaded from [doc] goes, and how the article refers to
  /// it. The site blog has its own convention (`public/assets/blog`, served
  /// as `/assets/blog/...`); in any other repo the image lands in an
  /// `images/` folder next to the document and is linked relatively, which
  /// GitHub's renderer and this app both resolve.
  static ({String dir, String url}) imageDestination(
    GithubFileRef doc,
    String fileName,
  ) {
    if (isPostRef(doc)) {
      return (dir: imagesDir, url: '$imageUrlPrefix/$fileName');
    }
    final slash = doc.path.lastIndexOf('/');
    final base = slash < 0 ? '' : doc.path.substring(0, slash);
    return (
      dir: base.isEmpty ? 'images' : '$base/images',
      url: 'images/$fileName',
    );
  }

  static String blobUrl(String o, String r, String branch, String path) =>
      'https://github.com/$o/$r/blob/$branch/$path';

  /// Turns a picked file name into a safe, collision-proof upload name:
  /// lowercase ASCII plus a timestamp (`IMG 001.JPG` → `img-001-20261218….jpg`).
  static String imageFileName(String original, DateTime now) {
    final dot = original.lastIndexOf('.');
    final rawBase = dot > 0 ? original.substring(0, dot) : original;
    final rawExt = dot > 0 ? original.substring(dot + 1) : '';
    var base = rawBase
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
        .replaceAll(RegExp(r'-{2,}'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (base.isEmpty) base = 'image';
    var ext = rawExt.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (ext.isEmpty) ext = 'jpg';
    String p(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${now.year}${p(now.month)}${p(now.day)}'
        '${p(now.hour)}${p(now.minute)}${p(now.second)}';
    return '$base-$stamp.$ext';
  }
}
