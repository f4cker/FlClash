import 'dart:async';

import 'package:flutter/services.dart';

/// Whether the Core took the report; one it did not is resent on connect.
typedef NetworkChangeSink = Future<bool> Function({bool wake, Duration? slept});

/// Coalesces a burst of network events and wakes into one Core report.
class NetworkChangeReporter {
  NetworkChangeReporter(
    this._report, {
    this.delay = const Duration(milliseconds: 200),
  });

  final NetworkChangeSink _report;
  final Duration delay;
  Timer? _timer;
  bool _woke = false;
  Duration? _slept;

  bool _pending = false;

  void networkChanged() {
    _pending = true;
    _schedule();
  }

  void woke(Duration? slept) {
    _mergeWake(slept);
    networkChanged();
  }

  void coreConnected() {
    if (_pending && _timer == null) {
      _schedule();
    }
  }

  void _mergeWake(Duration? slept) {
    _slept = _woke ? _longer(_slept, slept) : slept;
    _woke = true;
  }

  static Duration? _longer(Duration? a, Duration? b) {
    if (a == null || b == null) return null;
    return a > b ? a : b;
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(_fire()));
  }

  Future<void> _fire() async {
    _timer = null;
    final wake = _woke;
    final slept = _slept;
    _pending = false;
    _woke = false;
    _slept = null;
    if (await _report(wake: wake, slept: slept)) return;
    _pending = true;
    if (wake) _mergeWake(slept);
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}

/// Back on the same network a wake raises no network event at all.
class SystemWake {
  SystemWake([this._channel = const MethodChannel(channelName)]);

  static const channelName = 'com.layoute.flash/system_wake';

  final MethodChannel _channel;

  late final StreamController<Duration?> _wakes =
      StreamController<Duration?>.broadcast(
        onListen: () => _channel.setMethodCallHandler((call) async {
          if (call.method == 'didWake') {
            _wakes.add(sleptOf(call.arguments));
          }
        }),
        onCancel: () => _channel.setMethodCallHandler(null),
      );

  Stream<Duration?> get wakes => _wakes.stream;

  static Duration? sleptOf(Object? arguments) => switch (arguments) {
    {'sleptMs': final int ms} when ms > 0 => Duration(milliseconds: ms),
    _ => null,
  };
}
