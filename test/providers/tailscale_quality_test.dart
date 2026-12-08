import 'dart:async';

import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/preferences.dart';

class _MockCore extends Mock implements CoreHandlerInterface {}

const _node = TailscaleNode(
  profileId: 42,
  name: 'ts',
  generation: 3,
  controlUrl: 'https://controlplane.tailscale.com',
);

const _peer = TailscalePeer(id: 'p1', hostName: 'studio-mac', online: true);

void main() {
  setUpAll(() {
    registerFallbackValue(const TailscaleNodeRef(name: '', generation: 0));
  });

  late _MockCore core;

  setUp(() async {
    core = _MockCore();
    await mockPreferences();
  });

  ProviderContainer build() {
    final container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
        tailscaleNodeRecordsProvider.overrideWithBuild((_, _) => const []),
      ],
    );
    addTearDown(container.dispose);
    container.listen(tailscalePingsProvider, (_, _) {});
    return container;
  }

  TailscaleAction action(ProviderContainer container) =>
      container.read(tailscaleActionProvider.notifier);

  TailscalePeerPing? pingOf(ProviderContainer container, TailscaleNode node) =>
      container.read(tailscalePingsProvider).of(node, _peer.id);

  test('one test per device at a time, and its result stays', () async {
    final container = build();
    final reply = Completer<TailscalePingResult>();
    when(
      () => core.pingTailscale(any(), any()),
    ).thenAnswer((_) => reply.future);

    final first = action(container).ping(_node, _peer);
    expect(pingOf(container, _node)?.measuring, isTrue);
    await action(container).ping(_node, _peer);
    verify(() => core.pingTailscale(any(), 'p1')).called(1);

    reply.complete(
      const TailscalePingResult(
        peerId: 'p1',
        outcome: TailscalePingOutcome.ok,
        latencyMs: 18,
        path: TailscalePath.direct,
      ),
    );
    await first;
    final ping = pingOf(container, _node)!;
    expect(ping.measuring, isFalse);
    expect(ping.result?.latencyMs, 18);
  });

  test('a test that errors is a failure, never a timeout', () async {
    final container = build();
    when(() => core.pingTailscale(any(), any())).thenThrow(
      const CoreMethodException(
        code: 'tailscale_peer_offline',
        message: 'offline',
      ),
    );

    await action(container).ping(_node, _peer);

    expect(
      pingOf(container, _node)?.result?.outcome,
      TailscalePingOutcome.failed,
    );
  });

  test('another generation or a cleared board starts from none', () async {
    final container = build();
    when(() => core.pingTailscale(any(), any())).thenAnswer(
      (_) async => const TailscalePingResult(outcome: TailscalePingOutcome.ok),
    );
    await action(container).ping(_node, _peer);

    expect(pingOf(container, _node.copyWith(generation: 4)), isNull);
    container.read(tailscalePingsProvider.notifier).clear();
    expect(pingOf(container, _node), isNull);
  });

  test('a result that lands after the board was cleared is dropped', () async {
    final container = build();
    final reply = Completer<TailscalePingResult>();
    when(
      () => core.pingTailscale(any(), any()),
    ).thenAnswer((_) => reply.future);

    final pending = action(container).ping(_node, _peer);
    container.read(tailscalePingsProvider.notifier).clear();
    reply.complete(const TailscalePingResult(outcome: TailscalePingOutcome.ok));
    await pending;

    expect(pingOf(container, _node), isNull);
  });

  TailscaleStatus statusOf(String user, {TailscaleNode node = _node}) =>
      TailscaleStatus(
        node: node.copyWith(backendState: TailscaleBackendState.running),
        loginUser: TailscaleUser(id: user),
      );

  void showStatus(ProviderContainer container, TailscaleStatus status) {
    container
        .read(tailscalePanelNodesProvider.notifier)
        .change(_node.key, (state) => state.copyWith(status: status));
  }

  const other = TailscalePeer(id: 'p2', hostName: 'nas', online: true);
  const good = TailscalePingResult(
    peerId: 'p1',
    outcome: TailscalePingOutcome.ok,
    latencyMs: 18,
  );

  test('no test of another device starts while one runs', () async {
    final container = build();
    final reply = Completer<TailscalePingResult>();
    when(
      () => core.pingTailscale(any(), any()),
    ).thenAnswer((_) => reply.future);

    final first = action(container).ping(_node, _peer);
    await action(container).ping(_node, other);
    verifyNever(() => core.pingTailscale(any(), 'p2'));
    expect(container.read(tailscalePingsProvider).busy, isTrue);

    reply.complete(good);
    await first;
    expect(container.read(tailscalePingsProvider).busy, isFalse);
  });

  for (final code in ['tailscale_ping_busy', 'tailscale_stale_generation']) {
    test('a test refused as $code keeps the result before', () async {
      final container = build();
      when(
        () => core.pingTailscale(any(), any()),
      ).thenAnswer((_) async => good);
      await action(container).ping(_node, _peer);
      when(
        () => core.pingTailscale(any(), any()),
      ).thenThrow(CoreMethodException(code: code, message: 'refused'));

      await action(container).ping(_node, _peer);

      final ping = pingOf(container, _node)!;
      expect(ping.measuring, isFalse);
      expect(ping.result, good);
    });
  }

  test('a network change through the route tracker clears', () async {
    final container = build();
    when(() => core.pingTailscale(any(), any())).thenAnswer((_) async => good);
    await action(container).ping(_node, _peer);
    expect(pingOf(container, _node), isNotNull);

    container.read(routeTrackerProvider.notifier).bumpHostEpoch();

    expect(pingOf(container, _node), isNull);
  });

  test('another account or a node no longer running clears', () async {
    final container = build();
    when(() => core.pingTailscale(any(), any())).thenAnswer((_) async => good);
    showStatus(container, statusOf('u1'));
    await action(container).ping(_node, _peer);

    showStatus(container, statusOf('u1').copyWith(peers: const [_peer]));
    expect(pingOf(container, _node), isNotNull, reason: 'same account');
    showStatus(container, statusOf('u2'));
    expect(pingOf(container, _node), isNull);

    showStatus(container, statusOf('u2'));
    await action(container).ping(_node, _peer);
    showStatus(
      container,
      statusOf('u2').copyWith(
        node: _node.copyWith(backendState: TailscaleBackendState.needsLogin),
      ),
    );
    expect(pingOf(container, _node), isNull);
  });

  test('polling shows no reading and one failure is not stale', () async {
    final container = build();
    final reply = Completer<TailscaleStatus>();
    when(() => core.getTailscaleStatus(any())).thenAnswer((_) => reply.future);
    TailscalePanelNode panel() =>
        container.read(tailscalePanelNodesProvider.notifier).of(_node.key);

    final read = action(container).readStatus(_node, silent: true);
    expect(panel().reading, isFalse);
    reply.completeError(
      const CoreMethodException(code: 'timeout', message: 'slow'),
    );
    await read;
    expect(panel().readFailed, isFalse);

    when(
      () => core.getTailscaleStatus(any()),
    ).thenThrow(const CoreMethodException(code: 'timeout', message: 'slow'));
    await action(container).readStatus(_node, silent: true);
    expect(panel().readFailed, isTrue, reason: 'two in a row');

    when(
      () => core.getTailscaleStatus(any()),
    ).thenAnswer((_) async => statusOf('u1'));
    await action(container).readStatus(_node, silent: true);
    expect(panel().readFailed, isFalse);
  });
}
