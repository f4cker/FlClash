// The latency test as a user drives it on the whole page, the real providers
// over a fake Core. TS_LATENCY_FRAMES=<dir> also saves a PNG of each step.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/manager/theme_manager.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/tailscale/tailscale.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:prism_ui/prism_ui.dart' show IconButton, ThemeMode;

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';
import 'tailscale_fixtures.dart';

class _MockCore extends Mock implements CoreHandlerInterface {}

final _outDir = Platform.environment['TS_LATENCY_FRAMES'];
final _shoot = _outDir != null && _outDir!.isNotEmpty;
const _unicodeFont = '/System/Library/Fonts/Supplemental/Arial Unicode.ttf';
const _size = Size(1100, 1000);

Future<void> _loadFont(String family, String path) async {
  final loader = FontLoader(family)
    ..addFont(Future.value(ByteData.sublistView(File(path).readAsBytesSync())));
  await loader.load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    registerFallbackValue(const TailscaleNodeRef(name: '', generation: 0));
    if (!_shoot) return;
    WidgetsApp.debugAllowBannerOverride = false;
    await _loadFont('Roboto', _unicodeFont);
    await _loadFont('JetBrainsMono', 'assets/fonts/JetBrainsMono-Regular.ttf');
    Directory(_outDir!).createSync(recursive: true);
  });

  late ProviderContainer container;
  late _MockCore core;

  setUp(() async {
    await mockPreferences();
    core = _MockCore();
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(TestProfiles.new),
        currentProfileProvider.overrideWithValue(tsProfile),
        coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
      ],
    );
    globalState.container = container;
    container.read(viewSizeProvider.notifier).update((_) => _size);
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    container.read(currentPageLabelProvider.notifier).value =
        PageLabel.tailscale;
  });

  tearDown(() => container.dispose());

  TailscaleStatus statusOf(TailscaleNode node) {
    final status = tsConnectedStatus(node: node);
    return status.copyWith(
      peers: [
        for (final peer in status.peers)
          peer.copyWith(
            path: switch (peer.id) {
              'n1' || 'n3' => TailscalePath.direct,
              'n2' => TailscalePath.relay,
              _ => null,
            },
          ),
      ],
    );
  }

  void serve(TailscaleNode node) {
    when(() => core.getTailscaleNodes()).thenAnswer((_) async => [node]);
    when(
      () => core.getTailscaleStatus(any()),
    ).thenAnswer((_) async => statusOf(node));
  }

  final boundary = GlobalKey();
  final steps = <String>[];

  Future<void> frame(WidgetTester tester, String name) async {
    steps.add(name);
    await tester.pump(const Duration(milliseconds: 50));
    if (!_shoot) return;
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1568 / _size.width);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      await File(
        '$_outDir/${steps.length.toString().padLeft(2, '0')}-$name.png',
      ).writeAsBytes(data!.buffer.asUint8List());
    });
  }

  Finder idle(String device) => find.bySemanticsLabel('测量 $device 的延迟');
  Finder measuring(String device) => find.bySemanticsLabel('正在测量 $device 的延迟');
  Finder queued(String device) => find.bySemanticsLabel('取消 $device 的延迟测量排队');

  testWidgets('measure, queue, cancel, keep through refreshes', (tester) async {
    tester.view.physicalSize = _size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var node = tsConnectedNode;
    serve(node);
    final replies = <String, Completer<TailscalePingResult>>{};
    final calls = <(String, int)>[];
    var coreGeneration = node.generation;
    when(() => core.pingTailscale(any(), any())).thenAnswer((invocation) {
      final ref = invocation.positionalArguments[0] as TailscaleNodeRef;
      final peer = invocation.positionalArguments[1] as String;
      calls.add((peer, ref.generation));
      if (ref.generation != coreGeneration) {
        throw const CoreMethodException(
          code: 'tailscale_stale_generation',
          message: 'stale',
        );
      }
      return (replies[peer] = Completer()).future;
    });
    TailscalePingResult ok(String peer, double ms, TailscalePath path) =>
        TailscalePingResult(
          peerId: peer,
          outcome: TailscalePingOutcome.ok,
          latencyMs: ms,
          path: path,
          derpRegion: path == TailscalePath.relay ? 'sin' : '',
          at: DateTime.now(),
        );

    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: UncontrolledProviderScope(
          container: container,
          child: Consumer(
            builder: (context, ref, _) => TestApp(
              locale: const Locale('zh', 'CN'),
              theme: watchAppTheme(ref, Brightness.light),
              themeMode: ThemeMode.light,
              child: TailscaleView(
                clock: () => tsNow,
                launcher: (_) async => true,
              ),
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.ensureVisible(idle('studio-mac'));
    await frame(tester, 'idle');
    final buttons = find.descendant(
      of: find.bySemanticsLabel(RegExp(r'的延迟(测量排队)?$')),
      matching: find.byType(IconButton),
    );
    void expectNoneDisabled() {
      expect(buttons, findsNWidgets(3), reason: 'one per online device');
      expect(
        tester
            .widgetList<IconButton>(buttons)
            .every((button) => button.onPressed != null),
        isTrue,
      );
    }

    await tester.tap(idle('studio-mac'));
    await frame(tester, 'device1-measuring');
    expect(measuring('studio-mac'), findsOneWidget);
    expect(calls, [('n1', 3)]);

    await tester.tap(idle('nas-sg'));
    await frame(tester, 'device2-queued');
    expect(queued('nas-sg'), findsOneWidget);
    expect(find.byTooltip('排队中，点击取消'), findsOneWidget);
    expectNoneDisabled();

    await tester.tap(queued('nas-sg'));
    await frame(tester, 'device2-cancelled');
    expect(idle('nas-sg'), findsOneWidget);
    expect(queued('nas-sg'), findsNothing);

    await tester.tap(idle('nas-sg'));
    await frame(tester, 'device2-queued-again');
    expect(queued('nas-sg'), findsOneWidget);
    expect(calls, [('n1', 3)], reason: 'one test at a time');

    replies['n1']!.complete(ok('n1', 23, TailscalePath.direct));
    await frame(tester, 'device1-done-device2-starts');
    expect(find.text('· 23\u00A0ms'), findsOneWidget);
    expect(measuring('nas-sg'), findsOneWidget);
    expect(calls, [('n1', 3), ('n2', 3)]);
    expectNoneDisabled();

    replies['n2']!.complete(ok('n2', 180, TailscalePath.relay));
    await frame(tester, 'device2-done');
    expect(find.text('中继 sin'), findsOneWidget);
    expect(find.text('· 180\u00A0ms'), findsOneWidget);

    for (var i = 0; i < 2; i++) {
      await tester.pump(tailscalePollInterval);
      await tester.pump(const Duration(milliseconds: 100));
    }
    verify(() => core.getTailscaleStatus(any())).called(greaterThan(1));
    await frame(tester, 'after-polls');
    expect(find.text('· 23\u00A0ms'), findsOneWidget);
    expect(find.text('· 180\u00A0ms'), findsOneWidget);

    node = tsConnectedNode.copyWith(generation: 4);
    coreGeneration = 4;
    serve(node);
    container.invalidate(tailscaleNodesProvider);
    await tester.pump(tailscalePollInterval);
    await tester.pump(const Duration(milliseconds: 100));
    await frame(tester, 'after-new-instance');
    expect(find.text('· 23\u00A0ms'), findsOneWidget);
    expect(find.text('· 180\u00A0ms'), findsOneWidget);

    // beta.17 kept the old result here and the blue button seemed dead.
    coreGeneration = 5;
    serve(tsConnectedNode.copyWith(generation: 5));
    await tester.tap(idle('laptop-pat'));
    await frame(tester, 'stale-instance-tapped');
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(calls.sublist(2), [('n3', 4), ('n3', 5)]);
    replies['n3']!.complete(ok('n3', 31, TailscalePath.direct));
    await tester.pump(tailscalePollInterval);
    await tester.pump(const Duration(milliseconds: 100));
    await frame(tester, 'stale-instance-measured');
    expect(find.text('· 31\u00A0ms'), findsOneWidget);
    expect(find.text('· 23\u00A0ms'), findsOneWidget);
    expectNoneDisabled();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}
