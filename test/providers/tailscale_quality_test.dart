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

  test('a suggestion the Core cannot give is null', () async {
    final container = build();
    when(() => core.suggestTailscaleExitNode(any())).thenThrow(
      const CoreMethodException(
        code: 'tailscale_not_running',
        message: 'stopped',
      ),
    );

    expect(await action(container).suggestExitNode(_node), isNull);

    when(() => core.suggestTailscaleExitNode(any())).thenAnswer(
      (_) async =>
          TailscaleExitSuggestion.fromJson(const {'outcome': 'not-ready'}),
    );
    final suggestion = await action(container).suggestExitNode(_node);
    expect(suggestion?.outcome, TailscaleSuggestionOutcome.notReady);
  });
}
