// FFI bindings to the Rust core (libdictation.so).
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _LoadNative = Pointer<Void> Function(
    Pointer<Utf8>, Pointer<Utf8>, Uint32, Uint8);
typedef _LoadDart = Pointer<Void> Function(
    Pointer<Utf8>, Pointer<Utf8>, int, int);
typedef _TranscribeNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _TranscribeDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _StartNative = Pointer<Void> Function(Pointer<Void>);
typedef _StartDart = Pointer<Void> Function(Pointer<Void>);
typedef _StartNoMicNative = Pointer<Void> Function(Pointer<Void>);
typedef _StartNoMicDart = Pointer<Void> Function(Pointer<Void>);
typedef _PushNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Float>, IntPtr);
typedef _PushDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Float>, int);
typedef _PollNative = Pointer<Utf8> Function(Pointer<Void>);
typedef _PollDart = Pointer<Utf8> Function(Pointer<Void>);
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _FreeStringNative = Void Function(Pointer<Utf8>);
typedef _FreeStringDart = void Function(Pointer<Utf8>);
typedef _LastErrorNative = Pointer<Utf8> Function();
typedef _LastErrorDart = Pointer<Utf8> Function();

/// Path of the shared library, next to the executable or in the build tree.
String findLibrary() {
  final fromEnv = Platform.environment['DICTATION_LIB'];
  if (fromEnv != null && File(fromEnv).existsSync()) return fromEnv;
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  final windows = Platform.isWindows;
  final fileName = windows ? 'dictation.dll' : 'libdictation.so';
  final candidates = <String>[
    '$exeDir/lib/$fileName',
    '$exeDir/$fileName',
    '${Directory.current.path}/target/release/$fileName',
    '${Directory.current.path}/../target/release/$fileName',
  ];
  for (final p in candidates) {
    if (File(p).existsSync()) return File(p).absolute.path;
  }
  return fileName;
}

class DictationApi {
  final DynamicLibrary lib;
  DictationApi._(this.lib);

  factory DictationApi.open([String? path]) =>
      DictationApi._(DynamicLibrary.open(path ?? findLibrary()));

  late final _load = lib.lookupFunction<_LoadNative, _LoadDart>('dictation_load');
  late final _freeEngine =
      lib.lookupFunction<_FreeNative, _FreeDart>('dictation_engine_free');
  late final _transcribe = lib
      .lookupFunction<_TranscribeNative, _TranscribeDart>('dictation_transcribe_file');
  late final _start = lib.lookupFunction<_StartNative, _StartDart>('dictation_start_session');
  late final _startNoMic =
      lib.lookupFunction<_StartNoMicNative, _StartNoMicDart>('dictation_start_session_no_mic');
  late final _push = lib.lookupFunction<_PushNative, _PushDart>('dictation_session_push');
  late final _poll = lib.lookupFunction<_PollNative, _PollDart>('dictation_session_poll');
  late final _stop = lib.lookupFunction<_PollNative, _PollDart>('dictation_session_stop');
  late final _freeSession =
      lib.lookupFunction<_FreeNative, _FreeDart>('dictation_session_free');
  late final _freeString =
      lib.lookupFunction<_FreeStringNative, _FreeStringDart>('dictation_free_string');
  late final _lastError =
      lib.lookupFunction<_LastErrorNative, _LastErrorDart>('dictation_last_error');

  String lastError() {
    final p = _lastError();
    if (p == nullptr) return 'unknown error';
    return p.toDartString();
  }

  Pointer<Void> loadModels(String dir, String lang, int beam, bool para) {
    final d = dir.toNativeUtf8();
    final l = lang.toNativeUtf8();
    try {
      return _load(d, l, beam, para ? 1 : 0);
    } finally {
      calloc.free(d);
      calloc.free(l);
    }
  }

  void freeEngine(Pointer<Void> engine) => _freeEngine(engine);

  String? transcribeFile(Pointer<Void> engine, String path) {
    final p = path.toNativeUtf8();
    try {
      final r = _transcribe(engine, p);
      return _takeString(r);
    } finally {
      calloc.free(p);
    }
  }

  Pointer<Void> startSession(Pointer<Void> engine) => _start(engine);

  Pointer<Void> startSessionNoMic(Pointer<Void> engine) => _startNoMic(engine);

  /// Returns [committed, partial] or null on error.
  List<String>? pushAudio(Pointer<Void> session, List<double> samples) {
    final ptr = calloc<Float>(samples.length);
    try {
      for (var i = 0; i < samples.length; i++) {
        ptr[i] = samples[i];
      }
      final s = _takeString(_push(session, ptr, samples.length));
      if (s == null) return null;
      final i = s.indexOf('\u001f');
      if (i < 0) return [s, ''];
      return [s.substring(0, i), s.substring(i + 1)];
    } finally {
      calloc.free(ptr);
    }
  }

  List<String>? pushAudioFloats(Pointer<Void> session, Float32List samples) {
    final out = <double>[];
    for (var i = 0; i < samples.length; i++) {
      out.add(samples[i]);
    }
    return pushAudio(session, out);
  }

  /// Returns [committed, partial] or null on error.
  List<String>? poll(Pointer<Void> session) {
    final s = _takeString(_poll(session));
    if (s == null) return null;
    final i = s.indexOf('\u001f');
    if (i < 0) return [s, ''];
    return [s.substring(0, i), s.substring(i + 1)];
  }

  String? stopSession(Pointer<Void> session) => _takeString(_stop(session));

  void freeSession(Pointer<Void> session) => _freeSession(session);

  String? _takeString(Pointer<Utf8> p) {
    if (p == nullptr) return null;
    final s = p.toDartString();
    _freeString(p);
    return s;
  }
}

/// Load the models in a background isolate and return the engine address.
Future<int> loadEngineInIsolate(String libPath, String modelsDir, String lang,
    {int beam = 4, bool para = true}) {
  return Isolate.run(() {
    final api = DictationApi.open(libPath);
    final engine = api.loadModels(modelsDir, lang, beam, para);
    if (engine == nullptr) throw Exception(api.lastError());
    return engine.address;
  });
}

/// Transcribe one audio file in a background isolate.
Future<String> transcribeFileInIsolate(
    String libPath, int engine, String path) {
  return Isolate.run(() {
    final api = DictationApi.open(libPath);
    final text = api.transcribeFile(Pointer<Void>.fromAddress(engine), path);
    if (text == null) throw Exception(api.lastError());
    return text;
  });
}
