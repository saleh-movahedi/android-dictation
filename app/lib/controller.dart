import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'package:record/record.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'log.dart';
import 'packs.dart';
import 'store.dart';

/// Owns the Rust engine and one live recording at a time.
class DictationController extends ChangeNotifier {
  final AppStore store;
  final ModelRepo repo;
  final String libPath;
  final String modelsDir;

  DictationController({
    required this.store,
    required this.repo,
    required this.libPath,
    required this.modelsDir,
  });

  DictationApi? _api;
  Pointer<Void> _engine = nullptr;
  String? _engineLang;
  bool loading = false;
  bool recording = false;
  bool preparing = false;

  /// Final text in the box: previous sessions, user edits and recognized words.
  String committed = '';
  String partial = '';
  String? error;
  String _lastSessionCommitted = '';

  /// Final text plus the current unfinished guess.
  String get text {
    if (partial.isEmpty) return committed;
    return _joinText(committed, partial);
  }

  Isolate? _worker;
  ReceivePort? _messages;
  ReceivePort? _exit;
  SendPort? _commands;
  Completer<void>? _stopCompleter;
  Completer<void>? _readyCompleter;
  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _audioSub;
  bool _viaShortcut = false;

  String get lang => store.settings.lang;

  /// Android and Windows capture audio in Dart and push it into the engine.
  bool get _pushMic => Platform.isAndroid || Platform.isWindows;

  void refresh() => notifyListeners();

  Future<void> _setClipboard(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (e, st) {
      AppLog.w('clipboard', 'Clipboard.setData failed: $e', e, st);
    }
    if (!Platform.isLinux) return;
    // When the app is not focused (e.g. global shortcut), Flutter's clipboard
    // may not persist on Wayland/X11. Use a system clipboard tool as well.
    final candidates = <List<String>>[
      ['wl-copy'],
      ['xclip', '-selection', 'clipboard'],
      ['xsel', '--clipboard', '--input'],
    ];
    for (final cmd in candidates) {
      try {
        final p = await Process.start(cmd.first, cmd.sublist(1));
        p.stdin.write(text);
        await p.stdin.close();
        unawaited(p.exitCode.then(
          (c) => AppLog.i('clipboard', '${cmd.first} exited $c'),
          onError: (e) => AppLog.w('clipboard', '${cmd.first} error: $e'),
        ));
        AppLog.i('clipboard', 'clipboard set via ${cmd.first}');
        return;
      } catch (e) {
        // Tool not available; try the next one.
      }
    }
    AppLog.w('clipboard', 'no system clipboard tool available');
  }

  void _playSound(String id) {
    if (!Platform.isLinux) return;
    unawaited(Process.run('canberra-gtk-play', ['-i', id])
        .catchError((_) => ProcessResult(0, 0, '', '')));
  }

  Pack? installedPackFor(String code) {
    for (final p in repo.installedPacks) {
      if (p.languages.contains(code)) return p;
    }
    return null;
  }



  Future<void> setLanguage(String code) async {
    if (recording) return;
    store.settings.lang = code;
    store.saveSettings();
    _engineLang = null;
    _freeEngine();
    notifyListeners();
  }

  Future<void> toggle({bool viaShortcut = false}) async {
    if (recording) {
      _viaShortcut = viaShortcut;
      await stop();
    } else {
      _viaShortcut = viaShortcut;
      await start();
    }
  }

