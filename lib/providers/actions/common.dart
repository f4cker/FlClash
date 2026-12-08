part of '../action.dart';

@Riverpod(keepAlive: true)
class CommonAction extends _$CommonAction {
  CoreController get _core => ref.read(coreHandlerProvider);
  bool _isUpdatingTraffic = false;
  CancelToken? _updateCancelToken;
  _MacStagedUpdate? _macStaged;
  MacUpdateManifest? _macActiveManifest;
  int _updateCheckRevision = 0;
  bool _isInstallingUpdate = false;
  bool _trayUpdateReserved = false;
  UpdateCheckScheduler? _updateChecks;
  ValueListenable<bool>? _windowShown;
  int _updateDialogs = 0;
  int _userUpdateChecks = 0;
  bool _offerWhenVisible = false;

  // Tags stand in for builds off macOS.
  final _offeredUpdates = <Object>{};

  @override
  void build() {
    ref.listen(appSettingProvider.select((s) => s.autoCheckUpdate), (
      previous,
      next,
    ) {
      if (next && previous == false) {
        _updateChecks?.requestCheck('setting enabled');
      }
    });
    ref.listen(appVisibleProvider, (_, _) => _offerDeferredUpdate());
    _updateChecks?.start(checkNow: false);
    _windowShown?.addListener(_offerDeferredUpdate);
    ref.onDispose(() {
      _updateChecks?.stop();
      _windowShown?.removeListener(_offerDeferredUpdate);
    });
    ref.listen(appSettingProvider.select((s) => s.receiveBetaUpdates), (
      previous,
      next,
    ) {
      if (!system.isMacOS || previous == next) return;
      ++_updateCheckRevision;
      ref.read(lastUpdateCheckStateProvider.notifier).value = null;
      if (!next) {
        if (ref.read(availableUpdateStateProvider)?.manifest?.channel ==
            ReleaseChannel.beta) {
          ref.read(availableUpdateStateProvider.notifier).value = null;
        }
        if ((_macActiveManifest ?? _macStaged?.manifest)?.channel ==
                ReleaseChannel.beta &&
            !ref.read(updateInstallCommittedProvider)) {
          _updateCancelToken?.cancel();
          _macStaged = null;
          ref.read(updateDownloadStateProvider.notifier).value = null;
          unawaited(macUpdater?.invalidate());
        }
      }
    });
  }

  bool get _allowBeta => ref.read(appSettingProvider).receiveBetaUpdates;

  bool _manifestAllowed(MacUpdateManifest manifest) {
    final identity = ref.read(installedMacReleaseProvider).value;
    final build =
        identity?.build ?? macBuildNumber(globalState.packageInfo.buildNumber);
    final version =
        identity?.version ??
        (build != null && build <= macLegacyBuildCeiling
            ? globalState.packageInfo.version
            : null);
    return build != null &&
        version != null &&
        macUpdateEligible(
          manifest,
          installedBuild: build,
          installedVersion: version,
          allowBeta: _allowBeta,
        );
  }

  void toggleRunning() => unawaited(_toggleRunning());

  Future<void> _toggleRunning() async {
    final running = !ref.read(isStartProvider);
    if (running && ref.read(coreStatusProvider) == CoreStatus.disconnected) {
      ref.read(setupActionProvider.notifier).resumeOnRestart();
      await globalState.safeRun(
        ref.read(coreActionProvider.notifier).restartCore,
      );
      return;
    }
    await globalState.safeRun(
      () => ref
          .read(setupActionProvider.notifier)
          .setRunning(running, initialize: running && !ref.read(initProvider)),
    );
  }

  Future<void> toggleRunningForTray() async {
    final pending = ref.read(trayCoreTogglePendingProvider.notifier);
    if (pending.value ||
        ref.read(coreStatusProvider) == CoreStatus.connecting) {
      return;
    }
    pending.value = true;
    try {
      final core = ref.read(coreActionProvider.notifier);
      await globalState.safeRun(() async {
        if (ref.read(coreStatusProvider) == CoreStatus.connected) {
          await core.stopCore();
        } else {
          ref.read(setupActionProvider.notifier).resumeOnRestart();
          await core.restartCore();
        }
      });
    } finally {
      pending.value = false;
    }
  }

  void updateSpeedStatistics() {
    ref
        .read(appSettingProvider.notifier)
        .update((state) => state.copyWith(showTrayTitle: !state.showTrayTitle));
  }

  void updateMonochromeTrayIcon() {
    ref
        .read(appSettingProvider.notifier)
        .update(
          (state) =>
              state.copyWith(monochromeTrayIcon: !state.monochromeTrayIcon),
        );
  }

  void updateMode() {
    ref.read(patchClashConfigProvider.notifier).update((state) {
      final index = Mode.values.indexWhere((item) => item == state.mode);
      if (index == -1) return state;
      final nextIndex = index + 1 > Mode.values.length - 1 ? 0 : index + 1;
      return state.copyWith(mode: Mode.values[nextIndex]);
    });
  }

