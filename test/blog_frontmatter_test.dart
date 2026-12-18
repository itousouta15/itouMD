import 'package:flutter_test/flutter_test.dart';
import 'package:itou_md/services/blog_frontmatter.dart';
import 'package:itou_md/services/blog_site.dart';
import 'package:itou_md/services/github_api.dart';
import 'package:itou_md/services/markdown_editor_actions.dart';

const _post = '''---
title: 測試文章
date: "2026-10-17T20:00:00+08:00"
categories:
  - 技術分享
tags: [Next.js, "C++"]
cover: /assets/blog/a.webp
# keep me
translations:
  en: https://blog.itousouta.me/en/x/
draft: false
---

## 內文

正文保持原樣。
''';

void main() {
  group('BlogDoc', () {
    test('reads scalars, lists (block + flow) and flags', () {
      final doc = BlogDoc.parse(_post);
      expect(doc.hasFrontmatter, isTrue);
      expect(doc.scalar('title'), '測試文章');
      expect(doc.scalar('date'), '2026-10-17T20:00:00+08:00');
      expect(doc.list('categories'), ['技術分享']);
      expect(doc.list('tags'), ['Next.js', 'C++']);
      expect(doc.flag('draft'), isFalse);
      expect(doc.has('cover'), isTrue);
    });

    test('round-trips untouched documents byte for byte', () {
      expect(BlogDoc.parse(_post).serialize(), _post);
    });

    test('only rewrites what changed; comments and nested keys survive', () {
      final doc = BlogDoc.parse(_post);
      doc.setScalar('title', '新標題');
      doc.setFlag('draft', true);
      final out = doc.serialize();
      expect(out, contains('title: 新標題'));
      expect(out, contains('draft: true'));
      expect(out, contains('# keep me'));
      expect(out, contains('translations:\n  en: https://blog.itousouta.me'));
      expect(out, contains('tags: [Next.js, "C++"]'));
      expect(out.endsWith('正文保持原樣。\n'), isTrue);
    });

    test('setting an unchanged value does not rewrite it', () {
      final doc = BlogDoc.parse(_post);
      doc.setList('tags', ['Next.js', 'C++']);
      expect(doc.serialize(), _post);
    });

    test('lists are written as block style, empty removes the key', () {
      final doc = BlogDoc.parse(_post);
      doc.setList('tags', ['a', '2026', 'x: y']);
      doc.setList('categories', []);
      final out = doc.serialize();
      expect(out, contains('tags:\n  - a\n  - "2026"\n  - "x: y"'));
      expect(out, isNot(contains('categories')));
    });

    test('adds a frontmatter block to a bare document', () {
      final doc = BlogDoc.parse('hello\n');
      expect(doc.hasFrontmatter, isFalse);
      doc.setScalar('title', 'Hi');
      expect(doc.serialize(), '---\ntitle: Hi\n---\nhello\n');
    });

    test('keeps CRLF line endings', () {
      final doc = BlogDoc.parse('---\r\ntitle: A\r\n---\r\nbody\r\n');
      expect(doc.scalar('title'), 'A');
      doc.setScalar('title', 'B');
      expect(doc.serialize(), '---\r\ntitle: B\r\n---\r\nbody\r\n');
    });

    test('quotes values that plain YAML would misread', () {
      expect(yamlScalar('hello'), 'hello');
      expect(yamlScalar('true'), '"true"');
      expect(yamlScalar('123'), '"123"');
      expect(yamlScalar('a: b'), '"a: b"');
      expect(yamlScalar('say "hi"'), 'say "hi"');
      expect(yamlScalar('"quoted'), r'"\"quoted"');
      expect(yamlScalar('- item'), '"- item"');
    });

    test('folded scalars are readable and left alone when unchanged', () {
      const src = '---\ndescription: >-\n  line one\n  line two\n---\nb\n';
      final doc = BlogDoc.parse(src);
      expect(doc.scalar('description'), 'line one line two');
      doc.setScalar('description', 'line one line two');
      expect(doc.serialize(), src);
    });
  });

  group('validateBlogPost', () {
    const path = 'content/blog/my-post.md';

    test('accepts a valid post', () {
      expect(validateBlogPost(text: _post, path: path), isEmpty);
    });

    test('rejects missing frontmatter, title and bad date', () {
      expect(validateBlogPost(text: 'hello', path: path), isNotEmpty);
      const noTitle = '---\ndate: "2026-01-01"\n---\nx';
      expect(validateBlogPost(text: noTitle, path: path), ['缺少 title（文章標題）']);
      const badDate = '---\ntitle: A\ndate: nope\n---\nx';
      expect(
        validateBlogPost(text: badDate, path: path).single,
        contains('date'),
      );
    });

    test('drafts only need a valid filename', () {
      const draft = '---\ndraft: true\n---\nx';
      expect(validateBlogPost(text: draft, path: path), isEmpty);
      expect(
        validateBlogPost(text: draft, path: 'content/blog/中文.md'),
        isNotEmpty,
      );
    });
  });

  test('newPostTemplate is a draft that passes validation', () {
    final text = newPostTemplate(
      title: 'Hello: World',
      now: DateTime.utc(2026, 12, 18, 12, 30, 5),
    );
    final doc = BlogDoc.parse(text);
    expect(doc.scalar('title'), 'Hello: World');
    expect(doc.scalar('date'), '2026-12-18T20:30:05+08:00');
    expect(doc.flag('draft'), isTrue);
    expect(
      validateBlogPost(text: text, path: 'content/blog/hello.md'),
      isEmpty,
    );
  });

  group('BlogSite', () {
    test('recognises article paths', () {
      expect(
        BlogSite.isPostLocation(
          'itousouta15',
          'itouSouta.me',
          'content/blog/a.md',
        ),
        isTrue,
      );
      expect(
        BlogSite.isPostLocation('itousouta15', 'itouSouta.me', 'README.md'),
        isFalse,
      );
      expect(
        BlogSite.isPostLocation('someone', 'itouSouta.me', 'content/blog/a.md'),
        isFalse,
      );
      expect(
        BlogSite.isPostLocation(
          'ITOUSOUTA15',
          'itousouta.me',
          'content/blog/images.json',
        ),
        isFalse,
      );
    });

    test('images go to the site convention or next to the document', () {
      const site = GithubFileRef(
        owner: 'itousouta15',
        repo: 'itouSouta.me',
        path: 'content/blog/a.md',
      );
      final s = BlogSite.imageDestination(site, 'x.png');
      expect(s.dir, 'public/assets/blog');
      expect(s.url, '/assets/blog/x.png');

      const nested = GithubFileRef(
        owner: 'someone',
        repo: 'notes',
        path: 'docs/guide/a.md',
      );
      final n = BlogSite.imageDestination(nested, 'x.png');
      expect(n.dir, 'docs/guide/images');
      expect(n.url, 'images/x.png');

      const root = GithubFileRef(owner: 'a', repo: 'b', path: 'README.md');
      expect(BlogSite.imageDestination(root, 'x.png').dir, 'images');
    });

    test('image names are ASCII, lowercase and timestamped', () {
      final name = BlogSite.imageFileName(
        'IMG 001 照片.JPG',
        DateTime(2026, 12, 18, 9, 5, 3),
      );
      expect(name, 'img-001-20261218090503.jpg');
      expect(
        BlogSite.imageFileName('照片', DateTime(2026, 1, 2, 3, 4, 5)),
        'image-20260102030405.jpg',
      );
    });
  });

  test('insertImage uses the selection as alt text', () {
    final result = insertImage('see here', 4, 8, '/assets/blog/x.png');
    expect(result.text, 'see ![here](/assets/blog/x.png)');
    expect(result.selectionStart, result.text.length);
  });
}
