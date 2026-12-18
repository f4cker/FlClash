import 'dart:async';
import 'dart:io';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/pages/error.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:rust_api/rust_api.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'application.dart';
import 'bootstrap.dart';
import 'common/app_data.dart';
import 'common/common.dart';
import 'common/macos_managed_native_library.dart';
import 'common/native_load_verification.dart';
import 'common/preferences_store.dart';
import 'common/window.dart';
import 'manager/held_escape_guard.dart';

void main(List<String> args) {
  if (isNativeLoadVerificationRequested(args)) {
    unawaited(runNativeLoadVerification(args));
    return;
  }
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      if (Platform.isWindows || Platform.isLinux) {
        SharedPreferencesStorePlatform.instance = AtomicFilePreferencesStore(
          appPath.sharedPreferencesPath,
        );
      }
      FlutterError.onError = (details) {
        Future.microtask(() {
          commonPrint.log(
            'exception: ${details.exception} stack: ${details.stack}',
            logLevel: LogLevel.warning,
          );
        });
      };
      try {
        await RustLib.init(externalLibrary: loadMacosManagedNativeLibrary());
        final version = await system.init();
        final container = await bootstrap.init(version);
        await FlClashHttpOverrides.trustCoreRoots();
        HttpOverrides.global = FlClashHttpOverrides(container);
        request
          ..attach(container.read)
          ..manifestCacheDir = updateManifestCacheDir;
        updateLog = UpdateLog(path: UpdateLog.defaultPath);
        runApp(
          guardedRoot(
            UncontrolledProviderScope(
              container: container,
              child: const Application(),
            ),
          ),
        );
      } catch (e, s) {
        runApp(guardedRoot(initFailureApp(e, s)));
        unawaited(window?.showInitFailure(onExit: _exitAfterInitFailure));
      }
    },
    (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(exception: error, stack: stack),
      );
    },
  );
}

@visibleForTesting
Widget guardedRoot(Widget app) => HeldEscapeGuard(child: app);

@visibleForTesting
Widget initFailureApp(Object error, StackTrace stack) {
  commonPrint.log('Startup failed: $error\n$stack', logLevel: LogLevel.error);
  return InitErrorApp(
    error: error,
    stack: stack,
    onClearData: clearAppData,
    onExit: _exitAfterInitFailure,
  );
}

Future<void> _exitAfterInitFailure() async {
  await system.exit();
  window?.forceExit();
}