  Future<void> updateTraffic() async {
    if (_isUpdatingTraffic) {
      return;
    }
    _isUpdatingTraffic = true;
    try {
      final onlyStatisticsProxy = ref.read(
        appSettingProvider.select((state) => state.onlyStatisticsProxy),
      );
      final [traffic, totalTraffic] = await Future.wait([
        _readTraffic(() => _core.getTraffic(onlyStatisticsProxy)),
        _readTraffic(() => _core.getTotalTraffic(onlyStatisticsProxy)),
      ]);
      if (traffic != null) {
        ref.read(trafficsProvider.notifier).addTraffic(traffic);
      }
      if (totalTraffic != null) {
        ref.read(totalTrafficProvider.notifier).value = totalTraffic;
      }
    } finally {
      _isUpdatingTraffic = false;
    }
  }

  Future<Traffic?> _readTraffic(Future<Traffic> Function() request) async {
    try {
      return await request();
    } catch (error) {
      commonPrint.log(
        'updateTraffic error: $error',
        logLevel: coreFailureLogLevel(error),
      );
      return null;
    }
  }

  bool get _userUpdateCheckPending =>
      _userUpdateChecks > 0 ||
      _trayUpdateReserved ||
      ref.read(updateInstallBusyProvider) ||
      ref.read(loadingProvider(LoadingTag.checkUpdate));

  /// A newer check would supersede the user's own and leave them no answer.
  Future<BackgroundCheckOutcome> autoCheckUpdate() async {
    if (!ref.read(appSettingProvider).autoCheckUpdate ||
        _userUpdateCheckPending) {
      return BackgroundCheckOutcome.skipped;
    }
    final result = await checkForAppUpdate(automatic: true);
    // Off macOS the request logs its own failure.
    if (result is UpdateCheckFailed && system.isMacOS) {
      commonPrint.log(
        'Automatic update check failed: ${compactError(result.error)}',
        logLevel: LogLevel.warning,
      );
    }
    await checkUpdateResultHandle(result);
    return switch (result) {
      UpdateCheckFailed() => BackgroundCheckOutcome.failed,
      UpdateCheckSuperseded() => BackgroundCheckOutcome.skipped,
      _ => BackgroundCheckOutcome.completed,
    };
  }

  /// A silent launch never shows [windowShown] yet the app counts as visible.
  void startUpdateChecks({
    ValueListenable<bool>? windowShown,
    DateTime Function()? now,
    PeriodicTimerFactory? periodicTimer,
    OneShotTimerFactory? oneShotTimer,
  }) {
    if (_updateChecks != null) return;
    _windowShown = windowShown?..addListener(_offerDeferredUpdate);
    _updateChecks = UpdateCheckScheduler(
      check: autoCheckUpdate,
      enabled: () => ref.read(appSettingProvider).autoCheckUpdate,
      now: now,
      periodicTimer: periodicTimer,
      oneShotTimer: oneShotTimer,
    )..start();
  }

  bool get _promptVisible =>
      ref.read(appVisibleProvider) && (_windowShown?.value ?? true);

  void _offerDeferredUpdate() {
    if (!_offerWhenVisible || !_promptVisible) return;
    _offerWhenVisible = false;
    final available = ref.read(availableUpdateStateProvider);
    if (available != null && ref.read(appSettingProvider).autoCheckUpdate) {
      unawaited(checkUpdateResultHandle(available));
    }
  }

  void requestUpdateCheck(String reason, {Duration delay = Duration.zero}) =>
      _updateChecks?.requestCheck(reason, delay: delay);

  static Object _updateKey(UpdateAvailable result) =>
      result.manifest?.build ?? result.release['tag_name'] as Object;

  bool _mayOfferAutomatically(UpdateAvailable result) =>
      _updateDialogs == 0 &&
      !_isInstallingUpdate &&
      !_trayUpdateReserved &&
      !ref.read(updateInstallBusyProvider) &&
      ref.read(updateDownloadStateProvider) is! UpdateDownloading &&
      !_offeredUpdates.contains(_updateKey(result));

  Future<T> _showUpdateDialog<T>(Future<T> Function() show) async {
    _updateDialogs++;
    try {
      return await show();
    } finally {
      _updateDialogs--;
    }
  }

  /// macOS reads the signed manifest and compares build numbers; elsewhere
  /// the latest GitHub release and its version are compared.
  Future<UpdateCheck> checkForAppUpdate({bool automatic = false}) async {
    if (automatic) return _checkForAppUpdate();
    _userUpdateChecks++;
    try {
      return await _checkForAppUpdate();
    } finally {
      _userUpdateChecks--;
    }
  }

