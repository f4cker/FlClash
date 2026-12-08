import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:prism_ui/prism_ui.dart';

import '../helpers/app_paths.dart';
import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';

class _Core extends Mock implements CoreHandlerInterface {}

class _CheckAction extends CommonAction {
  late UpdateCheck answer;
  Completer<void>? checkHold;
  int checks = 0;

  @override
  Future<UpdateCheck> checkForAppUpdate({
    bool automatic = false,
    CancelToken? cancelToken,
  }) async {
    checks++;
    await checkHold?.future;
    ref.read(availableUpdateStateProvider.notifier).value =
        answer is UpdateAvailable ? answer as UpdateAvailable : null;
    return answer;
  }
}

class _Exit extends SystemAction {
  int exits = 0;
  @override
  Future<void> handleExit([bool needSave = true]) async {
    exits++;
  }
}

class _Restart extends CoreAction {
  int restarts = 0;
  final flows = <UpdateFlow?>[];
  @override
  Future<bool> restartCore() async {
    restarts++;
    flows.add(ref.read(updateFlowStateProvider));
    return true;
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.bytes);
  final List<int> bytes;
  final requested = <Uri>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requested.add(options.uri);
    return ResponseBody.fromBytes(bytes, 200);
  }

  @override
  void close({bool force = false}) {}
}

class _HeldAdapter extends _Adapter {
  _HeldAdapter(super.bytes, this.hold);
  final Completer<void> hold;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requested.add(options.uri);
    await hold.future;
    return ResponseBody.fromBytes(bytes, 200);
  }
}

class _IdleTimer implements Timer {
  bool cancelled = false;
  @override
  void cancel() => cancelled = true;
  @override
  bool get isActive => !cancelled;
  @override
  int get tick => 0;
}