  Future<void> start() async {
    AppLog.i('dictation', 'start lang=$lang viaShortcut=$_viaShortcut committed="${committed.replaceAll('\n', '\\n')}"');
    if (recording || loading || preparing) return;
    final pack = installedPackFor(lang);
    if (pack == null) {
      error = 'مدل زبان انتخاب‌شده نصب نیست. از صفحهٔ زبان‌ها دانلود کنید.';
      notifyListeners();
      return;
    }
    error = null;
    partial = '';
    _lastSessionCommitted = '';
    notifyListeners();
    if (_engine == nullptr || _engineLang != lang) {
      loading = true;
      notifyListeners();
      try {
        final addr = await loadEngineInIsolate(
            libPath, modelsDir, lang,
            beam: 4, para: true);
        _engine = Pointer<Void>.fromAddress(addr);
        _engineLang = lang;
      } catch (e, st) {
        AppLog.e('engine', 'load failed: $e', e, st);
        error = e.toString().replaceFirst('Exception: ', '');
        loading = false;
        notifyListeners();
        return;
      }
      loading = false;
    }

    preparing = true;
    notifyListeners();
    final messages = ReceivePort();
    _messages = messages;
    _readyCompleter = Completer<void>();
    try {
      if (_pushMic) {
        _worker = await Isolate.spawn(_androidWorker, <Object>[
          _engine.address,
          libPath,
          messages.sendPort,
        ]);
      } else {
        _worker = await Isolate.spawn(_liveWorker, <Object>[
          _engine.address,
          libPath,
          messages.sendPort,
        ]);
      }
    } catch (e, st) {
      AppLog.e('recording', 'worker start failed: $e', e, st);
      error = 'شروع ضبط ناموفق بود: $e';
      preparing = false;
      messages.close();
      notifyListeners();
      return;
    }
    messages.listen(_onWorkerMessage);
    // Wait for the worker to be ready (it sends 'ready').
    try {
      await _readyCompleter!.future.timeout(const Duration(seconds: 10));
    } catch (_) {}

    if (_pushMic) {
      final ok = await _startAndroidRecorder();
      if (!ok) {
        recording = false;
        preparing = false;
        _cleanupWorker();
        notifyListeners();
        return;
      }
    }
    recording = true;
    preparing = false;
    notifyListeners();
    _playSound('message');
  }

  Future<void> stop() async {
    AppLog.i('dictation', 'stop viaShortcut=$_viaShortcut committed="${committed.replaceAll('\n', '\\n')}" partial="${partial.replaceAll('\n', '\\n')}"');
    if (_stopCompleter != null) {
      await _stopCompleter!.future;
      return;
    }
    _stopCompleter = Completer<void>();
    await _audioSub?.cancel();
    _audioSub = null;
    try {
      await _recorder?.stop();
    } catch (_) {}
    _recorder = null;
    _commands?.send('stop');
    try {
      await _stopCompleter!.future.timeout(const Duration(seconds: 6));
    } catch (_) {
      // The worker did not answer in time; force a reset.
      recording = false;
      _cleanupWorker();
      partial = '';
      notifyListeners();
    }
    _stopCompleter = null;
  }

  void _onWorkerMessage(dynamic msg) {
    if (msg is! List) return;
    final kind = msg[0] as String;
    switch (kind) {
      case 'ready':
        _commands = msg[1] as SendPort;
        _readyCompleter?.complete();
        _readyCompleter = null;
      case 'state':
        AppLog.i('dictation', 'state sessionCommitted="${(msg[1] as String).replaceAll('\n', '\\n')}" partial="${(msg[2] as String).replaceAll('\n', '\\n')}"');
        _applySessionCommitted(msg[1] as String);
        partial = msg[2] as String;
        notifyListeners();
      case 'error':
        AppLog.e('engine', 'session error: ${msg[1]}');
        error = msg[1] as String;
        recording = false;
        _stopCompleter?.complete();
        _cleanupWorker();
        notifyListeners();
      case 'done':
        final finalText = (msg[1] as String).trim();
        _applySessionCommitted(finalText);
        partial = '';
        recording = false;
        _stopCompleter?.complete();
        _cleanupWorker();
        AppLog.i('dictation', 'done finalText="${finalText.replaceAll('\n', '\\n')}" committed="${committed.replaceAll('\n', '\\n')}" viaShortcut=$_viaShortcut autoCopy=${store.settings.autoCopy}');
        if (finalText.isNotEmpty) {
          store.addHistory(finalText);
          if (store.settings.autoCopy || _viaShortcut) {
            _setClipboard(committed);
          }
          if (_viaShortcut && Platform.isLinux) {
            Process.run('notify-send', [
              '-a',
              'دیکته',
              'متن آماده است',
              'در برنامهٔ فعال Ctrl+V را بزنید',
            ]).catchError((_) => ProcessResult(0, 0, '', ''));
          }
          _playSound('complete');
        }
        _viaShortcut = false;
        notifyListeners();
    }
  }

