import 'package:fl_clash/l10n/l10n.dart';

/// Where an update the user started stands, for the tray's status row.
enum UpdateStep {
  checking,
  downloading,
  verifying,
  preparing,
  stoppingCore,
  installing,
  relaunching,
  restarting,
  cancelling,
}

enum UpdateFailureReason {
  network,
  verification,
  install,
  coreStop,
  withdrawn,
  unavailable,
  manualInstall,
  other,
}

sealed class UpdateFlow {
  const UpdateFlow(this.version);

  /// The `version+build` label of the release being installed.
  final String version;
}

final class UpdateFlowRunning extends UpdateFlow {
  const UpdateFlowRunning(
    super.version,
    this.step, {
    this.received = 0,
    this.total = 0,
    this.bytesPerSecond = 0,
    this.notice,
  });

  final UpdateStep step;
  final int received;
  final int total;
  final int bytesPerSecond;

  /// Shown under the step, as when a newer release replaced the one picked.
  final String? notice;

  /// Whether cancelling can still keep the installed app as it is.
  bool get cancellable => switch (step) {
    UpdateStep.installing ||
    UpdateStep.relaunching ||
    UpdateStep.restarting ||
    UpdateStep.cancelling => false,
    _ => true,
  };

  int? get percent =>
      total > 0 ? (received * 100 ~/ total).clamp(0, 100) : null;

  UpdateFlowRunning copyWith({
    UpdateStep? step,
    int? received,
    int? total,
    int? bytesPerSecond,
  }) => UpdateFlowRunning(
    version,
    step ?? this.step,
    received: received ?? this.received,
    total: total ?? this.total,
    bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
    notice: notice,
  );
}

final class UpdateFlowFailed extends UpdateFlow {
  const UpdateFlowFailed(
    super.version,
    this.reason, {
    this.message = '',
    this.details,
  });

  final UpdateFailureReason reason;

  final String message;
  final String? details;
}

/// The download rate over the last [window], so one slow chunk does not
/// swing the figure; 0 until [settle] has passed, as a first burst is no rate.
class UpdateRateMeter {
  UpdateRateMeter({
    this.window = const Duration(seconds: 3),
    this.settle = const Duration(seconds: 1),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration window;
  final Duration settle;
  final DateTime Function() _now;
  final _samples = <(DateTime, int)>[];

  void reset() => _samples.clear();

  int add(int received) {
    final now = _now();
    if (_samples.isNotEmpty && received < _samples.last.$2) _samples.clear();
    _samples.add((now, received));
    while (_samples.length > 2 && now.difference(_samples[1].$1) >= window) {
      _samples.removeAt(0);
    }
    final (start, from) = _samples.first;
    final micros = now.difference(start).inMicroseconds;
    if (micros <= 0 || micros < settle.inMicroseconds) return 0;
    return ((received - from) * Duration.microsecondsPerSecond / micros)
        .round();
  }
}

const _byteUnits = ['B', 'KB', 'MB', 'GB'];

int _unitOf(num bytes) {
  var unit = 0;
  var size = bytes.toDouble();
  while (size >= 1024 && unit < _byteUnits.length - 1) {
    size /= 1024;
    unit++;
  }
  return unit;
}

String _inUnit(num bytes, int unit) {
  var size = bytes.toDouble();
  for (var i = 0; i < unit; i++) {
    size /= 1024;
  }
  return unit == 0 ? size.round().toString() : size.toStringAsFixed(1);
}

/// `23.1/62.4 MB`: both sides in the total's unit.
String updateProgressSizes(int received, int total) {
  if (total <= 0) {
    final unit = _unitOf(received);
    return '${_inUnit(received, unit)} ${_byteUnits[unit]}';
  }
  final unit = _unitOf(total);
  return '${_inUnit(received, unit)}/${_inUnit(total, unit)} ${_byteUnits[unit]}';
}

String updateRate(int bytesPerSecond) {
  final unit = _unitOf(bytesPerSecond);
  return '${_inUnit(bytesPerSecond, unit)} ${_byteUnits[unit]}/s';
}

/// The update's step as the tray's status row reads it.
String updateStepLabel(UpdateFlowRunning flow, AppLocalizations l10n) =>
    switch (flow.step) {
      UpdateStep.checking => l10n.updateStepChecking,
      UpdateStep.downloading =>
        l10n
            .updateStepDownloading(
              [
                if (flow.received > 0) ...[
                  if (flow.percent case final percent?) '$percent%',
                  updateProgressSizes(flow.received, flow.total),
                ],
                if (flow.bytesPerSecond > 0) updateRate(flow.bytesPerSecond),
              ].join(' · '),
            )
            .trim(),
      UpdateStep.verifying => l10n.updateStepVerifying,
      UpdateStep.preparing => l10n.updateStepPreparing,
      UpdateStep.stoppingCore => l10n.updateStepStoppingCore,
      UpdateStep.installing => l10n.updateStepInstalling,
      UpdateStep.relaunching => l10n.updateStepRelaunching,
      UpdateStep.restarting => l10n.updateStepRestarting,
      UpdateStep.cancelling => l10n.updateStepCancelling,
    };

String updateFailureLabel(UpdateFailureReason reason, AppLocalizations l10n) =>
    switch (reason) {
      UpdateFailureReason.network => l10n.updateFailureNetwork,
      UpdateFailureReason.verification => l10n.updateFailureVerification,
      UpdateFailureReason.install => l10n.updateFailureInstall,
      UpdateFailureReason.coreStop => l10n.updateFailureCoreStop,
      UpdateFailureReason.withdrawn => l10n.updateFailureWithdrawn,
      UpdateFailureReason.unavailable => l10n.updateFailureUnavailable,
      UpdateFailureReason.manualInstall => l10n.updateFailureManualInstall,
      UpdateFailureReason.other => l10n.updateFailureOther,
    };
