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

  test(
    'a new instance of the node keeps the results; clear drops them',
    () async {
      final container = build();
      when(() => core.pingTailscale(any(), any())).thenAnswer(
        (_) async =>
            const TailscalePingResult(outcome: TailscalePingOutcome.ok),
      );
      await action(container).ping(_node, _peer);

      expect(pingOf(container, _node.copyWith(generation: 4)), isNotNull);
      container.read(tailscalePingsProvider.notifier).clear();
      expect(pingOf(container, _node), isNull);
    },
  );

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

  test(
    'another device waits its turn, then runs; a tap takes it out',
    () async {
      final container = build();
      final replies = <String, Completer<TailscalePingResult>>{};
      when(() => core.pingTailscale(any(), any())).thenAnswer(
        (invocation) =>
            (replies[invocation.positionalArguments[1] as String] =
                    Completer<TailscalePingResult>())
                .future,
      );
      const third = TailscalePeer(id: 'p3', hostName: 'tv', online: true);
      TailscalePeerPing? of(String id) =>
          container.read(tailscalePingsProvider).of(_node, id);

      final first = action(container).ping(_node, _peer);
      await action(container).ping(_node, other);
      await action(container).ping(_node, third);
      verifyNever(() => core.pingTailscale(any(), 'p2'));
      expect(of('p2')?.queued, isTrue);
      expect(of('p3')?.queued, isTrue);
      expect(container.read(tailscalePingsProvider).queue, ['p2', 'p3']);

      await action(container).ping(_node, third);
      expect(of('p3'), const TailscalePeerPing(), reason: 'out of the queue');

      replies['p1']!.complete(good);
      await Future<void>.delayed(Duration.zero);
      expect(of('p1')?.result, good);
      expect(of('p2')?.measuring, isTrue);
      replies['p2']!.complete(good.copyWith(peerId: 'p2'));
      await first;
      expect(of('p2')?.result?.peerId, 'p2');
      verifyNever(() => core.pingTailscale(any(), 'p3'));
      expect(container.read(tailscalePingsProvider).busy, isFalse);
    },
  );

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

  test('a refresh, a new instance or a network change keeps it', () async {
    final container = build();
    when(() => core.pingTailscale(any(), any())).thenAnswer((_) async => good);
    showStatus(container, statusOf('u1').copyWith(peers: const [_peer]));
    await action(container).ping(_node, _peer);

    container.read(routeTrackerProvider.notifier).bumpHostEpoch();
    showStatus(container, statusOf('u1').copyWith(peers: const [_peer]));
    showStatus(
      container,
      statusOf(
        'u1',
        node: _node.copyWith(generation: 4),
      ).copyWith(peers: const [_peer]),
    );
    expect(pingOf(container, _node)?.result, good);
  });

  test('a device offline, gone or on another path drops its result', () async {
    final container = build();
    final direct = good.copyWith(path: TailscalePath.direct);
    when(
      () => core.pingTailscale(any(), any()),
    ).thenAnswer((_) async => direct);
    final peers = [_peer, other];
    showStatus(container, statusOf('u1').copyWith(peers: peers));
    await action(container).ping(_node, _peer);
    await action(container).ping(_node, other);
    TailscalePeerPing? of(String id) =>
        container.read(tailscalePingsProvider).of(_node, id);

    showStatus(
      container,
      statusOf('u1').copyWith(
        peers: [
          _peer.copyWith(path: TailscalePath.direct),
          other,
        ],
      ),
    );
    expect(of('p1')?.result, direct, reason: 'the same path');
    expect(of('p2')?.result, direct, reason: 'no path reported');

    showStatus(
      container,
      statusOf('u1').copyWith(
        peers: [
          _peer.copyWith(path: TailscalePath.relay),
          other.copyWith(online: false),
        ],
      ),
    );
    expect(of('p1'), isNull);
    expect(of('p2'), isNull);

    await action(container).ping(_node, _peer);
    showStatus(container, statusOf('u1').copyWith(peers: [other]));
    expect(of('p1'), isNull, reason: 'gone from the network');
  });

  test('a node moved to a new instance is tested on that one', () async {
    final container = build();
    final fresh = _node.copyWith(generation: 4);
    when(() => core.getTailscaleNodes()).thenAnswer((_) async => [_node]);
    container.listen(tailscaleNodesProvider, (_, _) {});
    await container.read(tailscaleNodesProvider.future);
    when(() => core.getTailscaleNodes()).thenAnswer((_) async => [fresh]);
    when(() => core.pingTailscale(any(), any())).thenAnswer((invocation) async {
      final ref = invocation.positionalArguments[0] as TailscaleNodeRef;
      if (ref.generation != 4) {
        throw const CoreMethodException(
          code: 'tailscale_stale_generation',
          message: 'stale',
        );
      }
      return good;
    });

    await action(container).ping(_node, _peer);

    expect(pingOf(container, _node)?.result, good);
    verify(() => core.pingTailscale(any(), 'p1')).called(2);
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
