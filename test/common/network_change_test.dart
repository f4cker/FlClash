import 'package:fl_clash/common/network_change.dart';
import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/core/spill.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockCore extends Mock implements CoreHandlerInterface {}

class _CallRecorder extends CoreHandlerInterface {
  final calls = <(CoreMethod, Object?)>[];

  static const _result = CoreLifecycleResult(
    revision: 1,
    outcome: CoreLifecycleOutcome.applied,
  );

  @override
  Future<CoreLifecycleResult> start() async => _result;

  @override
  Future<CoreLifecycleResult> restart() => start();

  @override
  Future<CoreLifecycleResult> stop() => start();

  @override
  Future<CoreLifecycleResult> close() => start();

  @override
  Future<Object?> invokeMethod({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
    CoreResultModel? model,
  }) async {
    calls.add((method, arguments));
    return null;
  }
}

typedef _Report = ({bool wake, Duration? slept});

Future<void> _wake(Map<String, Object?> arguments) async {
  final message = const StandardMethodCodec().encodeMethodCall(
    MethodCall('didWake', arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(SystemWake.channelName, message, (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('NetworkChangeReporter', () {
    late List<_Report> reports;
    late NetworkChangeReporter reporter;

    setUp(() {
      reports = [];
      reporter = NetworkChangeReporter(({wake = false, slept}) async {
        reports.add((wake: wake, slept: slept));
        return true;
      });
    });
    tearDown(() => reporter.dispose());

    testWidgets('reports a burst of network events once after 200 ms', (
      tester,
    ) async {
      reporter.networkChanged();
      await tester.pump(const Duration(milliseconds: 150));
      reporter.networkChanged();
      await tester.pump(const Duration(milliseconds: 199));
      expect(reports, isEmpty);

      await tester.pump(const Duration(milliseconds: 1));
      expect(reports, [(wake: false, slept: null)]);
    });

    testWidgets('a wake inside a burst marks the report as a wake', (
      tester,
    ) async {
      reporter.networkChanged();
      reporter.woke(const Duration(minutes: 30));
      reporter.networkChanged();
      await tester.pump(const Duration(milliseconds: 200));
      reporter.networkChanged();
      await tester.pump(const Duration(milliseconds: 200));

      expect(reports, [
        (wake: true, slept: const Duration(minutes: 30)),
        (wake: false, slept: null),
      ]);
    });

    testWidgets('two wakes keep the longer, and an unknown sleep wins', (
      tester,
    ) async {
      reporter.woke(const Duration(seconds: 5));
      reporter.woke(const Duration(minutes: 5));
      await tester.pump(const Duration(milliseconds: 200));
      reporter.woke(const Duration(minutes: 5));
      reporter.woke(null);
      await tester.pump(const Duration(milliseconds: 200));

      expect(reports, [
        (wake: true, slept: const Duration(minutes: 5)),
        (wake: true, slept: null),
      ]);
    });
  });

  testWidgets('a wake the Core missed while disconnected is sent on connect', (
    tester,
  ) async {
    final core = _MockCore();
    when(
      () => core.reportNetworkChange(
        wake: any(named: 'wake'),
        slept: any(named: 'slept'),
      ),
    ).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
      ],
    );
    addTearDown(container.dispose);
    final reporter = NetworkChangeReporter(
      container.read(coreActionProvider.notifier).reportNetworkChange,
    );
    addTearDown(reporter.dispose);

    reporter.woke(const Duration(minutes: 30));
    await tester.pump(const Duration(milliseconds: 200));
    reporter.coreConnected();
    await tester.pump(const Duration(milliseconds: 200));
    verifyNever(
      () => core.reportNetworkChange(
        wake: any(named: 'wake'),
        slept: any(named: 'slept'),
      ),
    );

    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    reporter.coreConnected();
    await tester.pump(const Duration(milliseconds: 200));
    reporter.coreConnected();
    await tester.pump(const Duration(milliseconds: 200));

    verify(
      () => core.reportNetworkChange(
        wake: true,
        slept: const Duration(minutes: 30),
      ),
    ).called(1);
  });

  test('a wake reads how long the Mac slept when it knows', () {
    expect(
      SystemWake.sleptOf({'sleptMs': 1800000}),
      const Duration(minutes: 30),
    );
    expect(SystemWake.sleptOf({'sleptMs': 0}), isNull);
    expect(SystemWake.sleptOf(null), isNull);
  });

  testWidgets('a wake from the Mac reaches the Core as a wake', (tester) async {
    final core = _MockCore();
    when(
      () => core.reportNetworkChange(
        wake: any(named: 'wake'),
        slept: any(named: 'slept'),
      ),
    ).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
      ],
    );
    addTearDown(container.dispose);
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    final reporter = NetworkChangeReporter(
      container.read(coreActionProvider.notifier).reportNetworkChange,
    );
    addTearDown(reporter.dispose);
    final subscription = SystemWake().wakes.listen(reporter.woke);
    addTearDown(subscription.cancel);

    await _wake({'sleptMs': 1800000});
    await tester.pump(const Duration(milliseconds: 200));

    verify(
      () => core.reportNetworkChange(
        wake: true,
        slept: const Duration(minutes: 30),
      ),
    ).called(1);
  });

  test('a wake reaches the Core with how long it slept', () async {
    final core = _CallRecorder();
    await core.reportNetworkChange(
      wake: true,
      slept: const Duration(minutes: 30),
    );
    await core.reportNetworkChange();

    expect(core.calls.map((call) => call.$1), [
      CoreMethod.networkChanged,
      CoreMethod.networkChanged,
    ]);
    expect(core.calls.map((call) => call.$2), [
      {'wake': true, 'slept-ms': 1800000},
      null,
    ]);
  });
}
