import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A document handed to the app from outside ("Open with" in a file manager).
class IncomingFile {
  final String uri;
  final String name;
  final Uint8List bytes;

  const IncomingFile({
    required this.uri,
    required this.name,
    required this.bytes,
  });

  static IncomingFile? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final uri = raw['uri'];
    final bytes = raw['bytes'];
    if (uri is! String || bytes is! Uint8List) return null;
    final name = raw['name'];
    return IncomingFile(
      uri: uri,
      name: name is String && name.isNotEmpty ? name : '未命名.md',
      bytes: bytes,
    );
  }
}

/// Receives files opened with this app through the system "Open with" sheet
/// (Android `ACTION_VIEW`). No-op on other platforms.
class OpenFileIntent {
  static const _channel = MethodChannel('itou_md/open_file');

  /// Starts listening. [onFile] is called for the file the app was launched
  /// with (if any) and for every file opened while it is running.
  static Future<void> listen(void Function(IncomingFile file) onFile) async {
    if (kIsWeb || !Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'openFile') {
        final file = IncomingFile.fromMap(call.arguments);
        if (file != null) onFile(file);
      }
    });
    try {
      final initial = IncomingFile.fromMap(
        await _channel.invokeMethod<Object>('getInitialFile'),
      );
      if (initial != null) onFile(initial);
    } catch (_) {
      // Native side unavailable — nothing to open.
    }
  }

  static void stop() {
    if (kIsWeb || !Platform.isAndroid) return;
    _channel.setMethodCallHandler(null);
  }
}