  Future<UpdateCheck> _checkForAppUpdate() async {
    final revision = ++_updateCheckRevision;
    final allowBeta = _allowBeta;
    final identity = system.isMacOS
        ? await ref.read(installedMacReleaseProvider.future)
        : null;
    final installedBuild =
        identity?.build ?? macBuildNumber(globalState.packageInfo.buildNumber);
    final installedVersion =
        identity?.version ??
        (installedBuild != null && installedBuild <= macLegacyBuildCeiling
            ? globalState.packageInfo.version
            : null);
    var result = system.isMacOS
        ? await ref
              .read(appUpdateRequestProvider)
              .checkForMacUpdate(
                installedBuild: installedBuild,
                installedVersion: installedVersion,
                allowBeta: allowBeta,
                arch: macUpdateArch(Abi.current()),
              )
        : await request.checkForUpdate(
            version: globalState.packageInfo.version,
            assetSuffix: releaseAssetSuffix,
          );
    if (revision != _updateCheckRevision ||
        (system.isMacOS && allowBeta != _allowBeta)) {
      return const UpdateCheckSuperseded();
    }
    final previous = ref.read(availableUpdateStateProvider);
    final previousManifest = previous?.manifest;
    if (result is UpdateAvailable &&
        result.discoveryIncomplete &&
        previousManifest != null &&
        _manifestAllowed(previousManifest) &&
        previousManifest.build > (result.manifest?.build ?? 0)) {
      result = UpdateAvailable(
        previous!.release,
        manifest: previousManifest,
        discoveryIncomplete: true,
      );
    }
    if (revision == _updateCheckRevision) {
      ref.read(lastUpdateCheckStateProvider.notifier).value = result;
      if (result is! UpdateCheckFailed) {
        ref.read(availableUpdateStateProvider.notifier).value =
            result is UpdateAvailable ? result : null;
      }
    }
    return result;
  }

  static const _freshnessCap = Duration(seconds: 10);

  UpdateFlowState get _flow => ref.read(updateFlowStateProvider.notifier);

  /// The tray installs the build its row names straight away. A check runs
  /// beside the download; should it find a newer build before this one is
  /// prepared, the update moves to that build and says so.
  Future<void> updateFromTray(UpdateAvailable expected) async {
    final busy = ref.read(updateInstallBusyProvider.notifier);
    if (busy.value ||
        _isInstallingUpdate ||
        ref.read(updateDownloadStateProvider) is UpdateDownloading ||
        !identical(ref.read(availableUpdateStateProvider), expected)) {
      return;
    }
    _trayUpdateReserved = true;
    busy.value = true;
    final span = UpdateLogSpan('tray', fields: {'from': _currentVersionLabel});
    try {
      await discardUpdate();
      final freshness = _freshnessCheck();
      var manifest = expected.manifest;
      String? notice;
      for (var round = 0; round < 3; round++) {
        final arch = macUpdateArch(Abi.current()) ?? '';
        final asset = manifest?.assetFor(arch);
        if (manifest == null || asset == null || !_manifestAllowed(manifest)) {
          _reportUpdateFailure(
            currentAppLocalizations.updateNoReleaseFound,
            reason: UpdateFailureReason.unavailable,
            version: expected.versionLabel,
          );
          break;
        }
        final newer = await _downloadMacUpdate(
          manifest,
          asset,
          installWhenReady: true,
          freshness: freshness,
          notice: notice,
        );
        if (newer == null) break;
        unawaited(
          updateLog.write(
            'tray.switch',
            fields: {'from': manifest.fullVersion, 'to': newer.fullVersion},
          ),
        );
        notice = currentAppLocalizations.updateSwitchedToNewer(
          displayVersionLabel(newer.fullVersion),
        );
        manifest = newer;
      }
      span.end({'flow': ref.read(updateFlowStateProvider)?.runtimeType});
    } finally {
      _trayUpdateReserved = false;
      busy.value = _isInstallingUpdate;
    }
  }

  /// Settles within [_freshnessCap]; null when the check did not answer.
  Future<UpdateCheck?> _freshnessCheck() {
    final span = UpdateLogSpan('freshness');
    return checkForAppUpdate()
        .timeout(_freshnessCap)
        .then<UpdateCheck?>(
          (result) {
            span.end({
              'result': result.runtimeType,
              if (result case UpdateAvailable(:final manifest?))
                'found': manifest.fullVersion,
            });
            return result;
          },
          onError: (Object error) {
            span.fail(error);
            return null;
          },
        );
  }

  /// A newer build the check found to install instead of [current], or null
  /// to go on with [current]. Throws when [current] is no longer published.
  Future<MacUpdateManifest?> _freshVerdict(
    Future<UpdateCheck?> freshness,
    MacUpdateManifest current,
  ) async {
    switch (await freshness) {
      case UpdateAvailable(:final manifest?, :final discoveryIncomplete):
        if (listEquals(manifest.envelope, current.envelope)) return null;
        if (manifest.build < current.build) {
          if (discoveryIncomplete) return null;
          throw const _UpdateWithdrawn();
        }
        if (!_manifestAllowed(manifest) ||
            manifest.assetFor(macUpdateArch(Abi.current()) ?? '') == null) {
          return null;
        }
        return manifest;
      case UpdateUpToDate() || UpdateNoRelease():
        throw const _UpdateWithdrawn();
      case UpdateCheckFailed(error: final MacReleaseConflictException error):
        throw error;
      case _:
        return null;
    }
  }

