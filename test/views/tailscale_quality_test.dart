import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/tailscale/device_list.dart';
import 'package:fl_clash/views/tailscale/health.dart';
import 'package:fl_clash/views/tailscale/settings_cards.dart';
import 'package:fl_clash/views/tailscale/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' show TextButton;

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';
import 'tailscale_devices_fixtures.dart';
import 'tailscale_fixtures.dart';

TailscalePeerPing _done(
  TailscalePingOutcome outcome, {
  double ms = 0,
  TailscalePath? path,
}) => TailscalePeerPing(
  result: TailscalePingResult(outcome: outcome, latencyMs: ms, path: path),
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
  });

  group('device rows', () {
    Future<List<String>> pump(
      WidgetTester tester,
      List<TailscalePeer> peers,
      Map<String, TailscalePeerPing> pings,
    ) async {
      final pinged = <String>[];
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        TestApp(
          locale: const Locale('zh', 'CN'),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 920,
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
      expect(find.text('· 延迟 1234\u00A0ms'), findsOneWidget);
      expect(find.text('中继'), findsOneWidget);
      expect(find.text('暂无连接数据'), findsOneWidget);
      expect(find.text('超时'), findsOneWidget);
      expect(find.text('未测得'), findsOneWidget);
      expect(find.text('再测'), findsNWidgets(3));
      expect(find.text('测延迟'), findsNWidgets(2));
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

    testWidgets('a test runs for the one device, once at a time', (
      tester,
    ) async {
      final pinged = await pump(
        tester,
        [peer('a'), peer('bb')],
        {'bb': const TailscalePeerPing(measuring: true)},
      );

      await tester.tap(find.text('测延迟'));
      expect(pinged, ['a']);
      await tester.tap(find.text('测量中'));
      expect(pinged, ['a']);
      expect(
        tester.getSize(find.byType(TextButton).first).height,
        greaterThanOrEqualTo(44),
      );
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
      expect(find.text('无法连接中继服务器'), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
    });

    testWidgets('more open from 另有 N 项 and say so', (tester) async {
      await pump(tester, const [network, relay, custom]);
      expect(find.text('网络不可用'), findsOneWidget);
      expect(find.text('另有 2 项'), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(TailscaleHealthBanner)),
        matchesSemantics(isExpanded: false, hasExpandedState: true),
      );

      await tester.tap(find.text('另有 2 项'));
      await tester.pump();
      expect(find.text('网络不可用\n无法连接中继服务器\nState store failed'), findsOneWidget);
      expect(find.text('另有 2 项'), findsNothing);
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
          autoExit: const TailscaleAutoExit(expression: 'any', peerId: 'p2'),
        ),
      );
      expect(find.text('自动选择'), findsOneWidget);
      expect(find.text('当前使用：nas-sg'), findsOneWidget);
      expect(find.textContaining('auto:any'), findsNothing);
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
