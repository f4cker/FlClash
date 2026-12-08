import 'dart:ui' show CheckedState, Tristate;

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/tailscale/device_list.dart';
import 'package:fl_clash/views/tailscale/health.dart';
import 'package:fl_clash/views/tailscale/settings_cards.dart';
import 'package:fl_clash/views/tailscale/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' show IconButton, TextButton;

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';
import 'tailscale_devices_fixtures.dart';
import 'tailscale_fixtures.dart';

TailscalePeerPing _done(
  TailscalePingOutcome outcome, {
  double ms = 0,
  TailscalePath? path,
  DateTime? at,
}) => TailscalePeerPing(
  result: TailscalePingResult(
    outcome: outcome,
    latencyMs: ms,
    path: path,
    at: at,
  ),
);

TailscaleStatus _status({
  List<TailscalePeer>? peers,
  TailscalePrefs? prefs,
  TailscaleAutoExit? autoExit,
  List<TailscaleHealthWarning>? health,
}) => devicesStatus(peers: peers).copyWith(
  node: tsConnectedNode.copyWith(
    healthKnown: health != null,
    healthWarnings: health ?? const [],
  ),
  prefs: prefs,
  autoExit: autoExit,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(mockPreferences);

  group('connection data', () {
    test('the age reads in each plural form', () {
      final ru = lookupAppLocalizations(const Locale('ru'));
      expect(ru.tsPingAgeSpoken(21), 'измерено 21 минуту назад');
      expect(ru.tsPingAgeSpoken(7), 'измерено 7 минут назад');
      expect(ru.tsPingAgeSpoken(22), 'измерено 22 минуты назад');
      final en = lookupAppLocalizations(const Locale('en'));
      expect(en.tsPingAgeSpoken(1), 'measured 1 minute ago');
      expect(en.tsPingAge(7), '7 min ago');
      expect(
        lookupAppLocalizations(const Locale('zh')).tsPingAgeSpoken(7),
        '7 分钟前测得',
      );
    });

    test('the model reads what the Core reports', () {
      final peer = TailscalePeer.fromJson(const {
        'id': 'p1',
        'online': true,
        'active': true,
        'path': 'peer-relay',
        'cur-addr': '',
        'relay': 'tok',
        'peer-relay': '100.64.0.9:7',
        'rx-bytes': 2048,
        'tx-bytes': 1024,
        'last-handshake': '2026-12-07T08:00:00Z',
      });
      expect(peer.path, TailscalePath.peerRelay);
      expect(peer.relay, 'tok');
      expect(peer.rxBytes, 2048);
      expect(peer.lastHandshake, DateTime.utc(2026, 12, 7, 8));
      expect(
        TailscalePeer.fromJson(const {'id': 'p2', 'path': 'carrier'}).path,
        isNull,
      );

      final ping = TailscalePingResult.fromJson(const {
        'peer-id': 'p1',
        'outcome': 'lost',
        'latency-ms': 0,
      });
      expect(ping.outcome, TailscalePingOutcome.failed);

      final status = TailscaleStatus.fromJson({
        'node': {
          'name': 'ts',
          'generation': 1,
          'health-known': true,
          'health-warnings': [
            {'code': 'network-status', 'severity': 'high'},
          ],
        },
        'auto-exit': {'expression': 'any', 'peer-id': 'p2'},
      });
      expect(status.node.healthWarnings.single.code, 'network-status');
      expect(status.autoExit?.peerId, 'p2');
    });

    test('a path comes from the read or a successful test, never guessed', () {
      const relayHome = TailscalePeer(id: 'p', online: true, relay: 'tok');
      expect(tailscalePathOf(relayHome, null), isNull);
      expect(
        tailscalePathOf(
          relayHome,
          _done(TailscalePingOutcome.ok, path: TailscalePath.relay),
        ),
        TailscalePath.relay,
      );
      expect(
        tailscalePathOf(
          relayHome,
          _done(TailscalePingOutcome.timeout, path: TailscalePath.relay),
        ),
        isNull,
      );
      expect(
        tailscalePathOf(
          relayHome.copyWith(path: TailscalePath.direct),
          _done(TailscalePingOutcome.ok, path: TailscalePath.relay),
        ),
        TailscalePath.direct,
      );
    });

    test('a path a test found ages out after five minutes', () {
      const peer = TailscalePeer(id: 'p', online: true);
      final at = DateTime.utc(2026, 12, 7, 10);
      final ping = _done(
        TailscalePingOutcome.ok,
        path: TailscalePath.direct,
        at: at,
      );
      expect(
        tailscalePathOf(peer, ping, now: at.add(const Duration(minutes: 4))),
        TailscalePath.direct,
      );
      expect(
        tailscalePathOf(peer, ping, now: at.add(const Duration(minutes: 5))),
        isNull,
      );
    });
  });

  group('device rows', () {
    Future<List<String>> pump(
      WidgetTester tester,
      List<TailscalePeer> peers,
      Map<String, TailscalePeerPing> pings, {
      double width = 920,
      double textScale = 1,
    }) async {
      final pinged = <String>[];
      tester.view.physicalSize = Size(width + 80, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        TestApp(
          locale: const Locale('zh', 'CN'),
          child: MediaQuery.withClampedTextScaling(
            minScaleFactor: textScale,
            maxScaleFactor: textScale,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: TailscaleDeviceSection(
                  status: _status(peers: peers),
                  readFailed: false,
                  reading: false,
                  ownerKey: null,
                  query: '',
                  searchController: TextEditingController(),
                  onOwnerChanged: (_) {},
                  onQueryChanged: (_) {},
                  onRefresh: () {},
                  onCopy: (_) {},
                  pingOf: (peer) => pings[peer.id],
                  onPing: (peer) => pinged.add(peer.id),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      return pinged;
    }

    TailscalePeer peer(String id, {TailscalePath? path, bool online = true}) =>
        TailscalePeer(
          id: id,
          hostName: 'host-$id',
          addresses: ['100.64.0.${id.length}'],
          online: online,
          path: path,
        );

    testWidgets('path and latency each only when known', (tester) async {
      await pump(
        tester,
        [
          peer('a', path: TailscalePath.direct),
          peer('bb', path: TailscalePath.peerRelay),
          peer('ccc'),
          peer('dddd'),
          peer('eeeee'),
          peer('ffffff', online: false),
        ],
        {
          'a': _done(TailscalePingOutcome.ok, ms: 1234.4),
          'dddd': _done(TailscalePingOutcome.timeout),
          'eeeee': _done(TailscalePingOutcome.failed),
        },
      );

      expect(find.text('直连'), findsOneWidget);
      expect(find.text('· 1234\u00A0ms'), findsOneWidget);
      expect(find.text('中继'), findsOneWidget);
      expect(find.text('暂无连接数据'), findsOneWidget);
      expect(find.text('超时'), findsOneWidget);
      expect(find.text('未测得'), findsOneWidget);
      expect(find.byTooltip('再测'), findsNWidgets(3));
      expect(find.byTooltip('测延迟'), findsNWidgets(2));
      final semantics = tester.ensureSemantics();
      expect(
        tester.semantics.find(find.text('host-a')).label,
        startsWith('host-a，100.64.0.1，在线，直连，延迟 1234 毫秒\n'),
      );
      expect(
        tester.semantics.find(find.text('host-ffffff')).label,
        startsWith('host-ffffff，100.64.0.6，离线\n'),
      );
      expect(find.bySemanticsLabel('测量 host-a 的延迟'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('a test runs for the one device tapped', (tester) async {
      final pinged = await pump(tester, [peer('a'), peer('bb')], const {});

      await tester.tap(find.byTooltip('测延迟').first);
      expect(pinged, ['a']);
      final button = find.ancestor(
        of: find.byTooltip('测延迟').first,
        matching: find.byType(IconButton),
      );
      expect(tester.getSize(button).width, greaterThanOrEqualTo(44));
      expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
      final name = tester.getRect(find.text('host-a'));
      final line = tester.getRect(find.text('暂无连接数据').first);
      expect(line.top - name.bottom, lessThan(8), reason: 'no tall gap');
    });

    testWidgets('a test running disables no button; waiting ones show it', (
      tester,
    ) async {
      final pinged = await pump(
        tester,
        [peer('a'), peer('bb'), peer('ccc')],
        {
          'a': _done(TailscalePingOutcome.ok, ms: 23),
          'bb': const TailscalePeerPing(measuring: true),
          'ccc': const TailscalePeerPing(queued: true),
        },
      );

      final buttons = tester.widgetList<IconButton>(find.byType(IconButton));
      expect(buttons, isNotEmpty);
      expect(buttons.every((button) => button.onPressed != null), isTrue);
      expect(find.byTooltip('测量中'), findsOneWidget);
      expect(find.byTooltip('排队中，点击取消'), findsOneWidget);
      expect(find.bySemanticsLabel('正在测量 host-bb 的延迟'), findsOneWidget);
      expect(find.bySemanticsLabel('取消 host-ccc 的延迟测量排队'), findsOneWidget);

      await tester.tap(find.byTooltip('测量中'));
      expect(pinged, isEmpty, reason: 'the device measured ignores a tap');
      await tester.tap(find.byTooltip('再测'));
      await tester.tap(find.byTooltip('排队中，点击取消'));
      expect(pinged, ['a', 'ccc']);
    });

    testWidgets('a relay names its region; an old result its age', (
      tester,
    ) async {
      await pump(
        tester,
        [
          peer('a', path: TailscalePath.relay),
          peer('bb', path: TailscalePath.direct),
        ],
        {
          'a': TailscalePeerPing(
            result: TailscalePingResult(
              outcome: TailscalePingOutcome.ok,
              latencyMs: 180,
              path: TailscalePath.relay,
              derpRegion: 'sin',
              at: DateTime.now(),
            ),
          ),
          'bb': _done(
            TailscalePingOutcome.ok,
            ms: 23,
            path: TailscalePath.direct,
            at: DateTime.now().subtract(const Duration(minutes: 7)),
          ),
        },
      );

      expect(find.text('中继 sin'), findsOneWidget);
      expect(find.text('· 180\u00A0ms'), findsOneWidget);
      expect(find.text('· 23\u00A0ms'), findsOneWidget);
      expect(find.text('· 7 分钟前'), findsOneWidget);
      expect(find.text('暂无连接数据'), findsNothing);
    });

    testWidgets('a measured path the live one contradicts is not shown', (
      tester,
    ) async {
      final old = DateTime.now().subtract(const Duration(minutes: 9));
      await pump(
        tester,
        [
          peer('a', path: TailscalePath.relay),
          peer('bb'),
          peer('ccc', path: TailscalePath.direct),
        ],
        {
          'a': _done(
            TailscalePingOutcome.ok,
            ms: 23,
            path: TailscalePath.direct,
            at: DateTime.now(),
          ),
          'bb': _done(TailscalePingOutcome.failed, at: old),
          'ccc': _done(TailscalePingOutcome.timeout, at: old),
        },
      );

      expect(find.text('中继'), findsOneWidget);
      expect(find.text('· 23\u00A0ms'), findsNothing);
      expect(find.text('直连'), findsOneWidget);
      expect(find.text('未测得'), findsOneWidget);
      expect(find.text('· 超时'), findsOneWidget);
      expect(find.textContaining('分钟前'), findsNothing, reason: 'no age');
      final semantics = tester.ensureSemantics();
      expect(
        tester.semantics.find(find.text('host-a')).label,
        startsWith('host-a，100.64.0.1，在线，中继\n'),
      );
      semantics.dispose();
    });

    testWidgets('a narrow table stacks each device, at twice the text too', (
      tester,
    ) async {
      final pinged = await pump(
        tester,
        [
          peer('a', path: TailscalePath.direct).copyWith(
            hostName: 'a-really-long-device-name-from-the-office-network',
            exitNodeOption: true,
          ),
          peer('bb'),
        ],
        {'a': _done(TailscalePingOutcome.ok, ms: 1234)},
        width: 360,
        textScale: 2,
      );

      expect(tester.takeException(), isNull);
      expect(find.byTooltip('再测'), findsOneWidget);
      expect(find.byTooltip('测延迟'), findsOneWidget);
      expect(find.text('设备名称'), findsNothing, reason: 'no header when stacked');
      await tester.tap(find.byTooltip('测延迟'));
      expect(pinged, ['bb']);
    });
  });

  group('health', () {
    const network = TailscaleHealthWarning(
      code: 'network-status',
      severity: 'high',
    );
    const relay = TailscaleHealthWarning(
      code: 'no-derp-home',
      severity: 'medium',
    );
    const custom = TailscaleHealthWarning(
      code: 'state-store-health',
      severity: 'low',
      title: 'State store failed',
    );

    test('no snapshot is not healthy; codes repeat once, severe first', () {
      expect(tailscaleHealthOf(_status()), isEmpty);
      expect(tailscaleHealthOf(_status(health: const [])), isEmpty);
      final warnings = tailscaleHealthOf(
        _status(health: const [custom, relay, network, relay]),
      );
      expect(warnings.map((warning) => warning.code), [
        'network-status',
        'no-derp-home',
        'state-store-health',
      ]);
    });

    Future<void> pump(
      WidgetTester tester,
      List<TailscaleHealthWarning> warnings,
    ) async {
      await tester.pumpWidget(
        TestApp(
          locale: const Locale('zh', 'CN'),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 360,
              child: TailscaleHealthBanner(warnings: warnings),
            ),
          ),
        ),
      );
    }

    testWidgets('one reason alone, no button', (tester) async {
      await pump(tester, const [relay]);
      expect(find.text('中继服务器连接异常'), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
    });

    testWidgets('more open from 另有 N 项 and close from 收起', (tester) async {
      final semantics = tester.ensureSemantics();
      await pump(tester, const [network, relay, custom]);
      expect(find.text('网络不可用'), findsOneWidget);
      expect(find.text('中继服务器连接异常'), findsNothing);
      expect(find.text('另有 2 项'), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(TextButton)),
        matchesSemantics(
          label: '展开另外 2 项提醒',
          isButton: true,
          isEnabled: true,
          isFocusable: true,
          hasEnabledState: true,
          hasTapAction: true,
          hasFocusAction: true,
          isExpanded: false,
          hasExpandedState: true,
        ),
      );

      await tester.tap(find.text('另有 2 项'));
      await tester.pumpAndSettle();
      expect(find.text('网络不可用'), findsOneWidget);
      expect(find.text('中继服务器连接异常'), findsOneWidget);
      expect(find.text('State store failed'), findsOneWidget);
      expect(find.text('另有 2 项'), findsNothing);
      expect(find.text('收起'), findsOneWidget);
      final open = tester.getSemantics(find.byType(TextButton));
      expect(open.getSemanticsData().label, '收起提醒');
      expect(
        open.getSemanticsData().flagsCollection.isExpanded,
        Tristate.isTrue,
      );

      await tester.tap(find.text('收起'));
      await tester.pumpAndSettle();
      expect(find.text('中继服务器连接异常'), findsNothing);
      expect(find.text('另有 2 项'), findsOneWidget);
      semantics.dispose();
    });
  });

  group('auto exit', () {
    const exitPeer = TailscalePeer(
      id: 'p2',
      hostName: 'nas-sg',
      online: true,
      exitNodeOption: true,
    );

    test('only a named device of this read is in use', () {
      expect(
        tailscaleAutoExitViewOf(null),
        isA<TailscaleAutoExitUnconfirmed>(),
      );
      final using = tailscaleAutoExitViewOf(
        _status(
          peers: const [exitPeer],
          autoExit: const TailscaleAutoExit(expression: 'any', peerId: 'p2'),
        ),
      );
      expect((using as TailscaleAutoExitUsing).name, 'nas-sg');
      expect(using.online, isFalse, reason: 'the Core said so');
      expect(
        tailscaleAutoExitViewOf(
          _status(
            peers: const [exitPeer],
            autoExit: const TailscaleAutoExit(expression: 'any'),
          ),
        ),
        isA<TailscaleAutoExitUnconfirmed>(),
      );
      expect(
        tailscaleAutoExitViewOf(
          _status(
            peers: [exitPeer.copyWith(online: false)],
            autoExit: const TailscaleAutoExit(expression: 'any'),
          ),
        ),
        isA<TailscaleAutoExitNone>(),
      );
    });

    test('auto is no manual exit node and never shows auto:any', () {
      final status = _status(
        peers: const [exitPeer],
        prefs: const TailscalePrefs(autoExitNode: 'any', exitNodeId: 'p2'),
      );
      expect(tailscaleExitIsAuto(tsConnectedNode, status), isTrue);
      expect(tailscaleCurrentExitPeer(tsConnectedNode, status), isNull);
      expect(tailscaleExitValue(tsConnectedNode, status), isNull);
      expect(tailscaleIsAutoExit(tailscaleAutoExitValue), isTrue);
    });

    Future<List<String>> pump(
      WidgetTester tester,
      TailscaleStatus status,
    ) async {
      final chosen = <String>[];
      await tester.pumpWidget(
        TestApp(
          locale: const Locale('zh', 'CN'),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 520,
              child: TailscaleExitCard(
                node: tsConnectedNode,
                status: status,
                phase: TailscalePhase.connected,
                panel: const TailscalePanelNode(),
                onSelect: (peer) => chosen.add(peer?.id ?? 'none'),
                onAuto: () => chosen.add('auto'),
                onReadSettings: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return chosen;
    }

    testWidgets('the card names auto and the device it uses', (tester) async {
      await pump(
        tester,
        _status(
          peers: const [exitPeer],
          prefs: const TailscalePrefs(autoExitNode: 'any', exitNodeId: 'p2'),
          autoExit: const TailscaleAutoExit(
            expression: 'any',
            peerId: 'p2',
            online: true,
          ),
        ),
      );
      expect(find.text('自动选择'), findsOneWidget);
      expect(find.text('当前使用：nas-sg'), findsOneWidget);
      expect(find.textContaining('auto:any'), findsNothing);
    });

    testWidgets('an offline device auto uses says so', (tester) async {
      await pump(
        tester,
        _status(
          peers: [exitPeer.copyWith(online: false)],
          prefs: const TailscalePrefs(autoExitNode: 'any', exitNodeId: 'p2'),
          autoExit: const TailscaleAutoExit(expression: 'any', peerId: 'p2'),
        ),
      );
      expect(find.text('当前使用：nas-sg · 离线'), findsOneWidget);
    });

    testWidgets('no auto without an online exit device', (tester) async {
      await pump(
        tester,
        _status(
          peers: [exitPeer.copyWith(online: false)],
          prefs: const TailscalePrefs(),
        ),
      );
      await tester.tap(find.text('不使用出口节点'));
      await tester.pumpAndSettle();
      final auto = tester.getSemantics(find.text('自动选择'));
      expect(
        auto.getSemanticsData().flagsCollection.isEnabled,
        Tristate.isFalse,
      );
    });

    testWidgets('the chosen item reads as enabled and checked', (tester) async {
      final semantics = tester.ensureSemantics();
      final chosen = await pump(
        tester,
        _status(
          peers: [
            exitPeer,
            const TailscalePeer(
              id: 'p3',
              hostName: 'old-box',
              exitNodeOption: true,
            ),
          ],
          prefs: const TailscalePrefs(autoExitNode: 'any'),
          autoExit: const TailscaleAutoExit(
            expression: 'any',
            peerId: 'p2',
            online: true,
          ),
        ),
      );
      await tester.tap(find.text('自动选择'));
      await tester.pumpAndSettle();
      final node = tester.getSemantics(find.text('自动选择').last);
      final flags = node.getSemanticsData().flagsCollection;
      expect(flags.isEnabled, Tristate.isTrue);
      expect(flags.isChecked, CheckedState.isTrue);
      expect(flags.isInMutuallyExclusiveGroup, isTrue);
      final offline = tester.getSemantics(find.textContaining('old-box'));
      expect(
        offline.getSemanticsData().flagsCollection.isEnabled,
        Tristate.isFalse,
      );

      await tester.tap(find.text('自动选择').last);
      await tester.pumpAndSettle();
      expect(chosen, isEmpty, reason: 'the chosen one only closes');
      semantics.dispose();
    });

    testWidgets('the menu offers auto after 不使用', (tester) async {
      final chosen = await pump(
        tester,
        _status(peers: const [exitPeer], prefs: const TailscalePrefs()),
      );
      await tester.tap(find.text('不使用出口节点'));
      await tester.pumpAndSettle();
      final auto = find.text('自动选择');
      expect(auto, findsOneWidget);
      expect(find.text('由 Tailscale 选择出口节点'), findsOneWidget);
      expect(
        tester.getTopLeft(auto).dy,
        greaterThan(tester.getTopLeft(find.text('不使用出口节点').last).dy),
      );
      await tester.tap(auto);
      await tester.pumpAndSettle();
      expect(chosen, ['auto']);
    });
  });
}
