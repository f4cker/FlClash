/// Where an update the user started stands, for the tray's status row.
enum UpdateStep {
  checking,
  downloading,
  verifying,
  preparing,
  stoppingCore,
  installing,
  relaunching,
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
    UpdateStep.installing || UpdateStep.relaunching => false,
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
/// swing the figure.
class UpdateRateMeter {
  UpdateRateMeter({
    this.window = const Duration(seconds: 3),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration window;
  final DateTime Function() _now;
  final _samples = <(DateTime, int)>[];

  int add(int received) {
    final now = _now();
    if (_samples.isNotEmpty && received < _samples.last.$2) _samples.clear();
    _samples.add((now, received));
    while (_samples.length > 2 && now.difference(_samples[1].$1) >= window) {
      _samples.removeAt(0);
    }
    final (start, from) = _samples.first;
    final micros = now.difference(start).inMicroseconds;
    if (micros <= 0) return 0;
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