  /// The tray's 取消更新: stops whichever step runs until the install is
  /// committed.
  Future<void> cancelUpdate() async {
    if (ref.read(updateInstallCommittedProvider)) return;
    unawaited(
      updateLog.write(
        'cancel',
        fields: {
          'step': switch (_flow.value) {
            UpdateFlowRunning(:final step) => step.name,
            _ => null,
          },
        },
      ),
    );
    _updateCancelToken?.cancel();
    await discardUpdate();
    if (_flow.value is UpdateFlowRunning) _flow.value = null;
  }

  /// The tray's 重试 after a failure: the build the tray holds, or a fresh
  /// check when it holds none.
  Future<void> retryUpdate() async {
    final failed = _flow.value;
    if (failed is! UpdateFlowFailed ||
        ref.read(updateInstallBusyProvider) ||
        _isInstallingUpdate) {
      return;
    }
    unawaited(updateLog.write('retry', fields: {'reason': failed.reason.name}));
    var available = ref.read(availableUpdateStateProvider);
    if (available?.manifest == null) {
      final checking = UpdateFlowRunning(failed.version, UpdateStep.checking);
      _flow.value = checking;
      final result = await checkForAppUpdate();
      if (!identical(_flow.value, checking)) return;
      available = ref.read(availableUpdateStateProvider);
      if (result is! UpdateAvailable ||
          available == null ||
          available.manifest == null) {
        _reportUpdateFailure(
          result is UpdateCheckFailed
              ? currentAppLocalizations.updateCheckFailed
              : currentAppLocalizations.updateNoReleaseFound,
          reason: result is UpdateCheckFailed
              ? UpdateFailureReason.network
              : UpdateFailureReason.unavailable,
          version: failed.version,
        );
        return;
      }
    }
    _flow.value = null;
    await updateFromTray(available!);
  }

  /// The tray's 打开下载页 after a failure.
  void openUpdateDownloadPage() {
    if (_flow.value is UpdateFlowFailed) _flow.value = null;
    _openReleasePage();
  }

  /// Never waits on the dialog, so nothing that holds the busy flag hangs on
  /// a window that may be hidden: the tray shows the failure, and a
  /// notification does when the window is not on screen.
  void _reportUpdateFailure(
    String message, {
    String? details,
    required UpdateFailureReason reason,
    String? version,
  }) {
    final failed = UpdateFlowFailed(
      version ??
          switch (_flow.value) {
            final UpdateFlow flow => flow.version,
            null => '',
          },
      reason,
      message: message,
      details: details,
    );
    _flow.value = failed;
    unawaited(
      updateLog.write(
        'failed',
        fields: {'reason': reason.name, 'version': failed.version},
      ),
    );
    if (!_promptVisible) {
      unawaited(
        const ScriptNotifier()
            .post(
              ScriptNotification(
                script: 'update',
                title: currentAppLocalizations.updateFailed,
                body: message,
              ),
            )
            .catchError((Object error) {
              commonPrint.log(
                'Update failure notification not posted: '
                '${compactError(error)}',
                logLevel: LogLevel.warning,
              );
            }),
      );
    }
    unawaited(
      _showUpdateFailure(message, details: details).whenComplete(() {
        if (identical(_flow.value, failed)) _flow.value = null;
      }),
    );
  }

  static UpdateFailureReason _failureReason(Object error) => switch (error) {
    ReleaseNotVerifiedException() ||
    MacReleaseConflictException() ||
    _MacUpdateFailure() => UpdateFailureReason.verification,
    _UpdateWithdrawn() => UpdateFailureReason.withdrawn,
    DioException() ||
    SocketException() ||
    TimeoutException() ||
    HttpException() => UpdateFailureReason.network,
    _ => UpdateFailureReason.other,
  };

  String get _currentVersionLabel => appVersionLabel(
    ref.read(installedMacReleaseProvider).value?.version ??
        globalState.packageInfo.version,
    globalState.packageInfo.buildNumber,
  );

  TextSpan _updateVersions(String available, {bool beta = false}) {
    final l10n = currentAppLocalizations;
    String summary(String current, String available) =>
        l10n.updateVersionSummary(
          current,
          beta ? '$available · ${l10n.releaseBeta}' : available,
        );
    final context = globalState.navigatorKey.currentContext;
    final InlineSpan versions = context == null
        ? TextSpan(
            text: summary(
              displayVersionLabel(_currentVersionLabel),
              displayVersionLabel(available),
            ),
          )
        : versionMessageSpan(
            (slots) => summary(slots[0], slots[1]),
            [_currentVersionLabel, available],
            buildStyle: AppTextStyle.caption1
                .of(context)
                .copyWith(color: _dialogMessageColor(context.colorScheme)),
          );
    return TextSpan(
      children: [
        versions,
        const TextSpan(text: '\n\n'),
      ],
    );
  }

  // The message colour prism_ui's Dialog sets on its body text.
  static Color _dialogMessageColor(ColorScheme colorScheme) => colorScheme
      .onSurfaceVariant
      .withValues(alpha: colorScheme.brightness == Brightness.dark ? 1 : 0.85);

  TextSpan _releaseSpan(BuildContext context, String tagName, String? body) {
    return TextSpan(
      text: '$tagName \n',
      style: AppTextStyle.title2.of(context),
      children: releaseNotesSpans(context, body),
    );
  }

