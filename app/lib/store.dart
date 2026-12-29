import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'log.dart';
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
  double? windowWidth;
  double? windowHeight;
  double? windowX;
  double? windowY;
  double fontSize;
  double lineHeight;
  double boxPadding;
  double micSize;

  Settings({
    this.lang = 'fa',
    this.autoCopy = true,
    this.windowWidth,
    this.windowHeight,
    this.windowX,
    this.windowY,
    this.fontSize = 19,
    this.lineHeight = 1.6,
    this.boxPadding = 10,
    this.micSize = 96,
  });

  Map<String, Object?> toJson() => {
        'lang': lang,
        'autoCopy': autoCopy,
        'windowWidth': windowWidth,
        'windowHeight': windowHeight,
        'windowX': windowX,
        'windowY': windowY,
        'fontSize': fontSize,
        'lineHeight': lineHeight,
        'boxPadding': boxPadding,
        'micSize': micSize,
      };

  factory Settings.fromJson(Map<String, Object?> j) => Settings(
        lang: j['lang'] as String? ?? 'fa',
        autoCopy: j['autoCopy'] as bool? ?? true,
        windowWidth: (j['windowWidth'] as num?)?.toDouble(),
        windowHeight: (j['windowHeight'] as num?)?.toDouble(),
        windowX: (j['windowX'] as num?)?.toDouble(),
        windowY: (j['windowY'] as num?)?.toDouble(),
        fontSize: (j['fontSize'] as num?)?.toDouble() ?? 19,
        lineHeight: (j['lineHeight'] as num?)?.toDouble() ?? 1.6,
        boxPadding: (j['boxPadding'] as num?)?.toDouble() ?? 10,
        micSize: (j['micSize'] as num?)?.toDouble() ?? 96,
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

  void removeHistory(HistoryItem item) {
    history.remove(item);
    saveHistory();
  }

  void clearHistory() {
    history.clear();
    saveHistory();
  }
}

class _DownloadJob {
  final String remote;
  final String local;
  final String label;
  const _DownloadJob(this.remote, this.local, this.label);
}

