// Smoke test of the C API without the UI: load models, transcribe a file.
import 'dart:ffi';
import 'dart:io';

import 'package:system_dictation/api.dart';

void main() {
  final root = Directory.current.parent.path;
  final api = DictationApi.open('$root/target/release/libdictation.so');
  final engine = api.loadModels('$root/models', 'fa', 4, true);
  if (engine == nullptr) {
    stderr.writeln('load failed: ${api.lastError()}');
    exit(1);
  }
  final text = api.transcribeFile(engine, '$root/samples/sample-fa-1.wav');
  if (text == null) {
    stderr.writeln('transcribe failed: ${api.lastError()}');
    exit(1);
  }
  stdout.writeln(text);
  api.freeEngine(engine);
}
