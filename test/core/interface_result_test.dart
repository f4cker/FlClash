import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/core/spill.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:test/test.dart';

class _NullCore extends CoreHandlerInterface {
  final invoked = <CoreMethod>[];

  @override
  Future<Object?> invokeMethod({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
    CoreResultModel? model,
  }) async {
    invoked.add(method);
    return null;
  }

  @override
  Future<CoreLifecycleResult> start() async => _unused;

  @override
  Future<CoreLifecycleResult> restart() async => _unused;

  @override
  Future<CoreLifecycleResult> stop() async => _unused;

  @override
  Future<CoreLifecycleResult> close() async => _unused;
}

class _SetupReplyCore extends _NullCore {
  _SetupReplyCore(this.reply);

  final Object? reply;

  @override
  Future<Object?> invokeMethod({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
    CoreResultModel? model,
  }) async {
    invoked.add(method);
    return reply;
  }
}

class _MountReplyCore extends _NullCore {
  Object? arguments;
  CoreMethod? method;

  @override
  Future<Object?> invokeMethod({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
    CoreResultModel? model,
  }) async {
    this.method = method;
    this.arguments = arguments;
    return {
      'outcome': 'applied',
      'state': {'generation': 8},
    };
  }
}

const _unused = CoreLifecycleResult(
  revision: 0,
  outcome: CoreLifecycleOutcome.applied,
);

const _setupParams = SetupParams(
  selectedMap: {},
  options: CoreOptions(testUrl: 'http://x.com'),
);

const _updateParams = UpdateParams(
  tun: {'enable': false},
  mixedPort: 7890,
  allowLan: true,
  findProcessMode: FindProcessMode.strict,
  mode: Mode.rule,
  logLevel: LogLevel.info,
  ipv6: false,
  tcpConcurrent: false,
  externalController: ExternalControllerStatus.close,
  unifiedDelay: false,
  options: CoreOptions(testUrl: 'http://x.com'),
);

final _emptyResult = throwsA(
  isA<CoreMethodException>().having(
    (error) => error.code,
    'code',
    'empty_result',
  ),
);

void main() {
  late _NullCore core;

  setUp(() => core = _NullCore());

  test(
    'mount refresh carries generation, raw digest, and both revisions',
    () async {
      final reply = _MountReplyCore();
      final result = await reply.refreshMountSources(
        target: 42,
        generation: 7,
        revision: 'old',
        nextRevision: 'next',
        sources: {101: 'raw-sha256'},
      );
      expect(reply.method, CoreMethod.mountRefreshSources);
      expect(reply.method!.wireName, 'mount.refreshSources');
      expect(reply.arguments, {
        'target': 42,
        'generation': 7,
        'revision': 'old',
        'next-revision': 'next',
        'sources': [
          {'id': 101, 'digest': 'raw-sha256'},
        ],
      });
      expect(result.outcome, MountRefreshOutcome.applied);
      expect(result.state.generation, 8);
      expect(MountRuntimeState.fromJson({}).generation, 0);
    },
  );

  test('mount refresh with no acknowledgement fails closed', () async {
    await expectLater(
      core.refreshMountSources(
        target: 42,
        generation: 7,
        revision: 'old',
        nextRevision: 'next',
        sources: {101: 'digest'},
      ),
      _emptyResult,
    );
  });

  test('a command succeeds on an answer that carries nothing', () async {
    await core.setupConfig(_setupParams);
    await core.updateConfig(_updateParams);
    await core.updateGeoData('GeoIp');
    await core.updateExternalProvider('provider');
    await core.sideLoadExternalProvider(providerName: 'p', data: 'd');
    await core.clearEffect(1);
    await core.forceGc();
    await core.startListener();
    await core.stopListener();

    expect(core.invoked, hasLength(9));
  });

  test('a setup says whether the Core swapped in its rules alone', () async {
    expect(
      await _SetupReplyCore({'rules-only': true}).setupConfig(_setupParams),
      isTrue,
    );
    expect(await _SetupReplyCore(null).setupConfig(_setupParams), isFalse);
    expect(
      await _SetupReplyCore({'rules-only': false}).setupConfig(_setupParams),
      isFalse,
    );
  });

  final queries = <String, Future<Object?> Function()>{
    'isInit': () => core.isInit,
    'getMemoryStats': () => core.getMemoryStats(),
    'changeProxy': () => core.changeProxy(
      const ChangeProxyParams(groupName: 'G', proxyName: 'P'),
    ),
    'getExternalProviders': () => core.getExternalProviders(),
    'watchRoute': () => core.watchRoute(true),
    'validateProxies': () => core.validateProxies(const [{}]),
    'getTraffic': () => core.getTraffic(false),
  };

  group('a query that answers nothing fails instead of defaulting', () {
    queries.forEach((name, invoke) {
      test(name, () => expect(invoke(), _emptyResult));
    });
  });

  test('a lookup reads nothing as nothing found', () async {
    expect(await core.validateConfig('/tmp/config.yaml'), isNull);
    expect(await core.getExternalProvider('p'), isNull);
    expect(await core.getProxyDefinition('p'), isNull);
    expect(await core.getMitmCertificate(), isNull);
  });

  test('calls nobody waits on absorb a Core that is gone', () async {
    final core = _DisconnectedCore();

    await core.resetTraffic();
    await core.startLog();
    await core.stopLog();

    expect(core.invoked, [
      CoreMethod.trafficReset,
      CoreMethod.logStart,
      CoreMethod.logStop,
    ]);
  });

  test('a command the Core refuses surfaces its error', () async {
    final core = _DisconnectedCore();

    await expectLater(
      core.setupConfig(_setupParams),
      throwsA(isA<CoreMethodException>()),
    );
  });
}

class _DisconnectedCore extends _NullCore {
  @override
  Future<Object?> invokeMethod({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
    CoreResultModel? model,
  }) async {
    invoked.add(method);
    throw const CoreMethodException(
      code: 'transport_disconnected',
      message: 'Core RPC client is closed',
    );
  }
}