  Future<bool> _startAndroidRecorder() async {
    final recorder = AudioRecorder();
    _recorder = recorder;
    try {
      if (!await recorder.hasPermission()) {
        error = 'دسترسی به میکروفون داده نشد.';
        return false;
      }
      final stream = await recorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
      ));
      _audioSub = stream.listen((bytes) {
        if (!recording) return;
        final samples = Float32List(bytes.length ~/ 2);
        final bd = ByteData.sublistView(bytes);
        for (var i = 0; i < samples.length; i++) {
          samples[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
        }
        _commands?.send({'type': 'audio', 'data': samples});
      });
      return true;
    } catch (e, st) {
      AppLog.e('recording', 'android recorder start failed: $e', e, st);
      error = 'شروع ضبط ناموفق بود: $e';
      try {
        recorder.dispose();
      } catch (_) {}
      _recorder = null;
      return false;
    }
  }

  void _cleanupWorker() {
    _audioSub?.cancel();
    _audioSub = null;
    try {
      _recorder?.dispose();
    } catch (_) {}
    _recorder = null;
    _worker?.kill(priority: Isolate.immediate);
    _worker = null;
    _messages?.close();
    _messages = null;
    _exit?.close();
    _exit = null;
    _commands = null;
  }

  /// Merge newly finalized words of the current session into the box text.
  void _applySessionCommitted(String sessionCommitted) {
    final beforeCommitted = committed;
    final beforeLast = _lastSessionCommitted;
    if (sessionCommitted == _lastSessionCommitted) {
      AppLog.i('dictation', 'applySessionCommitted: no change (same as last)');
      return;
    }
    // If the new session text is already in the box, do not add it again.
    if (sessionCommitted.isNotEmpty && committed.contains(sessionCommitted)) {
      _lastSessionCommitted = sessionCommitted;
      AppLog.i('dictation', 'applySessionCommitted branch=already-present last="${beforeLast.replaceAll('\n', '\\n')}" session="${sessionCommitted.replaceAll('\n', '\\n')}" committedBefore="${beforeCommitted.replaceAll('\n', '\\n')}" committedAfter="${committed.replaceAll('\n', '\\n')}"');
      return;
    }

    String branch;
    String newCommitted = committed;
    if (_lastSessionCommitted.isEmpty) {
      branch = 'first';
      if (sessionCommitted.isNotEmpty) {
        newCommitted = _joinText(newCommitted, sessionCommitted);
      }
    } else if (sessionCommitted.startsWith(_lastSessionCommitted)) {
      branch = 'append';
      final delta = sessionCommitted.substring(_lastSessionCommitted.length).trim();
      if (delta.isNotEmpty && !newCommitted.trim().endsWith(delta)) {
        newCommitted = _joinText(newCommitted, delta);
      }
    } else if (_lastSessionCommitted.startsWith(sessionCommitted)) {
      branch = 'shrank';
      // Remove the words that the engine dropped, if they are still at the end.
      final dropped = _lastSessionCommitted.substring(sessionCommitted.length);
      if (dropped.isNotEmpty && newCommitted.endsWith(dropped)) {
        newCommitted = newCommitted.substring(0, newCommitted.length - dropped.length);
        if (sessionCommitted.isNotEmpty) {
          newCommitted = _joinText(newCommitted, sessionCommitted);
        }
      }
    } else {
      branch = 'replace';
      // The engine revised the session text. Replace the old session text in the
      // box instead of appending the whole new text (which would duplicate).
      final idx = newCommitted.lastIndexOf(_lastSessionCommitted);
      if (idx >= 0) {
        newCommitted = newCommitted.substring(0, idx) +
            sessionCommitted +
            newCommitted.substring(idx + _lastSessionCommitted.length);
      } else if (!newCommitted.contains(sessionCommitted)) {
        newCommitted = _joinText(newCommitted, sessionCommitted);
      }
    }

    _lastSessionCommitted = sessionCommitted;
    if (newCommitted != committed) {
      committed = newCommitted;
    }
    AppLog.i('dictation', 'applySessionCommitted branch=$branch last="${beforeLast.replaceAll('\n', '\\n')}" session="${sessionCommitted.replaceAll('\n', '\\n')}" committedBefore="${beforeCommitted.replaceAll('\n', '\\n')}" committedAfter="${committed.replaceAll('\n', '\\n')}"');
  }

  /// The user typed in the text box, also allowed while recording.
  void editText(String value) {
    var base = value;
    // The live guess will arrive again from the engine, so drop it from the
    // saved text now to avoid showing it twice.
    final hadPartial = partial.isNotEmpty && base.endsWith(partial);
    if (hadPartial) {
      base = base.substring(0, base.length - partial.length);
    }
    AppLog.i('dictation', 'editText value="${value.replaceAll('\n', '\\n')}" partial="${partial.replaceAll('\n', '\\n')}" strippedPartial=$hadPartial base="${base.replaceAll('\n', '\\n')}" committedBefore="${committed.replaceAll('\n', '\\n')}"');
    if (committed == base && partial.isEmpty) {
      AppLog.i('dictation', 'editText: no-op (same)');
      return;
    }
    committed = base;
    partial = '';
    notifyListeners();
  }

  /// Clear the text box. Allowed while recording too.
  void clearText() {
    committed = '';
    partial = '';
    notifyListeners();
  }

  void _freeEngine() {
    if (_engine != nullptr) {
      _api ??= DictationApi.open(libPath);
      _api!.freeEngine(_engine);
      _engine = nullptr;
    }
  }

  @override
  void dispose() {
    _commands?.send('stop');
    _cleanupWorker();
    _freeEngine();
    super.dispose();
  }
}

