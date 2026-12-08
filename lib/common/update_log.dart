import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' show join;

import 'path.dart';
import 'print.dart';

/// A host and path, never the query: release-asset redirects carry signed
/// tokens there.
String updateLogUrl(Uri uri) => '${uri.host}${uri.path}';

/// The update steps with their timings, kept in `logs/update.log` under the
/// app's data directory so they survive a quit and can be sent in.
class UpdateLog {
  /// Without [path] the lines only reach the in-app log.
  UpdateLog({
    Future<String> Function()? path,
    this.maxBytes = 256 * 1024,
    DateTime Function()? now,
    this.mirror = true,
  }) : _path = path,
       _now = now ?? DateTime.now;

  final Future<String> Function()? _path;
  final DateTime Function() _now;
  final int maxBytes;
  final bool mirror;
  Future<void> _pending = Future.value();

  static Future<String> defaultPath() async =>
      join(await appPath.homeDirPath, 'logs', 'update.log');

  Future<void> write(
    String step, {
    Duration? elapsed,
    Map<String, Object?> fields = const {},
  }) {
    final line = redactUrls(
      [
        'step=$step',
        if (elapsed != null) 'ms=${elapsed.inMilliseconds}',
        for (final MapEntry(:key, :value) in fields.entries)
          if (value != null) '$key=${_value(value)}',
      ].join(' '),
    );
    if (mirror) commonPrint.log('update: $line');
    final path = _path;
    if (path == null) return _pending;
    final stamped = '${_now().toUtc().toIso8601String()} $line\n';
    return _pending = _pending.then((_) => _append(path, stamped));
  }

  static String _value(Object value) {
    final text = value.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.length > 300 ? '${text.substring(0, 300)}…' : text;
  }

  Future<void> _append(Future<String> Function() path, String line) async {
    try {
      final file = File(await path());
      await file.parent.create(recursive: true);
      if (await file.exists() && await file.length() + line.length > maxBytes) {
        await file.rename('${file.path}.1');
      }
      await file.writeAsString(line, mode: FileMode.append, flush: true);
    } on FileSystemException catch (error) {
      if (mirror) commonPrint.log('update log not written: ${error.message}');
    }
  }

  Future<void> flush() => _pending;
}

UpdateLog updateLog = UpdateLog();

Future<String> updateManifestCacheDir() async =>
    join((await appPath.cacheDir.future).path, 'update-manifests');

class UpdateLogSpan {
  UpdateLogSpan(this.step, {Map<String, Object?> fields = const {}})
    : _watch = Stopwatch()..start() {
    unawaited(updateLog.write('$step.start', fields: fields));
  }

  final String step;
  final Stopwatch _watch;

  Duration get elapsed => _watch.elapsed;

  void end([Map<String, Object?> fields = const {}]) => unawaited(
    updateLog.write('$step.end', elapsed: _watch.elapsed, fields: fields),
  );

  void fail(Object error, [Map<String, Object?> fields = const {}]) =>
      unawaited(
        updateLog.write(
          '$step.fail',
          elapsed: _watch.elapsed,
          fields: {...fields, 'error': compactError(error)},
        ),
      );
}
