import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:riverpod/riverpod.dart';

import 'action.dart';
import 'app.dart';
import 'config.dart';
import 'state.dart';

const directProxyName = 'DIRECT';

/// mihomo's default health check interval.
const directProbeInterval = Duration(minutes: 5);

final directProbeProvider = NotifierProvider<DirectProbe, Set<String>>(
  DirectProbe.new,
);

/// DIRECT sits in no provider and no URL test group, so no health check ever
/// measures it. While a shown group picks it, this probes DIRECT itself:
/// once when the pick appears, then every [interval], one probe per test URL
/// however many groups pick it. The state is the test URLs watched.
class DirectProbe extends Notifier<Set<String>> {
  DirectProbe({
    this.interval = directProbeInterval,
    this.freshness = const Duration(seconds: 60),
    this.debounce = const Duration(milliseconds: 500),
  });

  final Duration interval;
  final Duration freshness;
  final Duration debounce;

  final _measuredAt = <String, DateTime>{};
  final _lastDelays = <String, int>{};
  final _due = <String>{};
  Timer? _debounceTimer;
  Timer? _periodicTimer;
  int _generation = 0;

  @override
  Set<String> build() {
    ref.onDispose(_stop);
    ref.listen(currentGroupsStateProvider, (_, _) => _refresh());
    ref.listen(groupsProvider, (_, _) => _refresh());
    ref.listen(selectedMapProvider, (_, _) => _refresh());
    ref.listen(
      patchClashConfigProvider.select((state) => state.testUrl),
      (_, _) => _refresh(),
    );
    ref.listen(settledConfigProfileProvider, (_, _) => _refresh());
    ref.listen(coreStatusProvider, (_, _) => _restart());
    ref.listen(currentProfileIdProvider, (_, _) => _restart());
    ref.listen(delayDataSourceProvider, (_, next) {
      // The map is a live view: the values seen last are kept apart.
      for (final MapEntry(key: url, value: delays) in next.entries) {
        final delay = delays[directProxyName];
        if (delay != null && delay != _lastDelays[url]) {
          _lastDelays[url] = delay;
          _measuredAt[url] = DateTime.now();
        }
      }
    });
    Future.microtask(_refresh);
    return const {};
  }

  /// A stopped Core or another profile ends the watch; the next settled
  /// config starts it again with one probe.
  void _restart() {
    _stop();
    if (ref.mounted) state = const {};
    _refresh();
  }

  void _stop() {
    _generation++;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _periodicTimer?.cancel();
    _periodicTimer = null;
    _due.clear();
  }

  bool _ready() {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) return false;
    final settled = ref.read(settledConfigProfileProvider);
    return settled != null &&
        !settled.failed &&
        settled.profileId == ref.read(currentProfileIdProvider);
  }

  Set<String> _directUrls() {
    final groups = ref.read(groupsProvider);
    final selectedMap = ref.read(selectedMapProvider);
    final defaultTestUrl = ref.read(patchClashConfigProvider).testUrl;
    final urls = <String>{};
    for (final shown in ref.read(currentGroupsStateProvider).value) {
      final group = groups.getGroup(shown.name);
      if (group == null) continue;
      final selected = group.getCurrentSelectedName(
        selectedMap[group.name] ?? '',
      );
      if (selected.isEmpty) continue;
      final target = computeRealSelectedProxyState(
        selected,
        groups: groups,
        selectedMap: selectedMap,
      );
      if (target.proxyName != directProxyName) continue;
      urls.add(
        target.testUrl.takeFirstValid([
          group.testUrl.takeFirstValid([defaultTestUrl]),
        ]),
      );
    }
    return urls;
  }

  void _refresh() {
    if (!ref.mounted) return;
    final urls = _ready() ? _directUrls() : const <String>{};
    if (urls.isEmpty) {
      if (state.isNotEmpty) {
        _stop();
        state = const {};
      }
      return;
    }
    final added = urls.difference(state);
    state = Set.unmodifiable(urls);
    _due.retainAll(urls);
    if (added.isNotEmpty) {
      _due.addAll(added);
      _debounceTimer?.cancel();
      _debounceTimer = Timer(debounce, _probeDue);
    }
    _periodicTimer ??= Timer.periodic(interval, (_) {
      _due.addAll(state);
      _probeDue();
    });
  }

  void _probeDue() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (!ref.mounted || !_ready()) return;
    final generation = _generation;
    final now = DateTime.now();
    final pending = ref.read(pendingDelayTestsProvider);
    final urls = _due.where(state.contains).toList();
    _due.clear();
    for (final url in urls) {
      final measuredAt = _measuredAt[url];
      if (measuredAt != null && now.difference(measuredAt) < freshness) {
        continue;
      }
      if (pending.containsKey(delayTestKey(url, directProxyName))) continue;
      if (generation != _generation) return;
      _measuredAt[url] = now;
      unawaited(
        ref
            .read(proxiesActionProvider.notifier)
            .proxyDelayTest(
              const Proxy(name: directProxyName, type: 'Direct'),
              url,
            )
            .catchError((Object error) {
              commonPrint.log('DIRECT probe failed: $error');
            }),
      );
    }
  }
}