/// Copy old app data (Documents dir) into the stable data dir on Linux.
/// Existing files in [to] win; only missing files and newer settings/history
/// are copied.
void migrateLegacyData(String from, String to) {
  if (from == to) return;
  try {
    final src = Directory(from);
    if (!src.existsSync()) return;
    final dst = Directory(to)..createSync(recursive: true);
    for (final name in ['settings.json', 'history.json']) {
      final s = File('$from/$name');
      if (!s.existsSync()) continue;
      final d = File('$to/$name');
      if (!d.existsSync() ||
          s.statSync().modified.isAfter(d.statSync().modified)) {
        s.copySync(d.path);
      }
    }
    final srcModels = Directory('$from/models');
    if (srcModels.existsSync()) {
      final dstModels = Directory('${dst.path}/models')
        ..createSync(recursive: true);
      for (final e in srcModels.listSync()) {
        if (e is! File) continue;
        final d = File('${dstModels.path}/${e.uri.pathSegments.last}');
        if (!d.existsSync()) e.copySync(d.path);
      }
    }
  } catch (_) {
    // Migration is best effort; the app still works with a fresh dir.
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
  ///
  /// [onStatus] gets the current file label, its progress, and the file
  /// number and count, so the UI can show "file 2 of 4".
  Future<void> downloadPack(
      Pack pack,
      void Function(
              String status, double? progress, int file, int total)
          onStatus) async {
    Directory(dir).createSync(recursive: true);
    final jobs = <_DownloadJob>[];
    const sharedLabels = {
      'silero_vad.onnx': 'مدل تشخیص سکوت',
      'tinypar.tpar': 'مدل پاراگراف‌بندی',
      'tinylid.bin': 'مدل تشخیص زبان',
    };
    for (final name in sharedOnly) {
      if (File('$dir/$name').existsSync()) continue;
      jobs.add(_DownloadJob(
          '$name.gz', name, sharedLabels[name] ?? name));
    }
    if (!packInstalled(pack)) {
      jobs.add(_DownloadJob('${pack.id}.tzf.gz', '${pack.id}.tzf',
          'مدل زبان ${pack.label}'));
    }
    final total = jobs.length;
    if (total == 0) {
      onStatus('آماده است', 1, 1, 1);
      return;
    }
    for (var i = 0; i < total; i++) {
      final job = jobs[i];
      onStatus(job.label, 0, i + 1, total);
      await _download(job.remote, job.local,
          (p) => onStatus(job.label, p, i + 1, total));
    }
    onStatus('آماده است', 1, total, total);
  }

  Future<void> _download(String remoteName, String localName,
      void Function(double? progress) onProgress) async {
    Directory(dir).createSync(recursive: true);
    final target = File('$dir/$localName');
    final part = File('$dir/$localName.part');
    final url = '$modelBase/$remoteName';
    final failures = <String>[];
    AppLog.i('download', 'start $url');

    Future<void> attempt(String label, HttpClient client) async {
      try {
        AppLog.i('download', 'try $label for $url');
        await _fetch(client, Uri.parse(url), part, target, onProgress);
        AppLog.i('download', 'done via $label: $localName (${target.lengthSync()} bytes)');
      } catch (e, st) {
        failures.add('$label: $e');
        AppLog.w('download', 'failed via $label: $e', e, st);
        rethrow;
      } finally {
        client.close(force: true);
        if (part.existsSync()) {
          try {
            part.deleteSync();
          } catch (_) {}
        }
      }
    }

    // 1. Normal DNS (what the system gives us).
    try {
      await attempt('system DNS', HttpClient());
      return;
    } catch (_) {}

    // 2. Find the server IP with DNS over HTTPS, then use static GitHub IPs.
    final ips = <String>[...await _resolveViaDoh(modelHost)];
    for (final ip in modelFallbackIps) {
      if (!ips.contains(ip)) ips.add(ip);
    }
    AppLog.i('download', 'candidate IPs for $modelHost: ${ips.join(', ')}');
    for (final ip in ips) {
      try {
        await attempt('IP $ip', _ipClient(modelHost, ip));
        return;
      } catch (_) {}
    }
    AppLog.e('download', 'all attempts failed for $url: ${failures.join(' | ')}');
    throw Exception(
        'اتصال به سرور دانلود برقرار نشد. اینترنت یا DNS دستگاه را بررسی کنید.');
  }

  /// HTTP GET the URL, gunzip it and write it to [target].
  Future<void> _fetch(HttpClient client, Uri uri, File part, File target,
      void Function(double? progress) onProgress) async {
    final req = await client.getUrl(uri).timeout(const Duration(seconds: 30));
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      await resp.drain<void>();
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
    final raw = gzip.decode(bytes.takeBytes());
    part.writeAsBytesSync(raw, flush: true);
    part.renameSync(target.path);
  }

  /// HTTPS client that connects to [ip] but verifies TLS for [host].
  HttpClient _ipClient(String host, String ip) {
    final client = HttpClient();
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      if (proxyHost != null && proxyPort != null) {
        return Socket.startConnect(proxyHost, proxyPort);
      }
      final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
      if (uri.host != host) {
        return uri.scheme == 'https'
            ? SecureSocket.startConnect(uri.host, port)
            : Socket.startConnect(uri.host, port);
      }
      final raw = await Socket.connect(ip, port,
          timeout: const Duration(seconds: 15));
      if (uri.scheme != 'https') {
        return ConnectionTask.fromSocket<Socket>(Future.value(raw), () {});
      }
      final secure = SecureSocket.secure(raw, host: host);
      return ConnectionTask.fromSocket<Socket>(secure, () {});
    };
    return client;
  }

  /// Ask public DNS-over-HTTPS services for IPv4 addresses of [host].
  Future<List<String>> _resolveViaDoh(String host) async {
    final endpoints = <(String, String?)>[
      ('https://dns.google/resolve?name=$host&type=A', null),
      ('https://cloudflare-dns.com/dns-query?name=$host&type=A', null),
      ('https://dns.google/resolve?name=$host&type=A', '8.8.8.8'),
      ('https://cloudflare-dns.com/dns-query?name=$host&type=A', '1.1.1.1'),
    ];
    for (final (url, ip) in endpoints) {
      final uri = Uri.parse(url);
      final client = ip == null ? HttpClient() : _ipClient(uri.host, ip);
      try {
        AppLog.i('dns', 'DoH query $url${ip == null ? '' : ' via $ip'}');
        final req =
            await client.getUrl(uri).timeout(const Duration(seconds: 8));
        req.headers.set(HttpHeaders.acceptHeader, 'application/dns-json');
        final resp = await req.close().timeout(const Duration(seconds: 8));
        final body = await resp
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 8));
        if (resp.statusCode != 200) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        final json = jsonDecode(body) as Map<String, Object?>;
        final answers = json['Answer'] as List<Object?>? ?? const [];
        final ips = answers
            .whereType<Map<String, Object?>>()
            .where((a) => a['type'] == 1)
            .map((a) => a['data'] as String? ?? '')
            .where(_isIpv4)
            .toList();
        AppLog.i('dns',
            'DoH result for $host: ${ips.isEmpty ? 'no IPv4 address' : ips.join(', ')}');
        if (ips.isNotEmpty) return ips;
      } catch (e, st) {
        AppLog.w('dns', 'DoH failed $url: $e', e, st);
      } finally {
        client.close(force: true);
      }
    }
    return const [];
  }

  static bool _isIpv4(String s) =>
      RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(s);
}
