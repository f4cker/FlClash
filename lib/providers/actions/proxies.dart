part of '../action.dart';

class _DelayTestTarget {
  const _DelayTestTarget({
    required this.proxyName,
    required this.testUrl,
    required this.key,
  });

  final String proxyName;
  final String testUrl;
  final String key;
}

typedef _DelayTestBatch = ({List<Proxy> proxies, String? testUrl});

class _DelayTestJob {
  _DelayTestJob(Iterable<String> keys, this.timeout) : held = keys.toSet();

  final Set<String> held;
  final Duration timeout;
  final Set<String> startedOnDispatch = {};
  bool cancelled = false;
}

class _TrayProxySwitch {
  _TrayProxySwitch(this.confirmedName, this.proxyName, this.generation);

  final String? confirmedName;
  final String proxyName;
  final int generation;
  bool uncertain = false;
}

@Riverpod(keepAlive: true)
class ProxiesAction extends _$ProxiesAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  final TaskPool _delayTestPool = TaskPool(maxConcurrentDelayTests);

  final List<_DelayTestJob> _delayTestJobs = [];

  final List<Delay> _bufferedDelays = [];

  final List<String> _bufferedStarts = [];

  final List<String> _bufferedFinishes = [];

  Timer? _delayFlushTimer;

  final Map<String, String> _pendingSelectedRollback = {};

  int _groupsReadRevision = 0;

  ({int revision, List<Group> groups})? _lastSuccessfulGroupsRead;

  int _trayGeneration = 0;

  final Map<String, _TrayProxySwitch> _traySwitches = {};

  @override
  void build() {
    ref.onDispose(() {
      _delayFlushTimer?.cancel();
      _invalidateTrayOperations();
    });
    ref.listen(currentProfileIdProvider, (_, _) {
      _invalidateTrayOperations();
    });
    ref.listen(coreHandlerProvider, (_, _) => _invalidateTrayOperations());
    ref.listen(runTimeProvider, (previous, next) {
      if ((previous == null) != (next == null)) _invalidateTrayOperations();
    });
    ref.listen(groupsProvider, (_, groups) {
      if (ref.read(trayGroupsReadFailedProvider)) return;
      _reconcileFailedTrayStates(groups);
      for (final entry in _traySwitches.entries.toList()) {
        if (!_hasTrayTarget(
          groups.getGroup(entry.key),
          entry.value.proxyName,
        )) {
          _removeTraySwitch(entry.key);
        }
      }
    });
    ref.listen(coreStatusProvider, (_, next) {
      _invalidateTrayOperations();
      if (next != CoreStatus.connected) {
        cancelDelayTests();
      }
    });
  }

  void _invalidateTrayOperations() {
    _trayGeneration++;
    _groupsReadRevision++;
    _lastSuccessfulGroupsRead = null;
    _traySwitches.clear();
  }

  void cancelDelayTests() {
    for (final job in _delayTestJobs) {
      job.cancelled = true;
      job.held.clear();
    }
    _delayFlushTimer?.cancel();
    _delayFlushTimer = null;
    _bufferedDelays.clear();
    _bufferedStarts.clear();
    _bufferedFinishes.clear();
    ref.read(pendingDelayTestsProvider.notifier).clear();
  }

  void _scheduleDelayFlush() {
    _delayFlushTimer ??= Timer(renderThrottleDuration, _flushDelayResults);
  }

  void _flushDelayResults() {
    _delayFlushTimer?.cancel();
    _delayFlushTimer = null;
    if (_bufferedDelays.isNotEmpty) {
      final delays = List.of(_bufferedDelays);
      _bufferedDelays.clear();
      ref.read(delayDataSourceProvider.notifier).setDelays(delays);
    }
    if (_bufferedStarts.isNotEmpty || _bufferedFinishes.isNotEmpty) {
      final started = List.of(_bufferedStarts);
      final finished = List.of(_bufferedFinishes);
      _bufferedStarts.clear();
      _bufferedFinishes.clear();
      ref
          .read(pendingDelayTestsProvider.notifier)
          .apply(started: started, finished: finished);
    }
  }

  void updateGroupsDebounce([Duration? duration]) {
    debouncer.call(FunctionTag.updateGroups, updateGroups, duration: duration);
  }

  void changeProxyDebounce(String groupName, String proxyName) {
    _pendingSelectedRollback.putIfAbsent(
      groupName,
      () => _currentSelectedName(groupName),
    );
    ref
        .read(profilesActionProvider.notifier)
        .updateCurrentSelectedMap(groupName, proxyName);
    _keepTailscaleExitChoice(groupName, proxyName);
    debouncer.call((FunctionTag.changeProxy, groupName), (
      String groupName,
      String proxyName,
    ) async {
      await changeProxy(groupName: groupName, proxyName: proxyName);
      updateGroupsDebounce();
    }, args: [groupName, proxyName]);
  }

  /// The exit group's choice is kept by account, as its node names change.
  void _keepTailscaleExitChoice(String groupName, String proxyName) {
    final report = ref.read(tailscaleExitRuntimeProvider).value;
    if (report == null || !report.offered || report.group != groupName) {
      return;
    }
    final account = report.memberNamed(proxyName);
    if (account != null) {
      ref
          .read(profilesActionProvider.notifier)
          .updateCurrentSelectedMap(tailscaleExitSelectionKey, account.id);
    }
  }

  String _currentSelectedName(String groupName) {
    return ref.read(currentProfileProvider)?.selectedMap[groupName] ?? '';
  }

  Future<void> updateGroups() async {
    await _updateGroups();
  }

  Future<List<Group>?> _updateGroups() async {
    final generation = _trayGeneration;
    final core = _core;
    var readFailed = false;
    final revision = ++_groupsReadRevision;
    final profile = ref.read(currentProfileProvider);
    var snapshot = 0;
    try {
      final groups = await retry<List<Group>>(
        task: () async {
          final sortType = ref.read(
            proxiesStyleSettingProvider.select((state) => state.sortType),
          );
          final delayMap = ref.read(delayDataSourceProvider);
          final testUrl = ref.read(
            patchClashConfigProvider.select((state) => state.testUrl),
          );
          final selectedMap = ref.read(
            currentProfileProvider.select((state) => state?.selectedMap ?? {}),
          );
          try {
            final groups = await core.getProxiesGroups(
              onSnapshot: (value) => snapshot = value,
              selectedMap: selectedMap,
              sortType: sortType,
              delayMap: delayMap,
              defaultTestUrl: testUrl,
            );
            readFailed = false;
            return groups;
          } catch (e) {
            readFailed = true;
            commonPrint.log(
              'updateGroups error: $e',
              logLevel: coreFailureLogLevel(e),
            );
            return [];
          }
        },
        retryIf: (res) => res.isEmpty,
      );
      if (!ref.mounted ||
          generation != _trayGeneration ||
          revision != _groupsReadRevision ||
          ref.read(currentProfileProvider)?.id != profile?.id) {
        return null;
      }
      ref.read(trayGroupsReadFailedProvider.notifier).set(readFailed);
      if (profile != null && groups.isNotEmpty) {
        await _reconcileExitSelections(profile, groups, revision, snapshot);
      }
      if (ref.mounted &&
          generation == _trayGeneration &&
          revision == _groupsReadRevision &&
          ref.read(currentProfileProvider)?.id == profile?.id) {
        ref.read(groupsProvider.notifier).value = groups;
        if (!readFailed) {
          _lastSuccessfulGroupsRead = (revision: revision, groups: groups);
          _resolveUncertainTraySwitches(groups);
          return groups;
        }
      }
    } catch (e) {
      commonPrint.log(
        'updateGroups failed: $e',
        logLevel: coreFailureLogLevel(e),
      );
    }
    return null;
  }

  Future<void> _reconcileExitSelections(
    Profile sent,
    List<Group> groups,
    int revision,
    int snapshot,
  ) async {
    final alias = RegExp(r'^Tailscale (?:出口|exit)(?: \(Flash(?: \d+)?\))?$');
    if (!sent.selectedMap.containsKey(tailscaleExitSelectionKey) &&
        !sent.selectedMap.entries.any(
          (entry) => alias.hasMatch(entry.key) || alias.hasMatch(entry.value),
        )) {
      return;
    }
    final TailscaleExitReport report;
    try {
      report = await _core.getTailscaleExit(sent.id);
    } catch (_) {
      return;
    }
    if (!ref.mounted ||
        revision != _groupsReadRevision ||
        ref.read(currentProfileProvider)?.id != sent.id ||
        report.profileId != sent.id ||
        snapshot == 0 ||
        report.revision != snapshot ||
        !{
          TailscaleRuntimeState.confirmed,
          TailscaleRuntimeState.none,
        }.contains(report.state)) {
      return;
    }
    final profile = ref.read(profilesProvider).getProfile(sent.id);
    if (profile == null) {
      return;
    }
    final names = {
      for (final group in groups) ...[
        group.name,
        for (final proxy in group.all) proxy.name,
      ],
    };
    final selected = {...profile.selectedMap};
    for (final MapEntry(key: group, value: choice)
        in sent.selectedMap.entries) {
      if (selected[group] != choice) {
        continue;
      }
      String? replacement = choice;
      if (group == tailscaleExitSelectionKey) {
        if (report.accountOf(choice) == null) {
          replacement = report.selected.isEmpty ? null : report.selected;
        }
      } else if (alias.hasMatch(group) && !names.contains(group)) {
        replacement = null;
      } else if (alias.hasMatch(choice) && !names.contains(choice)) {
        final parent = groups.getGroup(group);
        replacement =
            report.offered &&
                (parent?.all.any((proxy) => proxy.name == report.group) ??
                    false)
            ? report.group
            : parent == null ||
                  parent.realNow.isEmpty ||
                  parent.realNow == 'COMPATIBLE'
            ? null
            : parent.realNow;
      } else if (group == report.group && report.memberNamed(choice) == null) {
        replacement = report.accountOf(report.selected)?.member;
      }
      if (replacement == null) {
        selected.remove(group);
      } else {
        selected[group] = replacement;
      }
    }
    if (selected.length != profile.selectedMap.length ||
        selected.entries.any(
          (entry) => profile.selectedMap[entry.key] != entry.value,
        )) {
      ref
          .read(profilesProvider.notifier)
          .put(profile.copyWith(selectedMap: selected));
    }
  }

  void updateCurrentGroupName(String groupName) {
    final profile = ref.read(currentProfileProvider);
    if (profile == null || profile.currentGroupName == groupName) return;
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(currentGroupName: groupName));
  }

  void updateCurrentUnfoldSet(Set<String> value) {
    final currentProfile = ref.read(currentProfileProvider);
    if (currentProfile == null) return;
    ref
        .read(profilesProvider.notifier)
        .put(currentProfile.copyWith(unfoldSet: value));
  }

  void setDelay(Delay delay) {
    _bufferedDelays.add(delay);
    _scheduleDelayFlush();
  }

  bool _isCurrentTraySwitch(String groupName, _TrayProxySwitch operation) =>
      ref.mounted &&
      operation.generation == _trayGeneration &&
      identical(_traySwitches[groupName], operation) &&
      ref.read(isStartProvider);

  bool _isTraySelectableGroup(Group? group) => const {
    GroupType.Selector,
    GroupType.URLTest,
    GroupType.Fallback,
    GroupType.Smart,
  }.contains(group?.type);

  bool _hasTrayTarget(Group? group, String proxyName) =>
      _isTraySelectableGroup(group) &&
      group!.all.any((proxy) => proxy.name == proxyName);

  void _removeTraySwitch(String groupName) {
    _traySwitches.remove(groupName);
    ref.read(trayGroupMenuStatesProvider.notifier).remove(groupName);
  }

  void _setTraySwitchFailure(
    String groupName,
    _TrayProxySwitch operation,
    TraySwitchFailure failure,
  ) {
    if (!_isCurrentTraySwitch(groupName, operation)) return;
    operation.uncertain = failure == TraySwitchFailure.unconfirmed;
    ref
        .read(trayGroupMenuStatesProvider.notifier)
        .set(
          groupName,
          TrayGroupMenuState(
            confirmedName: operation.confirmedName,
            pendingName: operation.uncertain ? operation.proxyName : null,
            switchFailure: failure,
          ),
        );
    if (!operation.uncertain) _traySwitches.remove(groupName);
  }

  void _saveTraySelection(String groupName, String proxyName) {
    ref
        .read(profilesActionProvider.notifier)
        .updateCurrentSelectedMap(groupName, proxyName);
    _keepTailscaleExitChoice(groupName, proxyName);
  }

  void _reconcileFailedTrayStates(List<Group> groups) {
    final states = ref.read(trayGroupMenuStatesProvider);
    final menu = ref.read(trayGroupMenuStatesProvider.notifier);
    for (final entry in states.entries) {
      if (entry.value.switchFailure != TraySwitchFailure.failed) continue;
      final group = groups.getGroup(entry.key);
      if (!_isTraySelectableGroup(group)) {
        menu.remove(entry.key);
      } else if (entry.value.confirmedName != group!.now) {
        menu.set(
          entry.key,
          TrayGroupMenuState(
            confirmedName: group.now,
            switchFailure: TraySwitchFailure.failed,
          ),
        );
      }
    }
  }

  void _resolveUncertainTraySwitches(List<Group> groups) {
    for (final entry in _traySwitches.entries.toList()) {
      if (!_isCurrentTraySwitch(entry.key, entry.value)) continue;
      final group = groups.getGroup(entry.key);
      if (!_hasTrayTarget(group, entry.value.proxyName)) {
        _removeTraySwitch(entry.key);
      } else if (entry.value.uncertain &&
          group!.realNow.isNotEmpty &&
          group.all.any((proxy) => proxy.name == group.realNow)) {
        _saveTraySelection(entry.key, group.realNow);
        _removeTraySwitch(entry.key);
      }
    }
  }

  Future<void> changeProxyForTray({
    required String groupName,
    required String proxyName,
  }) async {
    if (!ref.mounted ||
        _traySwitches.containsKey(groupName) ||
        ref.read(trayGroupsReadFailedProvider) ||
        ref.read(currentProfileProvider) == null) {
      return;
    }
    final group = ref.read(groupsProvider).getGroup(groupName);
    if (!_hasTrayTarget(group, proxyName)) return;
    if (!ref.read(isStartProvider)) {
      _saveTraySelection(groupName, proxyName);
      ref.read(trayGroupMenuStatesProvider.notifier).remove(groupName);
      return;
    }
    if (ref.read(coreStatusProvider) != CoreStatus.connected ||
        group!.now == proxyName) {
      return;
    }
    final operation = _TrayProxySwitch(group.now, proxyName, _trayGeneration);
    final core = _core;
    _traySwitches[groupName] = operation;
    ref
        .read(trayGroupMenuStatesProvider.notifier)
        .set(
          groupName,
          TrayGroupMenuState(confirmedName: group.now, pendingName: proxyName),
        );
    try {
      final result = await _changeProxyOnCore(core, groupName, proxyName);
      if (!_isCurrentTraySwitch(groupName, operation)) return;
      if (!_hasTrayTarget(
        ref.read(groupsProvider).getGroup(groupName),
        proxyName,
      )) {
        _removeTraySwitch(groupName);
        return;
      }
      if (result.changed) {
        await _resetProxyConnections(core, groupName, proxyName);
      }
      if (!_isCurrentTraySwitch(groupName, operation)) return;
      final confirmationRevision = _groupsReadRevision + 1;
      final groups = await _updateGroups();
      if (!_isCurrentTraySwitch(groupName, operation)) return;
      if (groups == null) {
        _setTraySwitchFailure(
          groupName,
          operation,
          TraySwitchFailure.unconfirmed,
        );
        final latest = _lastSuccessfulGroupsRead;
        if (latest != null &&
            latest.revision == _groupsReadRevision &&
            latest.revision > confirmationRevision) {
          _resolveUncertainTraySwitches(latest.groups);
        }
        return;
      }
      final confirmed = groups.getGroup(groupName);
      if (!_hasTrayTarget(confirmed, proxyName)) {
        _removeTraySwitch(groupName);
      } else if (confirmed!.now == proxyName) {
        _saveTraySelection(groupName, proxyName);
        _removeTraySwitch(groupName);
      } else {
        _setTraySwitchFailure(
          groupName,
          operation,
          TraySwitchFailure.unconfirmed,
        );
      }
    } catch (error) {
      commonPrint.log(
        'changeProxyForTray($groupName -> $proxyName) failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
      if (!_isCurrentTraySwitch(groupName, operation)) return;
      if (!_hasTrayTarget(
        ref.read(groupsProvider).getGroup(groupName),
        proxyName,
      )) {
        _removeTraySwitch(groupName);
        return;
      }
      _setTraySwitchFailure(
        groupName,
        operation,
        isUnansweredCoreError(error)
            ? TraySwitchFailure.unconfirmed
            : TraySwitchFailure.failed,
      );
    }
  }

  Future<ChangeProxyResult> _changeProxyOnCore(
    CoreController core,
    String groupName,
    String proxyName,
  ) async {
    final result = await core.changeProxy(
      ChangeProxyParams(groupName: groupName, proxyName: proxyName),
    );
    if (result.message.isNotEmpty) throw MessageException(result.message);
    return result;
  }

  Future<void> changeProxy({
    required String groupName,
    required String proxyName,
  }) async {
    final profilesAction = ref.read(profilesActionProvider.notifier);
    final rollbackName =
        _pendingSelectedRollback.remove(groupName) ??
        _currentSelectedName(groupName);
    profilesAction.updateCurrentSelectedMap(groupName, proxyName);
    final ChangeProxyResult result;
    try {
      result = await _changeProxyOnCore(_core, groupName, proxyName);
    } catch (error) {
      commonPrint.log(
        'changeProxy($groupName -> $proxyName) failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
      profilesAction.updateCurrentSelectedMap(groupName, rollbackName);
      dialogs.showBanner(
        currentAppLocalizations.changeProxyFailedTip,
        level: BannerLevel.error,
      );
      return;
    }
    if (result.changed) {
      await _resetProxyConnections(_core, groupName, proxyName);
    }
  }

  Future<void> _resetProxyConnections(
    CoreController core,
    String groupName,
    String proxyName,
  ) async {
    try {
      if (ref.read(appSettingProvider).closeConnections) {
        await core.closeConnections();
      } else {
        await core.resetConnections();
      }
    } catch (error) {
      commonPrint.log(
        'changeProxy($groupName -> $proxyName) connection reset failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
    // After the reset, which closes the probes out through the tunnel too.
    ref.read(routeTrackerProvider.notifier).markPicked();
  }

  Future<void> updateProvider(
    ExternalProvider provider, {
    bool showLoading = false,
  }) async {
    final operation = showLoading
        ? ref
              .read(updatingKeysProvider.notifier)
              .start(provider.updatingKey, scope: UpdatingScope.core)
        : null;
    try {
      final clashProvidersAction = ref.read(
        clashProvidersActionProvider.notifier,
      );
      final ruleSet = await clashProvidersAction.remoteProviderOf(provider);
      if (ruleSet != null && !await clashProvidersAction.syncRemote(ruleSet)) {
        return;
      }
      await _core.updateExternalProvider(provider.name);
      ref
          .read(providersProvider.notifier)
          .setProvider(await _core.getExternalProvider(provider.name));
    } finally {
      if (operation != null) {
        ref
            .read(updatingKeysProvider.notifier)
            .stop(provider.updatingKey, operation);
      }
    }
  }

  Future<void> sideLoadExternalProvider(
    ExternalProvider provider,
    String data, {
    bool showLoading = false,
  }) async {
    final operation = showLoading
        ? ref
              .read(updatingKeysProvider.notifier)
              .start(provider.updatingKey, scope: UpdatingScope.core)
        : null;
    try {
      await _core.sideLoadExternalProvider(
        providerName: provider.name,
        data: data,
      );
      ref
          .read(providersProvider.notifier)
          .setProvider(await _core.getExternalProvider(provider.name));
    } finally {
      if (operation != null) {
        ref
            .read(updatingKeysProvider.notifier)
            .stop(provider.updatingKey, operation);
      }
    }
  }

  Future<void> addToLocalProxies(String proxyName) async {
    final appLocalizations = currentAppLocalizations;
    final definition = await _core.getProxyDefinition(proxyName);
    if (definition == null) {
      throw MessageException(
        appLocalizations.customIssueMissingProxies(proxyName),
      );
    }
    final (proxies, groupNames) = await (
      database.customProxiesDao.query().get(),
      database.proxyGroupsDao.names().get(),
    ).wait;
    final (:name, :added) = importProxy(
      definition,
      existing: [for (final proxy in proxies) proxy.definition],
      groupNames: groupNames.toSet(),
    );
    if (added == null) {
      dialogs.showBanner(appLocalizations.alreadyInLocalProxies(name));
      return;
    }
    final order = indexing.generateKeyBetween(
      proxies.map((proxy) => proxy.order).nonNulls.lastOrNull,
      null,
    );
    await database.customProxies.put(
      CustomProxy.fromDefinition(added).copyWith(order: order).toCompanion(),
    );
    dialogs.showBanner(appLocalizations.addedToLocalProxies(name));
  }

  Future<void> proxyDelayTest(Proxy proxy, [String? testUrl]) {
    return _runDelayTests([
      (proxies: [proxy], testUrl: testUrl),
    ]);
  }

  Future<void> delayTest(List<Proxy> proxies, [String? testUrl]) async {
    await _runDelayTests([(proxies: proxies, testUrl: testUrl)]);
    ref.read(sortNumProvider.notifier).add();
  }

  Future<void> delayTestGroups(List<Group> groups) async {
    await _runDelayTests([
      for (final group in groups) (proxies: group.all, testUrl: group.testUrl),
    ]);
    ref.read(sortNumProvider.notifier).add();
  }

  Future<void> delayTestPageGroup(
    String groupName, {
    bool matchSearch = true,
  }) async {
    final group = ref.read(groupsProvider).getGroup(groupName);
    if (group == null) {
      return;
    }
    final testing = ref.read(delayTestingGroupsProvider.notifier);
    if (!testing.start(groupName)) {
      return;
    }
    try {
      final query = SearchQuery(
        matchSearch ? ref.read(queryProvider(QueryTag.proxies)) : '',
      );
      await delayTest(
        group.all.whereMatches(query, (proxy) => proxy.searchFields).toList(),
        group.testUrl,
      );
    } finally {
      testing.stop(groupName);
    }
  }

  List<_DelayTestTarget> _resolveDelayTestTargets(
    List<_DelayTestBatch> batches,
  ) {
    final groups = ref.read(groupsProvider);
    final selectedMap = ref.read(
      currentProfileProvider.select((state) => state?.selectedMap ?? {}),
    );
    final seen = <String>{};
    final targets = <_DelayTestTarget>[];
    for (final batch in batches) {
      final fallbackTestUrl = ref.read(realTestUrlProvider(batch.testUrl));
      for (final proxy in batch.proxies) {
        final state = computeRealSelectedProxyState(
          proxy.name,
          groups: groups,
          selectedMap: selectedMap,
        );
        if (state.proxyName.isEmpty) {
          continue;
        }
        final currentTestUrl = state.testUrl.takeFirstValid([fallbackTestUrl]);
        final key = delayTestKey(currentTestUrl, state.proxyName);
        if (!seen.add(key)) {
          continue;
        }
        targets.add(
          _DelayTestTarget(
            proxyName: state.proxyName,
            testUrl: currentTestUrl,
            key: key,
          ),
        );
      }
    }
    return targets;
  }

  Future<void> _runDelayTests(List<_DelayTestBatch> batches) async {
    final targets = _resolveDelayTestTargets(batches);
    if (targets.isEmpty) {
      return;
    }
    final pending = ref.read(pendingDelayTestsProvider.notifier);
    final job = _DelayTestJob(
      targets.map((target) => target.key),
      Duration(milliseconds: ref.read(appSettingProvider).delayTestTimeout),
    );
    _delayTestJobs.add(job);
    // TaskPool.run starts a task synchronously while it has an idle slot.
    job.startedOnDispatch.addAll(
      targets.take(_delayTestPool.idleSlots).map((target) => target.key),
    );
    pending.apply(acquired: job.held, started: job.startedOnDispatch);
    try {
      await Future.wait(
        targets.map(
          (target) => _delayTestPool.run(() => _runDelayTest(job, target)),
        ),
      );
    } finally {
      _delayTestJobs.remove(job);
      _flushDelayResults();
      final abandoned = job.held.toList();
      job.held.clear();
      pending.apply(
        finished: abandoned.where(job.startedOnDispatch.contains),
        released: abandoned.where(
          (key) => !job.startedOnDispatch.contains(key),
        ),
      );
    }
  }

  Future<void> _runDelayTest(_DelayTestJob job, _DelayTestTarget target) async {
    if (job.cancelled) {
      return;
    }
    if (!job.startedOnDispatch.contains(target.key)) {
      _bufferedStarts.add(target.key);
      _scheduleDelayFlush();
    }
    try {
      final delay = await _core.testDelay(
        TestDelayParams(
          proxyName: target.proxyName,
          testUrl: target.testUrl,
          timeout: job.timeout.inMilliseconds,
        ),
      );
      if (!job.cancelled) {
        setDelay(delay);
      }
    } catch (error) {
      if (error is CoreMethodException && error.isCoreUnavailable) {
        job.cancelled = true;
      }
      commonPrint.log(
        'Delay test failed for ${target.proxyName}: $error',
        logLevel: coreFailureLogLevel(error),
      );
    } finally {
      if (job.held.remove(target.key)) {
        _bufferedFinishes.add(target.key);
        _scheduleDelayFlush();
      }
    }
  }
}
