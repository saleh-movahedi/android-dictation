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

  /// Document text in the box. Only the user (or a finished dictation result)
  /// changes it; live recognition never writes into it.
  String committed = '';

  /// Words of the current recording session that are already final.
  String sessionCommitted = '';

  /// Current unfinished guess of the recording session.
  String partial = '';
  String? error;

  /// Last selection reported by the text box. It gives the insertion point
  /// when recording stops.
  TextSelection selection = const TextSelection.collapsed(offset: 0);
  TextSelection? _pendingInsertion;

  /// Unfinished (processing) text of the current session, shown in yellow in
  /// the preview area. Final text goes into [committed] directly.
  String get livePreview => partial;

  /// Final text of the current session already moved into [committed].
  String _insertedFromSession = '';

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
    sessionCommitted = '';
    partial = '';
    _insertedFromSession = '';
    _pendingInsertion = null;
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
    _captureInsertionPoint();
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
      sessionCommitted = '';
      partial = '';
      _insertedFromSession = '';
      _pendingInsertion = null;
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
        sessionCommitted = msg[1] as String;
        partial = msg[2] as String;
        // While recording, finalized text goes into the text box at once and
        // leaves the preview area. After stop it waits for the saved cursor.
        if (recording && _stopCompleter == null) {
          _streamCommitted();
        }
        notifyListeners();
      case 'error':
        AppLog.e('engine', 'session error: ${msg[1]}');
        error = msg[1] as String;
        recording = false;
        sessionCommitted = '';
        partial = '';
        _insertedFromSession = '';
        _pendingInsertion = null;
        _stopCompleter?.complete();
        _cleanupWorker();
        notifyListeners();
      case 'done':
        final finalText = (msg[1] as String).trim();
        final wasShortcut = _viaShortcut;
        sessionCommitted = '';
        partial = '';
        recording = false;
        _stopCompleter?.complete();
        _cleanupWorker();
        final streamed = _insertedFromSession.trim();
        _insertedFromSession = '';
        if (finalText.isNotEmpty) {
          var remaining = finalText;
          if (streamed.isNotEmpty &&
              committed.contains(streamed) &&
              finalText.startsWith(streamed)) {
            remaining = finalText.substring(streamed.length).trim();
          }
          if (remaining.isNotEmpty) {
            _insertFinal(remaining);
          } else {
            _pendingInsertion = null;
          }
          store.addHistory(finalText);
          if (store.settings.autoCopy || wasShortcut) {
            unawaited(_setClipboard(committed));
          }
          if (wasShortcut && Platform.isLinux) {
            Process.run('notify-send', [
              '-a',
              'دیکته',
              'متن آماده است',
              'در برنامهٔ فعال Ctrl+V را بزنید',
            ]).catchError((_) => ProcessResult(0, 0, '', ''));
          }
          _playSound('complete');
        } else {
          _pendingInsertion = null;
        }
        _viaShortcut = false;
        AppLog.i('dictation', 'done finalText="${finalText.replaceAll('\n', '\\n')}" committed="${committed.replaceAll('\n', '\\n')}" viaShortcut=$wasShortcut autoCopy=${store.settings.autoCopy}');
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

  /// Remember the cursor/selection from the text box.
  void updateSelection(TextSelection sel) {
    selection = sel;
  }

  /// Fix the insertion point at the moment the user stops recording.
  void _captureInsertionPoint() {
    final len = committed.length;
    var base = selection.baseOffset;
    var extent = selection.extentOffset;
    if (!selection.isValid) {
      base = len;
      extent = len;
    }
    base = base.clamp(0, len);
    extent = extent.clamp(0, len);
    final start = base < extent ? base : extent;
    final end = base < extent ? extent : base;
    _pendingInsertion = TextSelection(baseOffset: start, extentOffset: end);
  }

  /// Insert finished dictation at the saved stop point, replacing any selection.
  void _insertFinal(String insert) {
    _insertAtSelection(insert, at: _pendingInsertion);
    _pendingInsertion = null;
  }

  /// Insert [insert] at [at] (or at the current cursor) with clean spacing.
  void _insertAtSelection(String insert, {TextSelection? at}) {
    final len = committed.length;
    final sel = at ?? selection;
    final valid = sel.isValid ? sel : TextSelection.collapsed(offset: len);
    final start = valid.start.clamp(0, len);
    final end = valid.end.clamp(0, len);
    final before = committed.substring(0, start);
    final after = committed.substring(end);
    final needsSpaceBefore = before.isNotEmpty &&
        !RegExp(r'\s$').hasMatch(before) &&
        !RegExp(r'^[\s.!?،؛,;:)\]}»]').hasMatch(insert);
    final needsSpaceAfter = after.isNotEmpty &&
        !RegExp(r'^\s').hasMatch(after) &&
        !RegExp(r'[\s.!?،؛,;:(\[{«]$').hasMatch(insert);
    final added = (needsSpaceBefore ? ' ' : '') +
        insert +
        (needsSpaceAfter ? ' ' : '');
    committed = before + added + after;
    selection = TextSelection.collapsed(offset: before.length + added.length);
  }

  /// Move words of the live session into the text box as soon as they become
  /// final, so the preview area only holds processing text.
  void _streamCommitted() {
    final next = sessionCommitted;
    if (next.isEmpty || !next.startsWith(_insertedFromSession)) return;
    final delta = next.substring(_insertedFromSession.length);
    _insertedFromSession = next;
    if (delta.trim().isEmpty) return;
    _insertAtSelection(delta);
  }

  /// Put text from the history into the editor.
  void loadText(String text) {
    committed = text;
    selection = TextSelection.collapsed(offset: text.length);
    _pendingInsertion = null;
    notifyListeners();
  }

  void removeHistoryItem(HistoryItem item) {
    store.removeHistory(item);
    notifyListeners();
  }

  /// The user typed in the text box, also allowed while recording.
  void editText(String value) {
    if (committed == value) return;
    final old = committed;
    final pending = _pendingInsertion;
    if (pending != null && old.length != value.length) {
      final oldLen = old.length;
      final newLen = value.length;
      var prefix = 0;
      final minLen = oldLen < newLen ? oldLen : newLen;
      while (prefix < minLen &&
          old.codeUnitAt(prefix) == value.codeUnitAt(prefix)) {
        prefix++;
      }
      var suffix = 0;
      while (suffix < oldLen - prefix && suffix < newLen - prefix &&
          old.codeUnitAt(oldLen - 1 - suffix) ==
              value.codeUnitAt(newLen - 1 - suffix)) {
        suffix++;
      }
      final oldChangeEnd = oldLen - suffix;
      final newChangeEnd = newLen - suffix;
      int adjust(int o) {
        if (o <= prefix) return o;
        if (o >= oldChangeEnd) return o + (newLen - oldLen);
        return newChangeEnd;
      }
      _pendingInsertion = TextSelection(
        baseOffset: adjust(pending.start),
        extentOffset: adjust(pending.end),
      );
    }
    committed = value;
    notifyListeners();
  }

  /// Clear the text box. Allowed while recording too.
  void clearText() {
    committed = '';
    selection = const TextSelection.collapsed(offset: 0);
    if (_pendingInsertion != null) {
      _pendingInsertion = const TextSelection.collapsed(offset: 0);
    }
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