  /// Only a manual check reports that it found nothing to install.
  Future<void> checkUpdateResultHandle(
    UpdateCheck result, {
    bool isUser = false,
  }) async {
    if (result is UpdateCheckSuperseded) return;
    if (!isUser && result is UpdateAvailable) {
      if (!ref.read(appSettingProvider).autoCheckUpdate ||
          !_mayOfferAutomatically(result)) {
        return;
      }
      if (!_promptVisible) {
        _offerWhenVisible = true;
        return;
      }
    }
    if (result case UpdateAvailable(:final MacUpdateManifest manifest)) {
      if (!_manifestAllowed(manifest)) return;
      await _offerMacUpdate(manifest, isUser: isUser);
    } else if (result case UpdateAvailable(release: final data)) {
      final context = globalState.navigatorKey.currentContext!;
      final tag = data['tag_name'] as String;
      final asset = selfUpdateAsset;
      _offeredUpdates.add(tag);
      final res = await _showUpdateDialog(
        () => dialogs.showMessage(
          title: currentAppLocalizations.discoverNewVersion,
          message: TextSpan(
            children: [
              _updateVersions(result.versionLabel),
              _releaseSpan(context, tag, data['body'] as String?),
            ],
          ),
          confirmText: asset == null
              ? currentAppLocalizations.goDownload
              : currentAppLocalizations.update,
          cancelText: isUser ? null : currentAppLocalizations.noLongerRemind,
        ),
      );
      if (res == true) {
        if (asset == null) {
          _openReleasePage();
        } else {
          unawaited(_downloadUpdate(tag, updateAssetName(tag, asset)));
        }
      } else if (!isUser && res == false) {
        ref
            .read(appSettingProvider.notifier)
            .update((state) => state.copyWith(autoCheckUpdate: false));
      }
    } else if (isUser) {
      final message = switch (result) {
        UpdateNoRelease() => currentAppLocalizations.updateNoReleaseFound,
        UpdateCheckFailed(
          error: MacUpdateManifestException(
            reason: MacUpdateRejection.notConfigured,
          ),
        ) =>
          currentAppLocalizations.macUpdateNotConfigured,
        UpdateCheckFailed() => currentAppLocalizations.updateCheckFailed,
        UpdateUpToDate()
            when system.isMacOS &&
                !_allowBeta &&
                ref.read(installedMacReleaseProvider).value?.channel ==
                    ReleaseChannel.beta =>
          currentAppLocalizations.updateNoNewerStable,
        UpdateCheckSuperseded() ||
        UpdateUpToDate() ||
        UpdateAvailable() => currentAppLocalizations.checkUpdateError,
      };
      unawaited(
        dialogs.showAlert(
          title: currentAppLocalizations.checkUpdate,
          message: TextSpan(text: message),
        ),
      );
    }
  }

  void _openReleasePage() {
    unawaited(
      launchUrl(
        Uri.parse(
          system.isMacOS
              ? macUpdateReleasesPage
              : 'https://github.com/$updateRepository/releases/latest',
        ),
      ),
    );
  }

  String _macVersionLabel(MacUpdateManifest manifest) =>
      '${displayVersionLabel(manifest.fullVersion)}${manifest.channel == ReleaseChannel.beta ? ' · ${currentAppLocalizations.releaseBeta}' : ''}';

  TextSpan _macUpdateVersions(MacUpdateManifest manifest) => _updateVersions(
    manifest.fullVersion,
    beta: manifest.channel == ReleaseChannel.beta,
  );

  Future<void> _offerMacUpdate(
    MacUpdateManifest manifest, {
    required bool isUser,
  }) async {
    if (!_manifestAllowed(manifest)) return;
    final context = globalState.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final asset = manifest.assetFor(macUpdateArch(Abi.current()) ?? '')!;
    _offeredUpdates.add(manifest.build);
    final res = await _showUpdateDialog(
      () => dialogs.showMessage(
        title: currentAppLocalizations.discoverNewVersion,
        message: TextSpan(
          children: [
            _macUpdateVersions(manifest),
            _releaseSpan(context, manifest.tag, manifest.notes),
            TextSpan(
              text:
                  '\n${currentAppLocalizations.macUpdateSize(asset.size.traffic.show)}',
              style: AppTextStyle.subheadline.of(context),
            ),
          ],
        ),
        confirmText: currentAppLocalizations.macUpdateDownloadAndInstall,
        cancelText: isUser ? null : currentAppLocalizations.noLongerRemind,
      ),
    );
    if (res == true) {
      unawaited(_downloadMacUpdate(manifest, asset));
    } else if (!isUser && res == false) {
      ref
          .read(appSettingProvider.notifier)
          .update((state) => state.copyWith(autoCheckUpdate: false));
    }
  }

