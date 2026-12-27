import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'packs.dart';

String? _dataDirOverride;

void setDataDirOverride(String? path) => _dataDirOverride = path;

String dataDirPath() {
  if (_dataDirOverride != null && _dataDirOverride!.isNotEmpty) {
    return _dataDirOverride!;
  }
  final xdg = Platform.environment['XDG_DATA_HOME'];
  if (xdg != null && xdg.isNotEmpty) return '$xdg/system-dictation';
  final home = Platform.environment['HOME'] ?? '.';
  return '$home/.local/share/system-dictation';
}

String modelsDirPath() {
  final env = Platform.environment['DICTATION_MODELS'];
  if (env != null && env.isNotEmpty) return env;
  return '${dataDirPath()}/models';
}

/// Path of the `dictate` command line tool, used by the global shortcut.
String findCliPath() {
  final env = Platform.environment['DICTATION_CLI'];
  if (env != null && File(env).existsSync()) return env;
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  final candidates = <String>[
    '$exeDir/dictate',
    '${Directory.current.path}/target/release/dictate',
    '${Directory.current.path}/../target/release/dictate',
  ];
  for (final p in candidates) {
    if (File(p).existsSync()) return File(p).absolute.path;
  }
  return 'dictate';
}

class Settings {
  String lang;
  bool autoCopy;

  Settings({this.lang = 'fa', this.autoCopy = true});

  Map<String, Object?> toJson() => {'lang': lang, 'autoCopy': autoCopy};

  factory Settings.fromJson(Map<String, Object?> j) => Settings(
        lang: j['lang'] as String? ?? 'fa',
        autoCopy: j['autoCopy'] as bool? ?? true,
      );
}

class HistoryItem {
  final String text;
  final DateTime at;

  HistoryItem(this.text, this.at);
}

class AppStore {
  final String dir;
  Settings settings = Settings();
  final List<HistoryItem> history = [];

  AppStore(this.dir);

  String get _settingsPath => '$dir/settings.json';
  String get _historyPath => '$dir/history.json';

  void load() {
    try {
      final f = File(_settingsPath);
      if (f.existsSync()) {
        settings = Settings.fromJson(
            jsonDecode(f.readAsStringSync()) as Map<String, Object?>);
      }
    } catch (_) {}
    try {
      final f = File(_historyPath);
      if (f.existsSync()) {
        final list = jsonDecode(f.readAsStringSync()) as List<Object?>;
        for (final e in list) {
          final m = e as Map<String, Object?>;
          final text = m['text'] as String? ?? '';
          if (text.isNotEmpty) {
            history.add(HistoryItem(
                text, DateTime.tryParse(m['at'] as String? ?? '') ?? DateTime.now()));
          }
        }
      }
    } catch (_) {}
  }

  void saveSettings() {
    Directory(dir).createSync(recursive: true);
    File(_settingsPath).writeAsStringSync(jsonEncode(settings.toJson()));
  }

  void saveHistory() {
    Directory(dir).createSync(recursive: true);
    final list = history
        .take(200)
        .map((e) => {'text': e.text, 'at': e.at.toIso8601String()})
        .toList();
    File(_historyPath).writeAsStringSync(jsonEncode(list));
  }

  void addHistory(String text) {
    history.insert(0, HistoryItem(text, DateTime.now()));
    saveHistory();
  }

  void clearHistory() {
    history.clear();
    saveHistory();
  }
}

/// Downloads model files into the models directory.
class ModelRepo {
  final String dir;
  ModelRepo(this.dir);

  bool packInstalled(Pack p) => File('$dir/${p.id}.tzf').existsSync();

  bool get sharedInstalled =>
      sharedOnly.every((name) => File('$dir/$name').existsSync());

  List<Pack> get installedPacks =>
      packs.where(packInstalled).toList(growable: false);

  /// Download the shared files (once) and one language pack.
  Future<void> downloadPack(
      Pack pack, void Function(String status, double? progress) onStatus) async {
    Directory(dir).createSync(recursive: true);
    for (final name in sharedOnly) {
      if (File('$dir/$name').existsSync()) continue;
      onStatus('دانلود $name', null);
      await _download('$name.gz', name, (p) => onStatus('دانلود $name', p));
    }
    if (!packInstalled(pack)) {
      onStatus('دانلود بستهٔ ${pack.label}', null);
      await _download('${pack.id}.tzf.gz', '${pack.id}.tzf',
          (p) => onStatus('دانلود بستهٔ ${pack.label}', p));
    }
    onStatus('آماده است', 1);
  }

  Future<void> _download(String remoteName, String localName,
      void Function(double? progress) onProgress) async {
    final client = HttpClient();
    final target = File('$dir/$localName');
    final part = File('$dir/$localName.part');
    try {
      final req = await client
          .getUrl(Uri.parse('$modelBase/$remoteName'))
          .timeout(const Duration(seconds: 30));
      final resp = await req.close().timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw Exception('سرور پاسخ ${resp.statusCode} داد');
      }
      final total = resp.contentLength;
      final bytes = BytesBuilder(copy: false);
      var done = 0;
      await for (final chunk in resp) {
        bytes.add(chunk);
        done += chunk.length;
        onProgress(total > 0 ? done / total : null);
      }
      final data = bytes.takeBytes();
      final raw = gzip.decode(data);
      part.writeAsBytesSync(raw, flush: true);
      part.renameSync(target.path);
    } finally {
      client.close(force: true);
      if (part.existsSync()) {
        try {
          part.deleteSync();
        } catch (_) {}
      }
    }
  }
}
