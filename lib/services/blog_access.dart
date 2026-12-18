import 'blog_site.dart';
import 'github_account.dart';
import 'github_api.dart';

/// The blog tooling is for the site owner only: it shows up solely when the
/// signed-in GitHub account is [BlogSite.owner]. This only decides whether to
/// *show* the UI — GitHub's own repo permissions still govern what can be
/// written. Fails closed (hidden) when signed out or offline.
class BlogAccess {
  static String? _checkedToken;
  static bool _checkedResult = false;

  static Future<bool> isOwner() async {
    String? token;
    try {
      token = await GithubAccount.getToken();
    } catch (_) {
      return false;
    }
    if (token == null || token.isEmpty) return false;
    if (token == _checkedToken) return _checkedResult;
    try {
      final login = await GithubApi.getAuthenticatedUser(token);
      _checkedResult = login.toLowerCase() == BlogSite.owner.toLowerCase();
      _checkedToken = token;
      return _checkedResult;
    } catch (_) {
      return false;
    }
  }
}
