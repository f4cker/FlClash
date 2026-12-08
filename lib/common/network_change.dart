import 'dart:async';

import 'package:flutter/services.dart';

typedef NetworkChangeSink = Future<void> Function({bool wake, Duration? slept});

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

  void networkChanged() => _schedule();

  void woke(Duration? slept) {
    _slept = _woke ? _longer(_slept, slept) : slept;
    _woke = true;
    _schedule();
  }

  static Duration? _longer(Duration? a, Duration? b) {
    if (a == null || b == null) return null;
    return a > b ? a : b;
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(delay, _fire);
  }

  void _fire() {
    final wake = _woke;
    final slept = _slept;
    _woke = false;
    _slept = null;
    unawaited(_report(wake: wake, slept: slept));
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
