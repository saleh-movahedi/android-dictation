import 'dart:io';

import 'package:flutter/services.dart';

/// Simple local log file: `<data dir>/logs/app.log`.
/// Old log is rotated to `app.log.1` when the file passes 512 KB.
class AppLog {
  static String? _dir;
  static const int _maxBytes = 512 * 1024;
  static const MethodChannel _logcat = MethodChannel('system_dictation/log');

  static void init(String dataDir) {
    _dir = '$dataDir/logs';
  }

  static String get filePath => '${_dir ?? '.'}/app.log';

  static void i(String tag, String message) => _write('I', tag, message);
  static void w(String tag, String message, [Object? error, StackTrace? stack]) =>
      _write('W', tag, message, error, stack);
  static void e(String tag, String message, [Object? error, StackTrace? stack]) =>
      _write('E', tag, message, error, stack);

  static void _write(String level, String tag, String message,
      [Object? error, StackTrace? stack]) {
    final dir = _dir;
    if (dir == null) return;
    try {
      final d = Directory(dir);
      if (!d.existsSync()) d.createSync(recursive: true);
      final f = File(filePath);
      if (f.existsSync() && f.lengthSync() > _maxBytes) {
        final old = File('$filePath.1');
        if (old.existsSync()) old.deleteSync();
        f.renameSync(old.path);
      }
      final b = StringBuffer('${DateTime.now().toIso8601String()} $level/$tag: $message\n');
      if (error != null) b.writeln('  error: $error');
      if (stack != null) b.writeln(stack);
      f.writeAsStringSync(b.toString(), mode: FileMode.append, flush: true);
    } catch (_) {
      // Logging must never break the app.
    }
    final line = StringBuffer('$level/$tag: $message');
    if (error != null) line.write(' ($error)');
    if (stack != null) line.write('\n$stack');
    try {
      stdout.write('$level/$tag: $message${error == null ? '' : ' ($error)'}\n');
    } catch (_) {}
    // Android logcat: read with `adb logcat -s Dictation`.
    if (Platform.isAndroid) {
      try {
        _logcat
            .invokeMethod<void>('log', {
              'level': level,
              'message': line.toString(),
            })
            .then((_) {}, onError: (_) {});
      } catch (_) {}
    }
  }

  /// Last log content, oldest part first, limited to about 64 KB.
  static String read() {
    if (_dir == null) return '';
    try {
      final b = StringBuffer();
      for (final name in ['app.log.1', 'app.log']) {
        final f = File('${_dir!}/$name');
        if (f.existsSync()) b.write(f.readAsStringSync());
      }
      final text = b.toString();
      const limit = 64 * 1024;
      if (text.length <= limit) return text;
      return text.substring(text.length - limit);
    } catch (e) {
      return 'could not read log: $e';
    }
  }

  static void clear() {
    if (_dir == null) return;
    try {
      for (final name in ['app.log', 'app.log.1']) {
        final f = File('${_dir!}/$name');
        if (f.existsSync()) f.deleteSync();
      }
    } catch (_) {}
    i('log', 'log cleared');
  }
}

