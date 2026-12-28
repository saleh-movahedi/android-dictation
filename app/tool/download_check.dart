// Check the model download path of the app into a temporary directory.
import 'dart:io';

import 'package:system_dictation/packs.dart';
import 'package:system_dictation/store.dart';

Future<void> main(List<String> args) async {
  final dir = args.isEmpty ? '/tmp/dictation-models-test' : args.first;
  final repo = ModelRepo(dir);
  final pack = packs.firstWhere((p) => p.id == 'fa');
  await repo.downloadPack(pack, (status, progress, file, total) {
    final pct = progress == null ? '' : ' ${(progress * 100).toStringAsFixed(0)}%';
    stdout.writeln('[$file/$total] $status$pct');
  });
  final files = Directory(dir)
      .listSync()
      .map((e) => '${e.path.split('/').last}:${(e as File).lengthSync()}')
      .join('\n');
  stdout.writeln(files);
  stdout.writeln('installed=${repo.packInstalled(pack)} shared=${repo.sharedInstalled}');
}
