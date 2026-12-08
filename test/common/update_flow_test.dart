import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/tray.dart';
import 'package:fl_clash/common/update_flow.dart';
import 'package:fl_clash/common/update_log.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('progress figures', () {
    test('sizes share the total unit and the rate is per second', () {
      const mb = 1024 * 1024;
      expect(
        updateProgressSizes((23.1 * mb).round(), (62.4 * mb).round()),
        '23.1/62.4 MB',
      );
      expect(updateProgressSizes(512 * 1024, (1.5 * mb).round()), '0.5/1.5 MB');
      expect(updateProgressSizes(300, 900), '300/900 B');
      expect(updateProgressSizes(3 * mb, 0), '3.0 MB');
      expect(updateRate((2.1 * mb).round()), '2.1 MB/s');
      expect(updateRate(800), '800 B/s');
    });

    test('percent is clamped and absent without a total', () {
      expect(
        const UpdateFlowRunning('v', UpdateStep.downloading).percent,
        isNull,
      );
      expect(
        const UpdateFlowRunning(
          'v',
          UpdateStep.downloading,
          received: 37,
          total: 100,
        ).percent,
        37,
      );
      expect(
        const UpdateFlowRunning(
          'v',
          UpdateStep.downloading,
          received: 120,
          total: 100,
        ).percent,
        100,
      );
    });

    test('only installing and relaunching cannot be cancelled', () {
      for (final step in UpdateStep.values) {
        expect(
          UpdateFlowRunning('v', step).cancellable,
          step != UpdateStep.installing && step != UpdateStep.relaunching,
          reason: step.name,
        );
      }
    });

    test('copyWith keeps the version and notice', () {
      const flow = UpdateFlowRunning(
        '1.0.0',
        UpdateStep.checking,
        notice: 'newer',
      );
      final next = flow.copyWith(step: UpdateStep.downloading, received: 5);
      expect(next.version, '1.0.0');
      expect(next.notice, 'newer');
      expect(next.step, UpdateStep.downloading);
      expect(next.received, 5);
    });

    test('rate meter averages over its window and restarts on a reset', () {
      var now = DateTime(2026);
      final meter = UpdateRateMeter(now: () => now);
      expect(meter.add(0), 0);
      now = now.add(const Duration(seconds: 1));
      expect(meter.add(1000), 1000);
      now = now.add(const Duration(seconds: 1));
      expect(meter.add(3000), 1500);
      now = now.add(const Duration(seconds: 5));
      expect(meter.add(4000), 200);
      now = now.add(const Duration(seconds: 1));
      expect(meter.add(10), 0);
    });
  });

  test('every step and failure has a label in Chinese', () {
    final l10n = lookupAppLocalizations(const Locale('zh'));
    const mb = 1024 * 1024;
    expect(
      updateStepLabel(
        UpdateFlowRunning(
          '1.0.0',
          UpdateStep.downloading,
          received: (23.1 * mb).round(),
          total: (62.4 * mb).round(),
          bytesPerSecond: (2.1 * mb).round(),
        ),
        l10n,
      ),
      '下载中 37% · 23.1/62.4 MB · 2.1 MB/s',
    );
    expect(
      [
        for (final step in UpdateStep.values)
          if (step != UpdateStep.downloading)
            updateStepLabel(UpdateFlowRunning('1.0.0', step), l10n),
      ],
      ['检查最新版本…', '校验文件…', '准备安装…', '停止内核…', '正在安装…', '即将重启'],
    );
    for (final reason in UpdateFailureReason.values) {
      expect(updateFailureLabel(reason, l10n), isNotEmpty);
    }
  });

  group('update log', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('update-log-'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('writes timed steps without query strings', () async {
      final path = '${dir.path}/logs/update.log';
      final log = UpdateLog(
        path: () async => path,
        now: () => DateTime.utc(2026, 12, 8, 1, 2, 3),
        mirror: false,
      );
      final signed = Uri.parse(
        'https://release-assets.example/a/Flash.zip?sig=secret&token=t',
      );
      await log.write(
        'download.retry',
        elapsed: const Duration(milliseconds: 1234),
        fields: {'url': updateLogUrl(signed), 'attempt': 1, 'skip': null},
      );
      await log.flush();
      final text = File(path).readAsStringSync();
      expect(
        text,
        '2026-12-08T01:02:03.000Z step=download.retry ms=1234 '
        'url=release-assets.example/a/Flash.zip attempt=1\n',
      );
      expect(text, isNot(contains('secret')));
    });

    test('rotates past its size and keeps one older file', () async {
      final path = '${dir.path}/update.log';
      final log = UpdateLog(
        path: () async => path,
        maxBytes: 200,
        mirror: false,
      );
      for (var i = 0; i < 12; i++) {
        unawaited(log.write('step$i', fields: {'pad': 'x' * 20}));
      }
      await log.flush();
      expect(File(path).lengthSync(), lessThanOrEqualTo(200));
      expect(File('$path.1').existsSync(), isTrue);
      expect(File(path).readAsStringSync(), contains('step=step11'));
    });

    test('a path it cannot write is not an error', () async {
      final blocker = File('${dir.path}/file')..writeAsStringSync('x');
      final log = UpdateLog(
        path: () async => '${blocker.path}/update.log',
        mirror: false,
      );
      await log.write('step');
      await log.flush();
    });
  });
}