  /// Returns the newer build [freshness] turned up before this one was
  /// prepared, for the caller to start over with; null otherwise.
  Future<MacUpdateManifest?> _downloadMacUpdate(
    MacUpdateManifest manifest,
    MacUpdateAsset asset, {
    bool installWhenReady = false,
    Future<UpdateCheck?>? freshness,
    String? notice,
  }) async {
    final updater = macUpdater;
    final download = ref.read(updateDownloadStateProvider.notifier);
    if (updater == null ||
        download.value != null ||
        _updateCancelToken != null ||
        !_manifestAllowed(manifest)) {
      return null;
    }
    _macActiveManifest = manifest;
    final cancelToken = CancelToken();
    _updateCancelToken = cancelToken;
    _macStaged = null;
    final tag = manifest.tag;
    final version = manifest.fullVersion;
    var running = UpdateFlowRunning(
      version,
      freshness == null ? UpdateStep.downloading : UpdateStep.checking,
      total: asset.size,
      notice: notice,
    );
    void show(UpdateStep step, {int? received, int? bytesPerSecond}) {
      if (cancelToken.isCancelled) return;
      running = running.copyWith(
        step: step,
        received: received,
        bytesPerSecond: bytesPerSecond,
      );
      _flow.value = running;
    }

    _flow.value = running;
    download.value = UpdateDownloading(tag, total: asset.size);
    dialogs.showBanner(currentAppLocalizations.updateDownloadStarted);
    try {
      final directory = await appPath.updateDirPath;
      await clearUpdateDownloads();
      await Directory(directory).create(recursive: true);
      var shown = 0;
      final meter = UpdateRateMeter();
      final path = await request.downloadMacUpdate(
        asset: asset,
        directory: directory,
        cancelToken: cancelToken,
        onReceiveProgress: (received, total) {
          if (cancelToken.isCancelled || !_manifestAllowed(manifest)) return;
          final rate = meter.add(received);
          if ((received - shown).abs() < total / 100 && received != total) {
            return;
          }
          shown = received;
          download.value = UpdateDownloading(
            tag,
            received: received,
            total: total,
          );
          show(
            received == total ? UpdateStep.verifying : UpdateStep.downloading,
            received: received,
            bytesPerSecond: rate,
          );
        },
      );
      if (cancelToken.isCancelled || !_manifestAllowed(manifest)) {
        cancelToken.cancel();
        throw cancelToken.cancelError!;
      }
      if (freshness != null) {
        show(UpdateStep.checking);
        final newer = await _freshVerdict(freshness, manifest);
        if (cancelToken.isCancelled || !_manifestAllowed(manifest)) {
          cancelToken.cancel();
          throw cancelToken.cancelError!;
        }
        if (newer != null) {
          download.value = null;
          await clearUpdateDownloads();
          return newer;
        }
      }
      show(UpdateStep.preparing);
      final preparing = UpdateLogSpan('prepare');
      final prepared = await updater.prepare(
        manifest: manifest.envelope,
        archive: path,
        allowBeta: _allowBeta,
      );
      preparing.end({'code': prepared.code});
      if (cancelToken.isCancelled || !_manifestAllowed(manifest)) {
        cancelToken.cancel();
        throw cancelToken.cancelError!;
      }
      if (prepared.needsManualInstall) {
        download.value = null;
        await _revealMacUpdate(updater, path, manifest.version, prepared);
        return null;
      }
      if (!prepared.ok || prepared.staged == null || prepared.ticket == null) {
        throw _MacUpdateFailure(prepared);
      }
      _macStaged = _MacStagedUpdate(
        manifest,
        prepared.staged!,
        path,
        prepared.ticket!,
      );
      download.value = UpdateReady(tag, path);
      if (installWhenReady) {
        await _installUpdate(fromTray: true);
        return null;
      }
      if (identical(_flow.value, running)) _flow.value = null;
      dialogs.showBanner(
        currentAppLocalizations.updateReadyTip,
        level: BannerLevel.success,
        onTap: () => unawaited(installUpdate()),
      );
      final res = await _showUpdateDialog(
        () => dialogs.showMessage(
          title: currentAppLocalizations.macUpdateReadyTitle,
          message: TextSpan(
            text: macUpdateReadyText(
              prepared,
              _macVersionLabel(manifest),
              currentAppLocalizations,
            ),
          ),
          confirmText: currentAppLocalizations.macUpdateRestartNow,
          cancelText: currentAppLocalizations.macUpdateLater,
        ),
      );
      if (res == true) await installUpdate();
    } catch (error) {
      download.value = null;
      _macStaged = null;
      await clearUpdateDownloads();
      unawaited(updater.cleanup());
      if (error is DioException && CancelToken.isCancel(error)) {
        if (_flow.value case UpdateFlowRunning(
          version: final shown,
        ) when shown == version) {
          _flow.value = null;
        }
        return null;
      }
      commonPrint.log(
        'Update download failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      _reportUpdateFailure(
        switch (error) {
          _MacUpdateFailure(:final result) => macUpdateMessage(
            result,
            currentAppLocalizations,
          ),
          _UpdateWithdrawn() => currentAppLocalizations.updateWithdrawnMessage(
            displayVersionLabel(version),
          ),
          MacReleaseConflictException() =>
            currentAppLocalizations.updateNotVerified,
          _ => userFacingErrorMessage(error, currentAppLocalizations),
        },
        details: error is _MacUpdateFailure ? error.result.details : null,
        reason: _failureReason(error),
        version: version,
      );
    } finally {
      if (identical(_updateCancelToken, cancelToken)) {
        _updateCancelToken = null;
        _macActiveManifest = null;
      }
    }
    return null;
  }

