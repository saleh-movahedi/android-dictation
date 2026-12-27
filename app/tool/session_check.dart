// Check start/poll/stop of a live session in an isolate, without Flutter.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:system_dictation/api.dart';

Future<void> main() async {
  final root = Directory.current.parent.path;
  final lib = '$root/target/release/libdictation.so';
  final api = DictationApi.open(lib);
  final engine = api.loadModels('$root/models', 'fa', 4, true);
  if (engine == nullptr) {
    stderr.writeln('load failed: ${api.lastError()}');
    exit(1);
  }
  final messages = ReceivePort();
  final worker = await Isolate.spawn(_worker, [engine.address, lib, messages.sendPort]);
  SendPort? commands;
  final done = Completer<String>();
  messages.listen((msg) {
    final list = msg as List;
    stdout.writeln('message: ${list[0]} ${list.length > 1 && list[0] != 'ready' ? list[1] : ''}');
    if (list[0] == 'ready') commands = list[1] as SendPort;
    if (list[0] == 'done' || list[0] == 'error') {
      if (!done.isCompleted) done.complete(list[0] == 'done' ? list[1] as String : 'error');
    }
  });
  await Future<void>.delayed(const Duration(seconds: 2));
  stdout.writeln('sending stop');
  commands?.send('stop');
  final text = await done.future.timeout(const Duration(seconds: 10), onTimeout: () => 'TIMEOUT');
  stdout.writeln('final: "$text"');
  worker.kill(priority: Isolate.immediate);
  api.freeEngine(engine);
  exit(text == 'TIMEOUT' ? 1 : 0);
}

Future<void> _worker(List<Object> args) async {
  final out = args[2] as SendPort;
  final api = DictationApi.open(args[1] as String);
  final commands = ReceivePort();
  var stop = false;
  commands.listen((m) {
    stdout.writeln('worker got: $m');
    if (m == 'stop') stop = true;
  });
  out.send(['ready', commands.sendPort]);
  final session = api.startSession(Pointer<Void>.fromAddress(args[0] as int));
  if (session == nullptr) {
    out.send(['error', api.lastError()]);
    return;
  }
  while (!stop) {
    final t = api.poll(session);
    if (t == null) {
      out.send(['error', api.lastError()]);
      break;
    }
    if (t.isNotEmpty) out.send(['text', t]);
    await Future<void>.delayed(Duration.zero);
  }
  final finalText = api.stopSession(session) ?? '';
  api.freeSession(session);
  out.send(['done', finalText]);
}