String _joinText(String base, String add) {
  if (add.isEmpty) return base;
  if (base.isEmpty) return add;
  final last = base[base.length - 1];
  final first = add[0];
  if (RegExp(r'\s').hasMatch(last) || RegExp(r'\s').hasMatch(first)) {
    return '$base$add';
  }
  if (RegExp(r'[.!?،؛,;:]').hasMatch(first)) return '$base$add';
  return '$base $add';
}

/// Runs the microphone session in its own isolate so the UI stays responsive.
Future<void> _liveWorker(List<Object> args) async {
  final engineAddr = args[0] as int;
  final libPath = args[1] as String;
  final out = args[2] as SendPort;
  final api = DictationApi.open(libPath);
  final commands = ReceivePort();
  var stop = false;
  commands.listen((m) {
    if (m == 'stop') stop = true;
  });
  out.send(['ready', commands.sendPort]);

  final session = api.startSession(Pointer<Void>.fromAddress(engineAddr));
  if (session == nullptr) {
    AppLog.e('engine', 'startSession failed: ${api.lastError()}');
    out.send(['error', api.lastError()]);
    commands.close();
    return;
  }
  var last = '';
  while (!stop) {
    final state = api.poll(session);
    if (state == null) {
      out.send(['error', api.lastError()]);
      break;
    }
    final committed = state[0];
    final partial = state[1];
    if ('$committed\u001f$partial' != last) {
      last = '$committed\u001f$partial';
      out.send(['state', committed, partial]);
    }
    // Let the isolate deliver the stop message while polling.
    await Future<void>.delayed(Duration.zero);
  }
  final finalText = api.stopSession(session) ?? last;
  api.freeSession(session);
  out.send(['done', finalText]);
  commands.close();
}


/// Android worker: recognition runs here, audio arrives via messages.
Future<void> _androidWorker(List<Object> args) async {
  final engineAddr = args[0] as int;
  final libPath = args[1] as String;
  final out = args[2] as SendPort;
  final api = DictationApi.open(libPath);
  final commands = ReceivePort();
  out.send(['ready', commands.sendPort]);

  final session = api.startSessionNoMic(Pointer<Void>.fromAddress(engineAddr));
  if (session == nullptr) {
    AppLog.e('engine', 'startSessionNoMic failed: ${api.lastError()}');
    out.send(['error', api.lastError()]);
    commands.close();
    return;
  }

  var stopping = false;
  var finished = false;
  commands.listen((m) async {
    if (finished) return;
    if (m is Map && m['type'] == 'audio') {
      if (stopping) return;
      final data = m['data'] as Float32List;
      final state = api.pushAudioFloats(session, data);
      if (state == null) {
        out.send(['error', api.lastError()]);
        return;
      }
      final committed = state.isNotEmpty ? state[0] : '';
      final partial = state.length > 1 ? state[1] : '';
      out.send(['state', committed, partial]);
    } else if (m == 'stop' || (m is Map && m['type'] == 'stop')) {
      stopping = true;
      final finalText = api.stopSession(session) ?? '';
      api.freeSession(session);
      finished = true;
      out.send(['done', finalText.trim()]);
      commands.close();
    }
  });
}