UpdateAvailable candidate({
  int build = 2026111902,
  ReleaseChannel channel = ReleaseChannel.stable,
}) {
  final bytes = utf8.encode('test archive');
  final manifest = MacUpdateManifest(
    version: '1.0.0',
    channel: channel,
    releaseVersion: '1.0.0',
    releaseTag: 'v1.0.0',
    build: build,
    helperBuild: build,
    minimumSystemVersion: '12.0',
    notes: 'Published release notes',
    published: '2026-11-19T00:00:00Z',
    assets: [
      MacUpdateAsset(
        arch: 'arm64',
        name: 'Flash-1.0.0-macos-arm64.zip',
        url: Uri.parse(
          'https://example.invalid/v1.0.0/Flash-1.0.0-macos-arm64.zip',
        ),
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
      ),
    ],
    envelope: Uint8List.fromList(utf8.encode('test-only-$build')),
  );
  return UpdateAvailable({'tag_name': manifest.tag}, manifest: manifest);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('macOS immediate update coordinator', () {
    late Directory home;
    late HttpClientAdapter previousAdapter;
    late _Adapter adapter;
    late _Core core;
    late _CheckAction action;
    late _Exit exit;
    late _Restart restart;
    late ProviderContainer container;
    late List<String> calls;
    late String prepareCode;
    late String installCode;
    Completer<void>? prepareHold;
    Completer<void>? installHold;
    const channel = MethodChannel('$packageName/mac_updater');

    setUp(() async {
      home = await Directory.systemTemp.createTemp('flash-update-fixture-');
      await useAppPaths(home);
      globalState.packageInfo = PackageInfo(
        appName: 'Flash',
        packageName: packageName,
        version: '0.9.15-mitm.12',
        buildNumber: '2026111901',
      );
      previousAdapter = request.releaseDio.httpClientAdapter;
      request.downloadBackoff = (_) => Duration.zero;
      adapter = _Adapter(utf8.encode('test archive'));
      request.releaseDio.httpClientAdapter = adapter;
      calls = [];
      prepareCode = 'ok';
      installCode = 'ok';
      prepareHold = null;
      installHold = null;
      core = _Core();
      when(() => core.stop()).thenAnswer((_) async {
        calls.add('stop');
        return const CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
        );
      });
      action = _CheckAction()..answer = candidate();
      exit = _Exit();
      restart = _Restart();
      container = ProviderContainer(
        overrides: [
          commonActionProvider.overrideWith(() => action),
          systemActionProvider.overrideWith(() => exit),
          coreActionProvider.overrideWith(() => restart),
          coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
        ],
      );
      globalState.container = container;
      container.listen(availableUpdateStateProvider, (_, _) {});
      container.listen(updateDownloadStateProvider, (_, _) {});
      container.listen(updateInstallBusyProvider, (_, _) {});
      container.read(commonActionProvider.notifier);
      container.read(availableUpdateStateProvider.notifier).value =
          action.answer as UpdateAvailable;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'identity') {
              return {'version': '0.9.15-mitm.12', 'build': 2026111901};
            }
            if (call.method == 'invalidate') return {'code': 'ok'};
            calls.add(call.method);
            if (call.method == 'prepare') {
              await prepareHold?.future;
              return {
                'code': prepareCode,
                if (prepareCode == 'ok') 'staged': '${home.path}/staged',
                if (prepareCode == 'ok') 'ticket': 'fixture-ticket',
              };
            }
            if (call.method == 'install') await installHold?.future;
            return {'code': call.method == 'install' ? installCode : 'ok'};
          });
    });
    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      request.releaseDio.httpClientAdapter = previousAdapter;
      container.dispose();
      await home.delete(recursive: true);
    });

    Future<void> pump(WidgetTester tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TestApp(
            locale: Locale('zh'),
            child: HostScaffold(body: SizedBox.shrink()),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> settleUntil(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done(), isTrue);
    }

    Future<void> closeFailure(WidgetTester tester) async {
      await settleUntil(
        tester,
        () => find.byType(TextButton).evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
    }

    Future<void> stageForLater(WidgetTester tester) async {
      final offered = action.checkUpdateResultHandle(
        action.answer,
        isUser: true,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.text(currentAppLocalizations.macUpdateDownloadAndInstall),
      );
      await tester.pumpAndSettle();
      await offered;
      await settleUntil(
        tester,
        () => container.read(updateDownloadStateProvider) is UpdateReady,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(currentAppLocalizations.macUpdateLater));
      await tester.pumpAndSettle();
      expect(container.read(updateInstallBusyProvider), isFalse);
    }

    testWidgets('notice shows exact installed and signed target metadata', (
      tester,
    ) async {
      await pump(tester);
      final shown = action.checkUpdateResultHandle(action.answer, isUser: true);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('当前版本：0.9.15-mitm.12 (2026111901)'),
        findsOneWidget,
      );
      expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
      expect(find.text('下载并安装'), findsOneWidget);
      expect(find.text('查看更新'), findsNothing);
      expect(calls, isEmpty);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      await shown;
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets(
      'one dialog carries notes and size and its confirm starts the download',
      (tester) async {
        await pump(tester);
        final shown = action.checkUpdateResultHandle(
          action.answer,
          isUser: true,
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('发现新版本'), findsOneWidget);
        expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
        expect(find.textContaining('Published release notes'), findsOneWidget);
        expect(find.textContaining('大小：'), findsOneWidget);
        expect(find.widgetWithText(TextButton, '取消'), findsOneWidget);
        expect(find.text('查看更新'), findsNothing);
        await tester.tap(find.widgetWithText(TextButton, '下载并安装'));
        await tester.pumpAndSettle();
        await shown;
        expect(find.text('发现新版本'), findsNothing);
        await settleUntil(tester, () => calls.contains('prepare'));
        expect(
          adapter.requested.single.path,
          endsWith('/Flash-1.0.0-macos-arm64.zip'),
        );
        await settleUntil(
          tester,
          () => container.read(updateDownloadStateProvider) is UpdateReady,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(currentAppLocalizations.macUpdateLater));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 10));
      },
    );

    testWidgets(
      'automatic check offers one dialog whose cancel stops reminding',
      (tester) async {
        await pump(tester);
        expect(container.read(appSettingProvider).autoCheckUpdate, isTrue);
        final shown = action.checkUpdateResultHandle(action.answer);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.textContaining('Published release notes'), findsOneWidget);
        expect(find.textContaining('大小：'), findsOneWidget);
        expect(find.text('下载并安装'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, '不再提示'));
        await tester.pumpAndSettle();
        await shown;
        expect(find.byType(AlertDialog), findsNothing);
        expect(container.read(appSettingProvider).autoCheckUpdate, isFalse);
        expect(calls, isEmpty);
        expect(adapter.requested, isEmpty);
      },
    );

    testWidgets(
      'whole immediate action rechecks, verifies, installs then exits once',
      (tester) async {
        await pump(tester);
        final expected = action.answer as UpdateAvailable;
        action.checkHold = Completer<void>();
        final operation = action.updateFromTray(expected);
        await action.updateFromTray(expected);
        expect(action.checks, 1);
        expect(container.read(updateInstallBusyProvider), isTrue);
        action.checkHold!.complete();
        await settleUntil(tester, () => exit.exits == 1);
        await operation;
        expect(calls, ['prepare', 'stop', 'install', 'relaunch']);
        expect(
          adapter.requested.single.path,
          endsWith('/Flash-1.0.0-macos-arm64.zip'),
        );
        expect(container.read(updateInstallBusyProvider), isFalse);
        expect(container.read(updateDownloadStateProvider), isNull);
        await tester.pump(const Duration(seconds: 10));
      },
    );

    for (final failure in ['hash', 'prepare', 'install', 'stop']) {
      testWidgets(
        '$failure failure never exits and releases duplicate-tap guard',
        (tester) async {
          await pump(tester);
          if (failure == 'hash') {
            request.releaseDio.httpClientAdapter = _Adapter(
              utf8.encode('tampered'),
            );
          }
          if (failure == 'prepare') prepareCode = 'rejected';
          if (failure == 'install') installCode = 'rolledBack';
          if (failure == 'stop') {
            when(() => core.stop()).thenThrow(StateError('stop failed'));
          }
          final operation = action.updateFromTray(
            action.answer as UpdateAvailable,
          );
          await closeFailure(tester);
          await settleUntil(
            tester,
            () => !container.read(updateInstallBusyProvider),
          );
          await operation;
          expect(exit.exits, 0);
          expect(calls, isNot(contains('relaunch')));
          if (failure == 'hash' || failure == 'prepare') {
            expect(calls, isNot(contains('stop')));
            expect(calls, isNot(contains('install')));
          }
          expect(container.read(updateInstallBusyProvider), isFalse);
          await tester.pump(const Duration(seconds: 10));
        },
      );
    }

    for (final point in ['prepare', 'stop']) {
      testWidgets(
        'closing beta switch during held $point revokes continuation',
        (tester) async {
          await pump(tester);
          final beta = candidate(channel: ReleaseChannel.beta);
          action.answer = beta;
          container
              .read(appSettingProvider.notifier)
              .update((s) => s.copyWith(receiveBetaUpdates: true));
          container.read(availableUpdateStateProvider.notifier).value = beta;
          final hold = Completer<void>();
          if (point == 'prepare') {
            prepareHold = hold;
          } else {
            when(() => core.stop()).thenAnswer((_) async {
              calls.add('stop');
              await hold.future;
              return const CoreLifecycleResult(
                revision: 1,
                outcome: CoreLifecycleOutcome.applied,
              );
            });
          }
          final operation = action.updateFromTray(beta);
          await settleUntil(tester, () => calls.contains(point));
          container
              .read(appSettingProvider.notifier)
              .update((s) => s.copyWith(receiveBetaUpdates: false));
          expect(container.read(availableUpdateStateProvider), isNull);
          expect(container.read(updateDownloadStateProvider), isNull);
          hold.complete();
          await settleUntil(
            tester,
            () => !container.read(updateInstallBusyProvider),
          );
          await operation;
          await tester.pumpAndSettle();
          expect(calls, isNot(contains('install')));
          expect(calls, isNot(contains('relaunch')));
          expect(exit.exits, 0);
          if (point == 'stop') expect(restart.restarts, 1);
        },
      );
    }

    testWidgets('cancel during prepare does not stop or install', (
      tester,
    ) async {
      await pump(tester);
      prepareHold = Completer<void>();
      final operation = action.updateFromTray(action.answer as UpdateAvailable);
      await settleUntil(tester, () => calls.contains('prepare'));
      action.cancelUpdateDownload();
      prepareHold!.complete();
      await settleUntil(
        tester,
        () => !container.read(updateInstallBusyProvider),
      );
      await operation;
      expect(calls, isNot(contains('stop')));
      expect(calls, isNot(contains('install')));
      expect(exit.exits, 0);
      expect(container.read(updateDownloadStateProvider), isNull);
      await tester.pump(const Duration(seconds: 10));
    });

    for (final fromTray in [false, true]) {
      testWidgets(
        'discard during held Core stop cancels install (tray: $fromTray)',
        (tester) async {
          await pump(tester);
          final stop = Completer<CoreLifecycleResult>();
          when(() => core.stop()).thenAnswer((_) {
            calls.add('stop');
            return stop.future;
          });
          if (!fromTray) await stageForLater(tester);
          final operation = fromTray
              ? action.updateFromTray(action.answer as UpdateAvailable)
              : action.installUpdate();
          await settleUntil(tester, () => calls.contains('stop'));
          expect(container.read(updateInstallCommittedProvider), isFalse);
          await tester.runAsync(action.discardUpdate);
          expect(container.read(updateDownloadStateProvider), isNull);
          stop.complete(
            const CoreLifecycleResult(
              revision: 1,
              outcome: CoreLifecycleOutcome.applied,
            ),
          );
          await settleUntil(
            tester,
            () => !container.read(updateInstallBusyProvider),
          );
          await operation;
          expect(calls, isNot(contains('install')));
          expect(calls, isNot(contains('relaunch')));
          expect(exit.exits, 0);
          expect(restart.restarts, 1);
          await tester.pump(const Duration(seconds: 10));
        },
      );
    }

    testWidgets(
      'non-tray install publishes busy and rejects discard after commit',
      (tester) async {
        await pump(tester);
        await stageForLater(tester);
        installHold = Completer<void>();
        final ready =
            container.read(updateDownloadStateProvider) as UpdateReady;
        final operation = action.installUpdate();
        await settleUntil(tester, () => calls.contains('install'));
        expect(container.read(updateInstallBusyProvider), isTrue);
        expect(container.read(updateInstallCommittedProvider), isTrue);
        await action.discardUpdate();
        expect(container.read(updateDownloadStateProvider), same(ready));
        expect(File(ready.path).existsSync(), isTrue);
        await action.installUpdate();
        await action.updateFromTray(action.answer as UpdateAvailable);
        expect(calls.where((call) => call == 'install'), hasLength(1));
        expect(action.checks, 0);
        installHold!.complete();
        await settleUntil(tester, () => exit.exits == 1);
        await operation;
        expect(container.read(updateInstallBusyProvider), isFalse);
        expect(container.read(updateInstallCommittedProvider), isFalse);
        await tester.pump(const Duration(seconds: 10));
      },
    );

    Future<void> dismissDialog(WidgetTester tester) async {
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();
    }

    testWidgets('automatic check offers a dismissed build once per run', (
      tester,
    ) async {
      await pump(tester);
      final first = action.checkUpdateResultHandle(action.answer);
      await tester.pumpAndSettle();
      expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
      await dismissDialog(tester);
      await first;
      expect(container.read(appSettingProvider).autoCheckUpdate, isTrue);

      await action.checkUpdateResultHandle(candidate());
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(container.read(availableUpdateStateProvider), isNotNull);

      final newer = action.checkUpdateResultHandle(
        candidate(build: 2026111903),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('可更新版本：1.0.0 (2026111903)'), findsOneWidget);
      await dismissDialog(tester);
      await newer;
      expect(calls, isEmpty);
      expect(adapter.requested, isEmpty);
    });

    testWidgets('manual check shows a build the automatic one offered', (
      tester,
    ) async {
      await pump(tester);
      final automatic = action.checkUpdateResultHandle(action.answer);
      await tester.pumpAndSettle();
      await dismissDialog(tester);
      await automatic;
      for (var i = 0; i < 2; i++) {
        final manual = action.checkUpdateResultHandle(
          action.answer,
          isUser: true,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
        await dismissDialog(tester);
        await manual;
      }
    });

    testWidgets(
      'automatic check stays quiet over an open dialog or a running download',
      (tester) async {
        await pump(tester);
        final manual = action.checkUpdateResultHandle(
          action.answer,
          isUser: true,
        );
        await tester.pumpAndSettle();
        await action.checkUpdateResultHandle(candidate(build: 2026111903));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.textContaining('(2026111903)'), findsNothing);
        await dismissDialog(tester);
        await manual;

        final download = container.read(updateDownloadStateProvider.notifier);
        download.value = const UpdateDownloading('v1.0.0');
        await action.checkUpdateResultHandle(candidate(build: 2026111904));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        download.value = null;

        final offered = action.checkUpdateResultHandle(
          candidate(build: 2026111904),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('(2026111904)'), findsOneWidget);
        await dismissDialog(tester);
        await offered;
      },
    );

    testWidgets('automatic check waits for the window to be visible', (
      tester,
    ) async {
      await pump(tester);
      final visible = container.read(appVisibleProvider.notifier);
      visible.value = false;
      await action.checkUpdateResultHandle(action.answer);
      await action.checkUpdateResultHandle(action.answer);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      visible.value = true;
      await tester.pumpAndSettle();
      expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
      await dismissDialog(tester);
      await action.checkUpdateResultHandle(action.answer);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets(
      'off macOS a release tag is offered once and can stop reminding',
      (tester) async {
        await pump(tester);
        UpdateAvailable release(String tag) =>
            UpdateAvailable({'tag_name': tag, 'body': 'Notes for $tag'});
        final first = action.checkUpdateResultHandle(release('v2.0.0'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Notes for v2.0.0'), findsOneWidget);
        await dismissDialog(tester);
        await first;
        await action.checkUpdateResultHandle(release('v2.0.0'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        final newer = action.checkUpdateResultHandle(release('v2.0.1'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Notes for v2.0.1'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, '不再提示'));
        await tester.pumpAndSettle();
        await newer;
        expect(container.read(appSettingProvider).autoCheckUpdate, isFalse);
      },
    );

    testWidgets(
      'turning the setting off mid-check drops the automatic prompt',
      (tester) async {
        await pump(tester);
        action.checkHold = Completer<void>();
        final automatic = action.autoCheckUpdate();
        await tester.pump();
        container
            .read(appSettingProvider.notifier)
            .update((state) => state.copyWith(autoCheckUpdate: false));
        action.checkHold!.complete();
        await tester.pumpAndSettle();
        expect(await automatic, BackgroundCheckOutcome.completed);
        expect(find.byType(AlertDialog), findsNothing);
        expect(container.read(availableUpdateStateProvider), isNotNull);
        final manual = action.checkUpdateResultHandle(
          action.answer,
          isUser: true,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
        await dismissDialog(tester);
        await manual;
      },
    );

    group('silent launch', () {
      late ValueNotifier<bool> shown;
      late _IdleTimer timer;

      Future<void> launch(WidgetTester tester) async {
        await pump(tester);
        shown = ValueNotifier(false);
        addTearDown(shown.dispose);
        timer = _IdleTimer();
        action.startUpdateChecks(
          windowShown: shown,
          periodicTimer: (_, _) => timer,
        );
        await tester.pumpAndSettle();
        expect(action.checks, 1);
        expect(find.byType(AlertDialog), findsNothing);
      }

      testWidgets('the launch prompt waits for the window to be shown', (
        tester,
      ) async {
        await launch(tester);
        shown.value = true;
        await tester.pumpAndSettle();
        expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
        await dismissDialog(tester);
        shown.value = false;
        shown.value = true;
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(timer.cancelled, isFalse);
      });

      testWidgets('turning the setting off while hidden drops the prompt', (
        tester,
      ) async {
        await launch(tester);
        container
            .read(appSettingProvider.notifier)
            .update((state) => state.copyWith(autoCheckUpdate: false));
        shown.value = true;
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      });
    });

    testWidgets('a user check supersedes an automatic one in flight', (
      tester,
    ) async {
      await pump(tester);
      final real = ProviderContainer();
      addTearDown(real.dispose);
      real.listen(lastUpdateCheckStateProvider, (_, _) {});
      // Made outside runAsync, the hold would complete in the fake zone.
      final (hold, held) = (await tester.runAsync(() async {
        final hold = Completer<void>();
        return (hold, _HeldAdapter(utf8.encode('not a signed manifest'), hold));
      }))!;
      request.releaseDio.httpClientAdapter = held;
      final action = real.read(commonActionProvider.notifier);
      Future<void> requests(int count) async {
        for (var i = 0; i < 100 && held.requested.length < count; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(held.requested, hasLength(count));
      }

      await tester.runAsync(() async {
        final automatic = action.autoCheckUpdate();
        await requests(1);
        final manual = action.checkForAppUpdate();
        await requests(2);
        expect(await action.autoCheckUpdate(), BackgroundCheckOutcome.skipped);
        hold.complete();
        expect(await automatic, BackgroundCheckOutcome.skipped);
        expect(await manual, isA<UpdateCheckFailed>());
        expect(await action.autoCheckUpdate(), BackgroundCheckOutcome.failed);
      });
      expect(held.requested, hasLength(3));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('automatic check never supersedes a pending manual check', (
      tester,
    ) async {
      await pump(tester);
      final real = ProviderContainer();
      addTearDown(real.dispose);
      real.listen(lastUpdateCheckStateProvider, (_, _) {});
      // Made outside runAsync, the hold would complete in the fake zone.
      final (hold, held) = (await tester.runAsync(() async {
        final hold = Completer<void>();
        return (hold, _HeldAdapter(utf8.encode('not a signed manifest'), hold));
      }))!;
      request.releaseDio.httpClientAdapter = held;
      final action = real.read(commonActionProvider.notifier);
      await tester.runAsync(() async {
        final manual = action.checkForAppUpdate();
        for (var i = 0; i < 100 && held.requested.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(held.requested, hasLength(1));
        expect(await action.autoCheckUpdate(), BackgroundCheckOutcome.skipped);
        hold.complete();
        expect(await manual, isA<UpdateCheckFailed>());
      });
      expect(held.requested, hasLength(1));
    });

    testWidgets('fetch failure retains known target and never claims latest', (
      tester,
    ) async {
      await pump(tester);
      final real = ProviderContainer();
      addTearDown(real.dispose);
      real.listen(availableUpdateStateProvider, (_, _) {});
      final known = candidate();
      real.read(availableUpdateStateProvider.notifier).value = known;
      request.releaseDio.httpClientAdapter = _Adapter(
        utf8.encode('not a signed manifest'),
      );
      final result = await tester.runAsync(
        real.read(commonActionProvider.notifier).checkForAppUpdate,
      );
      expect(result, isA<UpdateCheckFailed>());
      expect(real.read(availableUpdateStateProvider), same(known));
      expect(real.read(lastUpdateCheckStateProvider), isA<UpdateCheckFailed>());
      expect(exit.exits, 0);
      expect(calls, isEmpty);
    });

    testWidgets(
      'incomplete discovery still offers the verified update quietly',
      (tester) async {
        await pump(tester);
        final verified = candidate();
        final shown = action.checkUpdateResultHandle(
          UpdateAvailable(
            verified.release,
            manifest: verified.manifest,
            discoveryIncomplete: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        expect(find.textContaining('检查未完成'), findsNothing);
        expect(find.textContaining('可更新版本：1.0.0 (2026111902)'), findsOneWidget);
        expect(find.text('下载并安装'), findsOneWidget);
        await tester.tap(find.text(currentAppLocalizations.noLongerRemind));
        await tester.pumpAndSettle();
        await shown;
        expect(find.byType(AlertDialog), findsNothing);
        expect(calls, isEmpty);
      },
    );

    testWidgets('failed automatic check stays silent and never claims latest', (
      tester,
    ) async {
      await pump(tester);
      final real = ProviderContainer();
      addTearDown(real.dispose);
      real.listen(availableUpdateStateProvider, (_, _) {});
      real.listen(lastUpdateCheckStateProvider, (_, _) {});
      final known = candidate();
      real.read(availableUpdateStateProvider.notifier).value = known;
      request.releaseDio.httpClientAdapter = _Adapter(
        utf8.encode('not a signed manifest'),
      );
      final outcome = await tester.runAsync(
        real.read(commonActionProvider.notifier).autoCheckUpdate,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(outcome, BackgroundCheckOutcome.failed);
      expect(real.read(lastUpdateCheckStateProvider), isA<UpdateCheckFailed>());
      expect(real.read(availableUpdateStateProvider), same(known));
      for (final text in [
        currentAppLocalizations.updateCheckFailed,
        currentAppLocalizations.checkUpdateError,
        currentAppLocalizations.updateNoNewerStable,
        currentAppLocalizations.checkUpdate,
      ]) {
        expect(find.textContaining(text), findsNothing);
      }
      expect(find.textContaining('检查未完成'), findsNothing);
      expect(find.byType(TextButton), findsNothing);
      expect(calls, isEmpty);
    });

    testWidgets('a withdrawn build is reported, never installed', (
      tester,
    ) async {
      await pump(tester);
      final expected = action.answer as UpdateAvailable;
      action.answer = const UpdateUpToDate();
      final operation = action.updateFromTray(expected);
      await settleUntil(
        tester,
        () => container.read(updateFlowStateProvider) is UpdateFlowFailed,
      );
      await operation;
      await tester.pumpAndSettle();
      expect(container.read(availableUpdateStateProvider), isNull);
      expect(calls, ['cleanup']);
      expect(exit.exits, 0);
      expect(container.read(updateInstallBusyProvider), isFalse);
      final failed = container.read(updateFlowStateProvider);
      expect(failed, isA<UpdateFlowFailed>());
      expect(
        (failed as UpdateFlowFailed).reason,
        UpdateFailureReason.withdrawn,
      );
      expect(find.textContaining('已不再提供'), findsOneWidget);
      await tester.tap(find.byType(TextButton).first);
      await tester.pumpAndSettle();
      expect(container.read(updateFlowStateProvider), isNull);
    });

    testWidgets('a stale row installs the build the tray holds now', (
      tester,
    ) async {
      await pump(tester);
      final operation = action.updateFromTray(candidate());
      await settleUntil(tester, () => exit.exits == 1);
      await operation;
      expect(calls, ['prepare', 'stop', 'install', 'relaunch']);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('a newer build found meanwhile is installed instead, once', (
      tester,
    ) async {
      await pump(tester);
      final expected = action.answer as UpdateAvailable;
      action.answer = candidate(build: 2026111903);
      final flows = <UpdateFlow?>[];
      container.listen(updateFlowStateProvider, (_, next) => flows.add(next));
      final operation = action.updateFromTray(expected);
      await settleUntil(tester, () => exit.exits == 1);
      await operation;
      expect(action.checks, 1);
      expect(calls, ['prepare', 'stop', 'install', 'relaunch']);
      final running = flows.whereType<UpdateFlowRunning>();
      expect(running.first.step, UpdateStep.downloading);
      expect(running.first.version, '1.0.0+2026111902');
      final switched = running.firstWhere((flow) => flow.notice != null);
      expect(switched.notice, '已切换到 1.0.0 (2026111903)');
      expect(switched.version, '1.0.0+2026111903');
      expect(
        running.map((flow) => flow.step),
        containsAllInOrder([
          UpdateStep.preparing,
          UpdateStep.stoppingCore,
          UpdateStep.installing,
          UpdateStep.relaunching,
          UpdateStep.restarting,
        ]),
      );
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('the download shows as a download, not as a check', (
      tester,
    ) async {
      await pump(tester);
      action.checkHold = Completer<void>();
      final flows = <UpdateFlow?>[];
      container.listen(updateFlowStateProvider, (_, next) => flows.add(next));
      final operation = action.updateFromTray(action.answer as UpdateAvailable);
      await settleUntil(
        tester,
        () => flows.whereType<UpdateFlowRunning>().any(
          (flow) => flow.step == UpdateStep.checking,
        ),
      );
      final running = flows.whereType<UpdateFlowRunning>().toList();
      expect(running.first.step, UpdateStep.downloading);
      expect(
        running.where((flow) => flow.step == UpdateStep.downloading),
        isNotEmpty,
      );
      expect(running.last.step, UpdateStep.checking);
      expect(calls, isEmpty, reason: 'nothing is prepared before the verdict');
      action.checkHold!.complete();
      await settleUntil(tester, () => exit.exits == 1);
      await operation;
      await tester.pump(const Duration(seconds: 10));
    });

    for (final verdict in ['withdrawn', 'conflict']) {
      testWidgets('cancel while the check is pending ends quietly ($verdict)', (
        tester,
      ) async {
        await pump(tester);
        action.checkHold = Completer<void>();
        final flows = <UpdateFlow?>[];
        container.listen(updateFlowStateProvider, (_, next) => flows.add(next));
        final operation = action.updateFromTray(
          action.answer as UpdateAvailable,
        );
        await settleUntil(
          tester,
          () => switch (container.read(updateFlowStateProvider)) {
            UpdateFlowRunning(step: UpdateStep.checking) => true,
            _ => false,
          },
        );
        await tester.runAsync(action.cancelUpdate);
        await settleUntil(
          tester,
          () => !container.read(updateInstallBusyProvider),
        );
        await operation;
        action.answer = verdict == 'withdrawn'
            ? const UpdateUpToDate()
            : const UpdateCheckFailed(MacReleaseConflictException());
        action.checkHold!.complete();
        await tester.pumpAndSettle();
        expect(flows.whereType<UpdateFlowFailed>(), isEmpty);
        expect(container.read(updateFlowStateProvider), isNull);
        expect(find.text('更新失败'), findsNothing);
        expect(calls, ['cleanup']);
        expect(exit.exits, 0);
      });
    }

    testWidgets('a conflicting release found meanwhile stops the update', (
      tester,
    ) async {
      await pump(tester);
      action.answer = const UpdateCheckFailed(MacReleaseConflictException());
      final operation = action.updateFromTray(
        container.read(availableUpdateStateProvider)!,
      );
      await settleUntil(
        tester,
        () => container.read(updateFlowStateProvider) is UpdateFlowFailed,
      );
      await operation;
      await tester.pumpAndSettle();
      expect(
        (container.read(updateFlowStateProvider) as UpdateFlowFailed).reason,
        UpdateFailureReason.verification,
      );
      expect(calls, ['cleanup']);
      expect(exit.exits, 0);
      await closeFailure(tester);
    });

    testWidgets('cancel at the Core stop reads 正在取消 until it restarts', (
      tester,
    ) async {
      await pump(tester);
      final stop = Completer<CoreLifecycleResult>();
      when(() => core.stop()).thenAnswer((_) {
        calls.add('stop');
        return stop.future;
      });
      final operation = action.updateFromTray(action.answer as UpdateAvailable);
      await settleUntil(tester, () => calls.contains('stop'));
      await tester.runAsync(action.cancelUpdate);
      expect(
        (container.read(updateFlowStateProvider) as UpdateFlowRunning).step,
        UpdateStep.cancelling,
      );
      expect(container.read(updateInstallBusyProvider), isTrue);
      stop.complete(
        const CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
        ),
      );
      await settleUntil(
        tester,
        () => !container.read(updateInstallBusyProvider),
      );
      await operation;
      expect(restart.restarts, 1);
      expect(
        (restart.flows.single as UpdateFlowRunning).step,
        UpdateStep.cancelling,
      );
      expect(container.read(updateFlowStateProvider), isNull);
      expect(calls, isNot(contains('install')));
      expect(exit.exits, 0);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('a failure releases busy while its dialog is still open', (
      tester,
    ) async {
      await pump(tester);
      prepareCode = 'rejected';
      final operation = action.updateFromTray(action.answer as UpdateAvailable);
      await settleUntil(
        tester,
        () => container.read(updateFlowStateProvider) is UpdateFlowFailed,
      );
      await operation;
      await tester.pumpAndSettle();
      expect(find.text('更新失败'), findsOneWidget);
      expect(container.read(updateInstallBusyProvider), isFalse);
      final failed = container.read(updateFlowStateProvider);
      expect(
        (failed as UpdateFlowFailed).reason,
        UpdateFailureReason.verification,
      );
      prepareCode = 'ok';
      final retry = action.retryUpdate();
      await settleUntil(tester, () => exit.exits == 1);
      await retry;
      expect(calls, [
        'prepare',
        'cleanup',
        'prepare',
        'stop',
        'install',
        'relaunch',
      ]);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('cancel from the tray stops the download and clears the row', (
      tester,
    ) async {
      await pump(tester);
      final hold = Completer<void>();
      request.releaseDio.httpClientAdapter = _HeldAdapter(
        utf8.encode('test archive'),
        hold,
      );
      final operation = action.updateFromTray(action.answer as UpdateAvailable);
      await settleUntil(
        tester,
        () => container.read(updateFlowStateProvider) is UpdateFlowRunning,
      );
      await tester.runAsync(action.cancelUpdate);
      hold.complete();
      await settleUntil(
        tester,
        () => !container.read(updateInstallBusyProvider),
      );
      await operation;
      expect(container.read(updateFlowStateProvider), isNull);
      expect(container.read(updateDownloadStateProvider), isNull);
      expect(calls, ['cleanup']);
      expect(find.text('更新失败'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
    });
  }, skip: !Platform.isMacOS);
}