  Future<void> _revealMacUpdate(
    MacUpdater updater,
    String archive,
    String version,
    MacUpdateResult reason,
  ) async {
    final shown = await updater.reveal(archive: archive, version: version);
    commonPrint.log(
      'Update shown in Finder (${reason.code}): ${shown.code} ${shown.detail}',
      logLevel: LogLevel.warning,
    );
    unawaited(
      updateLog.write(
        'reveal',
        fields: {'reason': reason.code, 'shown': shown.code},
      ),
    );
    if (!shown.ok) {
      _reportUpdateFailure(
        currentAppLocalizations.updateInstallFailed,
        reason: UpdateFailureReason.install,
      );
      return;
    }
    final message = macUpdateMessage(reason, currentAppLocalizations);
    final manual = UpdateFlowFailed(
      _flow.value?.version ?? version,
      UpdateFailureReason.manualInstall,
      message: message,
    );
    _flow.value = manual;
    unawaited(
      dialogs
          .showAlert(
            title: currentAppLocalizations.checkUpdate,
            message: TextSpan(text: message),
          )
          .whenComplete(() {
            if (identical(_flow.value, manual)) _flow.value = null;
          }),
    );
  }

  /// Stops the Core first: once the bundle changes, the helper no longer
  /// accepts this (old) app's requests, a stop request included.
  Future<void> _installMacUpdate(UpdateReady download) async {
    final staged = _macStaged;
    final updater = macUpdater;
    if (staged == null ||
        updater == null ||
        staged.archive != download.path ||
        !_manifestAllowed(staged.manifest)) {
      return;
    }
    final version = staged.manifest.fullVersion;
    void show(UpdateStep step) => _flow.value = switch (_flow.value) {
      final UpdateFlowRunning running when running.version == version =>
        running.copyWith(step: step),
      _ => UpdateFlowRunning(version, step),
    };
    void clear() {
      if (_flow.value is UpdateFlowRunning) _flow.value = null;
    }

    dialogs.showBanner(currentAppLocalizations.macUpdateInstalling);
    show(UpdateStep.stoppingCore);
    final stopping = UpdateLogSpan('core.stop');
    try {
      await _core.stop();
      stopping.end();
    } catch (error) {
      stopping.fail(error);
      commonPrint.log(
        'Core stop before update failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      await _restartAfterFailedMacUpdate();
      _reportUpdateFailure(
        currentAppLocalizations.macUpdateCoreStopFailed,
        details: compactError(error),
        reason: UpdateFailureReason.coreStop,
        version: version,
      );
      return;
    }
    if (!_manifestAllowed(staged.manifest) ||
        !identical(_macStaged, staged) ||
        !identical(ref.read(updateDownloadStateProvider), download) ||
        _updateCancelToken?.isCancelled == true) {
      unawaited(updateLog.write('install.withdrawn'));
      clear();
      await _restartAfterFailedMacUpdate();
      return;
    }
    ref.read(updateInstallCommittedProvider.notifier).value = true;
    show(UpdateStep.installing);
    final installing = UpdateLogSpan('install');
    final result = await updater.install(
      staged.path,
      ticket: staged.ticket,
      allowBeta: _allowBeta,
    );
    installing.end({'code': result.code});
    if (result.ok) {
      show(UpdateStep.relaunching);
      _macStaged = null;
      ref.read(updateDownloadStateProvider.notifier).value = null;
      ref.read(availableUpdateStateProvider.notifier).value = null;
      await updater.relaunchAfterExit();
      unawaited(updateLog.write('relaunch'));
      await ref.read(systemActionProvider.notifier).handleExit();
      return;
    }
    commonPrint.log(
      'Update install failed: ${result.code} ${result.detail}',
      logLevel: LogLevel.warning,
    );
    _macStaged = null;
    ref.read(updateDownloadStateProvider.notifier).value = null;
    await _restartAfterFailedMacUpdate();
    if (result.needsManualInstall) {
      await _revealMacUpdate(
        updater,
        staged.archive,
        staged.manifest.version,
        result,
      );
    } else {
      _reportUpdateFailure(
        macUpdateMessage(result, currentAppLocalizations),
        details: result.details,
        reason: UpdateFailureReason.install,
        version: version,
      );
    }
    if (result.code != 'rollbackFailed') {
      await clearUpdateDownloads();
      unawaited(updater.cleanup());
    }
  }

  Future<void> _restartAfterFailedMacUpdate() async {
    await ref.read(coreActionProvider.notifier).restartCore();
  }

  /// Downloads the latest release for this build even when it is not newer.
  Future<void> testUpdateDownload() async {
    final asset = selfUpdateAsset;
    if (asset == null || ref.read(updateDownloadStateProvider) != null) {
      return;
    }
    final release = await globalState.loadingRun(
      request.latestRelease,
      title: currentAppLocalizations.updateDownloadTest,
      tag: LoadingTag.checkUpdate,
    );
    if (release == null) return;
    final tag = release['tag_name'] as String;
    await _downloadUpdate(tag, updateAssetName(tag, asset));
  }

  Future<void> _downloadUpdate(String tag, String name) async {
    final download = ref.read(updateDownloadStateProvider.notifier);
    if (download.value != null) return;
    final cancelToken = CancelToken();
    _updateCancelToken = cancelToken;
    download.value = UpdateDownloading(tag);
    dialogs.showBanner(currentAppLocalizations.updateDownloadStarted);
    try {
      final directory = await appPath.updateDirPath;
      await clearUpdateDownloads();
      await Directory(directory).create(recursive: true);
      var shown = 0;
      final path = await request.downloadVerifiedRelease(
        tag: tag,
        name: name,
        directory: directory,
        cancelToken: cancelToken,
        onReceiveProgress: (received, total) {
          // Every chunk would otherwise rebuild the status on its own frame.
          final step = total > 0 ? total / 100 : 1 << 20;
          if (received - shown < step && received != total) return;
          shown = received;
          download.value = UpdateDownloading(
            tag,
            received: received,
            total: total,
          );
        },
      );
      download.value = UpdateReady(tag, path);
      dialogs.showBanner(
        currentAppLocalizations.updateReadyTip,
        level: BannerLevel.success,
        onTap: () => unawaited(installUpdate()),
      );
    } catch (error) {
      download.value = null;
      await clearUpdateDownloads();
      if (error is DioException && CancelToken.isCancel(error)) {
        return;
      }
      commonPrint.log(
        'Update download failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      unawaited(
        _showUpdateFailure(
          userFacingErrorMessage(error, currentAppLocalizations),
        ),
      );
    } finally {
      if (identical(_updateCancelToken, cancelToken)) {
        _updateCancelToken = null;
      }
    }
  }

  void cancelUpdateDownload() {
    _updateCancelToken?.cancel();
  }

  Future<void> discardUpdate() async {
    if (ref.read(updateInstallCommittedProvider) ||
        ref.read(updateDownloadStateProvider) is! UpdateReady) {
      return;
    }
    _updateCancelToken?.cancel();
    _macStaged = null;
    ref.read(updateDownloadStateProvider.notifier).value = null;
    unawaited(macUpdater?.invalidate());
    await clearUpdateDownloads();
  }

  Future<void> installUpdate() => _installUpdate();

  Future<void> _installUpdate({bool fromTray = false}) async {
    final download = ref.read(updateDownloadStateProvider);
    if (download is! UpdateReady ||
        _isInstallingUpdate ||
        (_trayUpdateReserved && !fromTray)) {
      return;
    }
    _isInstallingUpdate = true;
    final busy = ref.read(updateInstallBusyProvider.notifier);
    busy.value = true;
    try {
      if (system.isMacOS) {
        await _installMacUpdate(download);
        return;
      }
      ref.read(updateInstallCommittedProvider.notifier).value = true;
      if (system.isAndroid) {
        ref.read(updateDownloadStateProvider.notifier).value = null;
        final status = await app?.installPackage(download.path);
        await clearUpdateDownloads();
        if (status != null && packageInstallFailed(status)) {
          unawaited(
            _showUpdateFailure(currentAppLocalizations.updateInstallFailed),
          );
        }
        return;
      }
      final started = windows?.runas(
        download.path,
        windowsUpdateArguments(pid),
      );
      if (started == true) {
        await ref.read(systemActionProvider.notifier).handleExit();
      } else if (started == false) {
        unawaited(
          _showUpdateFailure(currentAppLocalizations.updateInstallFailed),
        );
      }
    } finally {
      ref.read(updateInstallCommittedProvider.notifier).value = false;
      _isInstallingUpdate = false;
      busy.value = _trayUpdateReserved;
    }
  }

  /// [details] (codes, paths, what failed) stays folded under a Details
  /// toggle below the message.
  Future<void> _showUpdateFailure(String message, {String? details}) async {
    final res = await dialogs.showMessage(
      title: currentAppLocalizations.updateFailed,
      message: TextSpan(text: message),
      body: details == null || details.isEmpty
          ? null
          : UpdateFailureBody(message: message, details: details),
      confirmText: currentAppLocalizations.goDownload,
    );
    if (res == true) {
      _openReleasePage();
    }
  }
}

final class _MacStagedUpdate {
  final MacUpdateManifest manifest;
  final String path;
  final String archive;

  final String ticket;

  const _MacStagedUpdate(this.manifest, this.path, this.archive, this.ticket);
}

/// The build being installed is no longer among the published ones.
final class _UpdateWithdrawn implements Exception {
  const _UpdateWithdrawn();

  @override
  String toString() => 'UpdateWithdrawn';
}

final class _MacUpdateFailure implements Exception {
  final MacUpdateResult result;

  const _MacUpdateFailure(this.result);

  @override
  String toString() => 'MacUpdateFailure(${result.code}): ${result.detail}';
}
