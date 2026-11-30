import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/mitm_signer.dart';
import 'package:fl_clash/common/mitm_trust.dart';
import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/mitm.dart';
import 'package:fl_clash/providers/mitm_core_ca.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

class _MockCore extends Mock implements CoreHandlerInterface {}

class _MockTrustStore extends Mock implements MitmTrustStore {}

class _Passphrases implements MitmPassphraseStore {
  final values = <String, String>{};
  Completer<void>? gate;
  Completer<void>? deleteGate;
  var reads = 0;
  final deletes = <String>[];

  /// Thrown by a read, as a refused keychain prompt is.
  Exception? refusal;

  @override
  Future<void> deletePassphrase(String fingerprint) async {
    deletes.add(fingerprint);
    await deleteGate?.future;
    values.remove(fingerprint);
  }

  @override
  Future<String?> readPassphrase(String fingerprint) async {
    reads++;
    await gate?.future;
    if (refusal case final error?) throw error;
    return values[fingerprint];
  }
}

const _channel = MethodChannel(MitmSigner.channelName);
const _coreFp = 'AA:AA';
const _pendingFp = 'BB:BB';
const _legacyFp = 'CC:CC';

MitmCertificate _cert(String fingerprint, String subject) => MitmCertificate(
  pem: 'PEM $subject',
  fingerprint: fingerprint,
  subject: subject,
  notBefore: DateTime.utc(2026),
  notAfter: DateTime.utc(2027),
);

final _p12 = MitmCaP12('AAAA');
final _pendingP12 = MitmCaP12('BBBB');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _MockCore core;
  late _MockTrustStore store;
  late _Passphrases passphrases;
  late ProviderContainer container;
  late List<MethodCall> calls;
  late String identity;
  Completer<void>? identityGate;
  late MitmTrust verdict;
  late Map<String, Object?>? legacy;
  final loaded = <MitmCaSecret>[];
  final leases = <(String, String)>[];
  var checks = 0;
  var stops = 0;
  var saves = 0;
  var saved = true;

  setUpAll(() {
    registerFallbackValue(_cert('', ''));
    registerFallbackValue(
      MitmCaSecret(p12: _p12, passphrase: '', fingerprint: ''),
    );
    registerFallbackValue(_p12);
  });

  MitmCaState state(String? fingerprint, {int lease = 0}) =>
      MitmCaState(loaded: true, fingerprint: fingerprint, leaseMillis: lease);

  setUp(() {
    mitmFeature = true;
    MitmCoreCaLease.renewEvery = const Duration(hours: 1);
    calls = [];
    identity = 'verified';
    identityGate = null;
    verdict = MitmTrust.ready;
    legacy = null;
    loaded.clear();
    leases.clear();
    checks = 0;
    stops = 0;
    saves = 0;
    saved = true;
    String? current;
    passphrases = _Passphrases()
      ..values[_coreFp] = 'core secret'
      ..values[_pendingFp] = 'pending secret';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'coreIdentity' =>
              await (identityGate?.future ?? Future.value()).then(
                (_) => identity,
              ),
            'certificate' || 'legacyCertificate' => legacy,
            'deleteLegacy' =>
              (call.arguments as Map)['fingerprint'] == _legacyFp,
            _ => null,
          };
        });
    core = _MockCore();
    when(() => core.setMitmCa(any())).thenAnswer((call) async {
      final secret = call.positionalArguments.single as MitmCaSecret;
      loaded.add(secret);
      current = secret.fingerprint;
      return state(current);
    });
    when(() => core.issueMitmCheck(any())).thenAnswer((_) async {
      checks++;
      return MitmCheckLeaf(pem: 'leaf of $current', check: 'c$checks');
    });
    when(() => core.leaseMitmTrust(any(), any())).thenAnswer((call) async {
      final fingerprint = call.positionalArguments[0] as String;
      leases.add((fingerprint, call.positionalArguments[1] as String));
      return state(fingerprint, lease: 10000);
    });
    when(() => core.stopMitmSigning(timeout: any(named: 'timeout'))).thenAnswer(
      (_) async {
        stops++;
        current = null;
        return const MitmCaState();
      },
    );
    when(() => core.generateMitmCa()).thenAnswer(
      (_) async => MitmGeneratedCa(
        p12: _pendingP12,
        passphrase: 'generated secret',
        certificate: _cert(_pendingFp, 'Flash pending'),
      ),
    );
    when(() => core.inspectMitmCa(any(), any())).thenAnswer((call) async {
      if (call.positionalArguments[1] != 'right') {
        throw const CoreMethodException(
          code: 'mitm_ca',
          message: 'refused',
          details: {'reason': 'badPassphrase'},
        );
      }
      return _cert(_pendingFp, 'Imported');
    });
    store = _MockTrustStore();
    when(() => store.check(any(), any())).thenAnswer((call) async {
      await (call.positionalArguments[1] as Future<String> Function())();
      return MitmTrustCheck(verdict);
    });
    when(
      () => store.install(any()),
    ).thenAnswer((_) async => MitmInstallOutcome.installed);
    when(
      () => store.remove(any()),
    ).thenAnswer((_) async => MitmRemoveOutcome.removed);
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
        mitmSignerProvider.overrideWithValue(const MitmSigner()),
        mitmTrustStoreProvider.overrideWithValue(store),
        mitmPassphraseStoreProvider.overrideWithValue(passphrases),
        mitmConfigSaveProvider.overrideWithValue(() async {
          saves++;
          return saved;
        }),
        enabledMitmModuleRulesProvider.overrideWith(
          (_) async => MitmModuleRules.empty,
        ),
      ],
    );
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    container.listen(patchClashConfigProvider, (_, _) {});
    container.listen(mitmSetupProvider, (_, _) {});
  });

  tearDown(() {
    container.dispose();
    mitmFeature = false;
    MitmCoreCaLease.renewEvery = const Duration(seconds: 5);
    MitmCoreCaLease.checkBudget = const Duration(seconds: 4);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  Mitm mitm() => container.read(patchClashConfigProvider).mitm;

  void setMitm(Mitm value) =>
      container.read(patchClashConfigProvider.notifier).value =
          PatchClashConfig(mitm: value);

  /// [moved] false: an earlier version's config, the passphrase still in
  /// the keychain.
  Mitm coreMitm({bool enable = true, String? trusted, bool moved = true}) =>
      Mitm(
        enable: enable,
        hostname: const ['example.com'],
        caP12: _p12,
        caPassphrase: moved ? const MitmCaPassphrase('core secret') : null,
        caCertificate: _cert(_coreFp, 'Flash core'),
        trustedFingerprint: trusted,
      );

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> started() async {
    container.read(mitmCoreCaProvider);
    await settle();
  }

  group('the lease loop', () {
    test('names the Core as signer only after the first lease', () async {
      setMitm(coreMitm());
      expect(container.read(mitmSetupProvider)!['decrypt-tls'], isFalse);
      expect(container.read(mitmSetupProvider), isNot(contains('signer')));

      await started();

      expect(loaded.single.fingerprint, _coreFp);
      expect(loaded.single.passphrase, 'core secret');
      expect(leases, [(_coreFp, 'c1')]);
      final setup = container.read(mitmSetupProvider)!;
      expect(setup['signer'], 'core');
      expect(setup['decrypt-tls'], isTrue);
      expect(setup['ca-fingerprint'], _coreFp);
      expect(mitm().trustedFingerprint, _coreFp);
      expect(
        calls
            .where((call) => call.method == 'activity')
            .map((c) => c.arguments),
        [
          {'hold': true},
        ],
      );
    });

    test('a persisted trust alone never enables the Core signer', () {
      setMitm(coreMitm(trusted: _coreFp));
      final setup = container.read(mitmSetupProvider)!;
      expect(setup['decrypt-tls'], isFalse);
      expect(setup, isNot(contains('signer')));
    });

    test('renews from each check and loads the CA once', () async {
      MitmCoreCaLease.renewEvery = const Duration(milliseconds: 20);
      setMitm(coreMitm());
      await started();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(leases.length, greaterThanOrEqualTo(3));
      expect(loaded, hasLength(1));
      expect(leases.map((lease) => lease.$2).toSet(), hasLength(leases.length));
    });

    test('a check that errors sends nothing and keeps the setup', () async {
      setMitm(coreMitm());
      await started();
      when(
        () => store.check(any(), any()),
      ).thenThrow(const ProcessException('security', [], 'timeout'));
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(leases, hasLength(1));
      expect(stops, 0);
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.lapsed,
      );
      expect(container.read(mitmSetupProvider)!['signer'], 'core');
    });

    test('an unknown check reloads the CA on the next round', () async {
      setMitm(coreMitm());
      await started();
      when(() => core.leaseMitmTrust(any(), any())).thenThrow(
        const CoreMethodException(
          code: 'mitm_ca',
          message: 'x',
          details: {'reason': 'unknownCheck'},
        ),
      );
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(loaded, hasLength(1));
      when(
        () => core.leaseMitmTrust(any(), any()),
      ).thenAnswer((call) async => state(_coreFp, lease: 1));
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(loaded, hasLength(2));
    });

    test('one untrusted verdict only lets the lease lapse', () async {
      setMitm(coreMitm());
      await started();
      verdict = MitmTrust.untrusted;
      expect(
        await container.read(mitmCoreCaProvider.notifier).checkNow(),
        MitmTrust.untrusted,
      );
      expect(stops, 0);
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.lapsed,
      );
      expect(mitm().trustedFingerprint, _coreFp);
      verdict = MitmTrust.ready;
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      verdict = MitmTrust.untrusted;
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(stops, 0);
      expect(leases, hasLength(2));
    });

    test('untrusted twice stops signing and turns decryption off', () async {
      setMitm(coreMitm());
      await started();
      verdict = MitmTrust.untrusted;
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(stops, 1);
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.untrusted,
      );
      expect(mitm().trustedFingerprint, isNull);
      final setup = container.read(mitmSetupProvider)!;
      expect(setup['decrypt-tls'], isFalse);
      expect(setup, isNot(contains('signer')));
      expect(calls.last.method, 'activity');
      expect(calls.last.arguments, {'hold': false});
    });

    test('trust found again resumes nothing until asked to', () async {
      setMitm(coreMitm());
      await started();
      verdict = MitmTrust.untrusted;
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      verdict = MitmTrust.ready;
      expect(
        await container.read(mitmCoreCaProvider.notifier).checkNow(),
        MitmTrust.untrusted,
      );
      expect(leases, hasLength(1));
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.untrusted,
      );
      expect(container.read(mitmSetupProvider)!['decrypt-tls'], isFalse);
      expect(mitm().enable, isTrue);

      await container.read(mitmCoreCaProvider.notifier).retrust();

      expect(leases, hasLength(2));
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.leased,
      );
      expect(container.read(mitmSetupProvider)!['decrypt-tls'], isTrue);
    });

    test('installing trust after two negatives resumes the lease', () async {
      setMitm(coreMitm());
      await started();
      container.listen(mitmTrustStateProvider, (_, _) {});
      verdict = MitmTrust.untrusted;
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.untrusted,
      );
      verdict = MitmTrust.ready;

      expect(
        await container.read(mitmTrustStateProvider.notifier).install(),
        MitmInstallOutcome.installed,
      );

      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.leased,
      );
      expect(leases.length, greaterThan(1));
      expect(
        container.read(mitmTrustStateProvider).value?.trust,
        MitmTrust.ready,
      );
      expect(container.read(mitmSetupProvider)!['decrypt-tls'], isTrue);
    });

    test('a cancelled install resumes nothing', () async {
      setMitm(coreMitm());
      await started();
      container.listen(mitmTrustStateProvider, (_, _) {});
      final lease = container.read(mitmCoreCaProvider.notifier);
      verdict = MitmTrust.untrusted;
      await lease.checkNow();
      await lease.checkNow();
      final leased = leases.length;
      verdict = MitmTrust.ready;
      when(
        () => store.install(any()),
      ).thenThrow(const ProcessException('security', [], 'canceled', 1));

      await expectLater(
        container.read(mitmTrustStateProvider.notifier).install(),
        throwsA(isA<ProcessException>()),
      );
      await settle();

      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.untrusted,
      );
      expect(leases, hasLength(leased));
      expect(container.read(mitmSetupProvider)!['decrypt-tls'], isFalse);
    });

    test('a check that could not tell breaks a run of negatives', () async {
      setMitm(coreMitm());
      await started();
      final lease = container.read(mitmCoreCaProvider.notifier);
      verdict = MitmTrust.untrusted;
      await lease.checkNow();
      when(
        () => store.check(any(), any()),
      ).thenThrow(const ProcessException('security', [], 'busy', 1));
      expect(await lease.checkNow(), isNull);
      when(
        () => store.check(any(), any()),
      ).thenAnswer((_) async => const MitmTrustCheck(MitmTrust.untrusted));
      await lease.checkNow();

      expect(stops, 0);
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.lapsed,
      );
    });

    test('only a negative retrust verdict asks for an install', () {
      expect(mitmRetrustNeedsInstall(MitmTrust.untrusted), isTrue);
      expect(mitmRetrustNeedsInstall(MitmTrust.notInstalled), isTrue);
      expect(mitmRetrustNeedsInstall(MitmTrust.ready), isFalse);
      expect(mitmRetrustNeedsInstall(null), isFalse);
    });

    test('a retrust checks trust once whatever the verdict', () async {
      for (final trust in [...MitmTrust.values, null]) {
        final calls = <String>[];
        await mitmRetrust(
          check: () async {
            calls.add('check');
            return trust;
          },
          install: () async => calls.add('install'),
          refresh: () async => calls.add('refresh'),
        );
        expect(calls, [
          'check',
          mitmRetrustNeedsInstall(trust) ? 'install' : 'refresh',
        ], reason: '$trust');
      }
    });

    test('an install after a negative retrust checks trust once', () async {
      setMitm(coreMitm());
      await started();
      final lease = container.read(mitmCoreCaProvider.notifier);
      final trust = container.read(mitmTrustStateProvider.notifier);
      verdict = MitmTrust.untrusted;
      await lease.checkNow();
      await lease.checkNow();
      when(() => store.install(any())).thenAnswer((_) async {
        verdict = MitmTrust.ready;
        return MitmInstallOutcome.installed;
      });
      clearInteractions(store);

      await mitmRetrust(
        check: lease.retrust,
        install: () async => trust.install(),
        refresh: trust.refresh,
      );

      verify(() => store.install(any())).called(1);
      verify(() => store.check(any(), any())).called(2);
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.leased,
      );
    });

    test('a retrust still untrusted stays stopped', () async {
      setMitm(coreMitm());
      await started();
      verdict = MitmTrust.untrusted;
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      await container.read(mitmCoreCaProvider.notifier).retrust();
      expect(leases, hasLength(1));
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.untrusted,
      );
    });

    test('a Core that failed its identity check gets no CA', () async {
      identity = 'failed:cdhash';
      setMitm(coreMitm());
      await started();
      expect(loaded, isEmpty);
      expect(
        container.read(mitmCoreCaProvider).failure,
        MitmCoreCaFailure.coreIdentity,
      );
    });

    test('a missing passphrase is said, not guessed', () async {
      passphrases.values.clear();
      setMitm(coreMitm(moved: false));
      await started();
      expect(loaded, isEmpty);
      expect(
        container.read(mitmCoreCaProvider).failure,
        MitmCoreCaFailure.passphraseMissing,
      );
      expect(mitm().keychainPassphraseFailed, _coreFp);
    });

    test('a passphrase in the config never reads the keychain', () async {
      setMitm(coreMitm());
      await started();
      container.read(coreStatusProvider.notifier).value =
          CoreStatus.disconnected;
      await settle();
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await settle();
      expect(loaded.map((secret) => secret.passphrase), [
        'core secret',
        'core secret',
      ]);
      expect(passphrases.reads, 0);
      expect(passphrases.deletes, isEmpty);
    });

    test(
      'a passphrase left in the keychain moves to the config once',
      () async {
        setMitm(coreMitm(moved: false));
        await started();
        expect(loaded.single.passphrase, 'core secret');
        expect(mitm().caPassphrase, const MitmCaPassphrase('core secret'));
        expect(mitm().keychainPassphraseFailed, isNull);
        expect(saves, 1);
        expect(passphrases.deletes, [_coreFp]);
        expect(passphrases.values, isNot(contains(_coreFp)));
        expect(leases, hasLength(1));

        container.read(coreStatusProvider.notifier).value =
            CoreStatus.disconnected;
        await settle();
        container.read(coreStatusProvider.notifier).value =
            CoreStatus.connected;
        await settle();
        expect(loaded, hasLength(2));
        expect(passphrases.reads, 1);
      },
    );

    test('a config that could not be saved keeps the keychain item', () async {
      saved = false;
      setMitm(coreMitm(moved: false));
      await started();
      // Read once and used for this run, but not deleted from the keychain.
      expect(loaded.single.passphrase, 'core secret');
      expect(leases, hasLength(1));
      expect(passphrases.values[_coreFp], 'core secret');
      expect(passphrases.deletes, isEmpty);
      expect(mitm().caPassphrase, isNull);
      expect(mitm().keychainPassphraseFailed, _coreFp);

      container.read(coreStatusProvider.notifier).value =
          CoreStatus.disconnected;
      await settle();
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await settle();
      expect(loaded, hasLength(2));
      expect(passphrases.reads, 1);
    });

    test('a refused keychain read is never retried on its own', () async {
      MitmCoreCaLease.renewEvery = const Duration(milliseconds: 20);
      passphrases.refusal = PlatformException(code: 'mitmPassphrase');
      setMitm(coreMitm(moved: false));
      await started();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final lease = container.read(mitmCoreCaProvider.notifier);
      await lease.checkNow();
      expect(passphrases.reads, 1);
      expect(loaded, isEmpty);
      expect(passphrases.values[_coreFp], 'core secret');
      expect(passphrases.deletes, isEmpty);
      expect(mitm().keychainPassphraseFailed, _coreFp);
      expect(
        container.read(mitmCoreCaProvider).failure,
        MitmCoreCaFailure.passphraseMissing,
      );

      // A Core restart is not a user action either.
      container.read(coreStatusProvider.notifier).value =
          CoreStatus.disconnected;
      await settle();
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await settle();
      expect(passphrases.reads, 1);

      passphrases.refusal = null;
      MitmCoreCaLease.renewEvery = const Duration(hours: 1);
      await lease.retrust();
      await settle();
      expect(passphrases.reads, 2);
      expect(loaded.single.passphrase, 'core secret');
      expect(mitm().caPassphrase, const MitmCaPassphrase('core secret'));
      expect(mitm().keychainPassphraseFailed, isNull);
      expect(passphrases.deletes, [_coreFp]);
    });

    test('a refusal recorded before launch waits for decryption turned '
        'on', () async {
      setMitm(
        coreMitm(moved: false).copyWith(keychainPassphraseFailed: _coreFp),
      );
      await started();
      expect(passphrases.reads, 0);
      expect(
        container.read(mitmCoreCaProvider).failure,
        MitmCoreCaFailure.passphraseMissing,
      );
      setMitm(
        coreMitm(
          moved: false,
          enable: false,
        ).copyWith(keychainPassphraseFailed: _coreFp),
      );
      await settle();
      expect(passphrases.reads, 0);
      setMitm(
        coreMitm(moved: false).copyWith(keychainPassphraseFailed: _coreFp),
      );
      await settle();
      expect(passphrases.reads, 1);
      expect(loaded.single.passphrase, 'core secret');
    });

    test('a reconnected Core gets the CA and a lease again at once', () async {
      setMitm(coreMitm());
      await started();
      container.read(coreStatusProvider.notifier).value =
          CoreStatus.disconnected;
      await settle();
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await settle();
      expect(loaded, hasLength(2));
      expect(leases.length, greaterThanOrEqualTo(2));
    });

    test('turning MITM off stops signing', () async {
      setMitm(coreMitm());
      await started();
      setMitm(coreMitm(enable: false, trusted: _coreFp));
      await settle();
      expect(stops, 1);
      expect(container.read(mitmCoreCaProvider).status, MitmCoreCaStatus.off);
    });

    test('a CA deleted while its passphrase is read is never loaded', () async {
      passphrases.gate = Completer<void>();
      setMitm(coreMitm(moved: false));
      await started();
      setMitm(const Mitm(enable: true, hostname: ['example.com']));
      await settle();
      passphrases.gate!.complete();
      await settle();
      expect(loaded, isEmpty);
      expect(leases, isEmpty);
      expect(container.read(mitmCoreCaProvider).status, MitmCoreCaStatus.off);
    });

    test('a CA loaded after a stop is unloaded and never leased', () async {
      final gate = Completer<void>();
      when(() => core.setMitmCa(any())).thenAnswer((call) async {
        await gate.future;
        loaded.add(call.positionalArguments.single as MitmCaSecret);
        return state(_coreFp);
      });
      setMitm(coreMitm());
      await started();
      setMitm(coreMitm(enable: false));
      await settle();
      expect(stops, 1);
      gate.complete();
      await settle();
      expect(loaded, hasLength(1));
      expect(stops, 2);
      expect(leases, isEmpty);
    });

    test('after shutdown no round loads or leases again', () async {
      setMitm(coreMitm());
      await started();
      await container.read(mitmCoreCaProvider.notifier).shutdown();
      container.read(coreStatusProvider.notifier).value =
          CoreStatus.disconnected;
      await settle();
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await settle();
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(loaded, hasLength(1));
      expect(leases, hasLength(1));
      expect(stops, 1);
    });

    test('a lease the Core found late is a lapse, not a refusal', () async {
      setMitm(coreMitm());
      await started();
      when(() => core.leaseMitmTrust(any(), any())).thenThrow(
        const CoreMethodException(
          code: 'mitm_ca',
          message: 'x',
          details: {'reason': 'leaseLapsed'},
        ),
      );
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      final trust = container.read(mitmCoreCaProvider);
      expect(trust.status, MitmCoreCaStatus.lapsed);
      expect(trust.failure, isNull);
    });

    test('a CA the Core did not load is said, not left checking', () async {
      when(
        () => core.setMitmCa(any()),
      ).thenAnswer((_) async => const MitmCaState());
      setMitm(coreMitm());
      await started();
      expect(
        container.read(mitmCoreCaProvider).failure,
        MitmCoreCaFailure.refused,
      );
    });

    test('a missing passphrase is read again only when asked', () async {
      passphrases.values.clear();
      setMitm(coreMitm(moved: false));
      await started();
      await container.read(mitmCoreCaProvider.notifier).checkNow();
      expect(passphrases.reads, 1);
      await container.read(mitmCoreCaProvider.notifier).retrust();
      expect(passphrases.reads, 2);
    });

    test('a Core identity that never answers does not hold up the rounds '
        'or the switch', () async {
      MitmCoreCaLease.checkBudget = const Duration(milliseconds: 20);
      identityGate = Completer<void>();
      setMitm(coreMitm());
      container.read(mitmCoreCaProvider);
      expect(
        await container.read(mitmCoreCaProvider.notifier).checkNow(),
        isNull,
      );
      expect(loaded, isEmpty);
      setMitm(
        coreMitm().copyWith(
          pendingCaP12: _pendingP12,
          pendingCaCertificate: _cert(_pendingFp, 'Flash pending'),
        ),
      );
      expect(
        await container.read(mitmCaMigrationProvider.notifier).verify(),
        MitmMigrationOutcome.failed,
      );
      identityGate!.complete();
    });

    test('a load abandoned after its budget never takes the slot', () async {
      MitmCoreCaLease.checkBudget = const Duration(milliseconds: 20);
      passphrases.gate = Completer<void>();
      setMitm(coreMitm(moved: false));
      final lease = container.read(mitmCoreCaProvider.notifier);
      expect(await lease.checkNow(), isNull);

      final loadedInside = await lease.exclusive(() async {
        passphrases.gate!.complete();
        await settle();
        return loaded.length;
      });

      expect(loadedInside, 0);
      await settle();
      // Moved by the first read: the next round takes it from the config.
      expect(passphrases.reads, 1);
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.leased,
      );
    });

    test('a keychain read approved after its budget leases at once', () async {
      MitmCoreCaLease.checkBudget = const Duration(milliseconds: 20);
      MitmCoreCaLease.renewEvery = const Duration(minutes: 5);
      passphrases.gate = Completer<void>();
      setMitm(coreMitm(moved: false));
      final lease = container.read(mitmCoreCaProvider.notifier);
      expect(await lease.checkNow(), isNull);
      expect(leases, isEmpty);

      passphrases.gate!.complete();
      await settle();

      expect(passphrases.reads, 1);
      expect(loaded, hasLength(1));
      expect(leases, hasLength(1));
      expect(
        container.read(mitmCoreCaProvider).status,
        MitmCoreCaStatus.leased,
      );
    });

    test('a CA set after its budget is not taken as loaded', () async {
      MitmCoreCaLease.checkBudget = const Duration(milliseconds: 20);
      final slow = Completer<void>();
      when(() => core.setMitmCa(any())).thenAnswer((call) async {
        await slow.future;
        loaded.add(call.positionalArguments.single as MitmCaSecret);
        return state(_coreFp);
      });
      setMitm(coreMitm());
      final lease = container.read(mitmCoreCaProvider.notifier);
      expect(await lease.checkNow(), isNull);

      final stopsInside = await lease.exclusive(() async {
        slow.complete();
        await settle();
        return stops;
      });
      await settle();

      expect(stopsInside, 0);
      expect(loaded, hasLength(2));
    });

    test('a legacy user stays on the app signer', () async {
      setMitm(
        const Mitm(
          enable: true,
          hostname: ['example.com'],
          trustedFingerprint: _legacyFp,
        ),
      );
      await started();
      expect(loaded, isEmpty);
      final setup = container.read(mitmSetupProvider)!;
      expect(setup['decrypt-tls'], isTrue);
      expect(setup['ca-fingerprint'], _legacyFp);
      expect(setup, isNot(contains('signer')));
    });
  });

  group('the staged switch', () {
    Mitm legacyMitm() => const Mitm(
      enable: true,
      hostname: ['example.com'],
      trustedFingerprint: _legacyFp,
    );

    setUp(() {
      legacy = {
        'pem': 'LEGACY',
        'fingerprint': _legacyFp,
        'subject': 'Flash legacy',
        'notBefore': 0,
        'notAfter': 4102444800000,
      };
      passphrases.values.remove(_pendingFp);
    });

    MitmCaMigration migration() =>
        container.read(mitmCaMigrationProvider.notifier);

    test('a new CA waits as pending and the legacy one stays', () async {
      setMitm(legacyMitm());
      await migration().generate();
      expect(mitm().pendingCaCertificate?.fingerprint, _pendingFp);
      expect(mitm().pendingCaP12, _pendingP12);
      expect(mitm().coreCa, isNull);
      expect(mitm().trustedFingerprint, _legacyFp);
      expect(
        mitm().pendingCaPassphrase,
        const MitmCaPassphrase('generated secret'),
      );
      expect(passphrases.values, isNot(contains(_pendingFp)));
      expect(container.read(mitmSetupProvider)!['ca-fingerprint'], _legacyFp);
    });

    test('switches only once trusted, checked and leased', () async {
      setMitm(legacyMitm());
      await migration().generate();
      expect(
        await migration().installAndSwitch(),
        MitmMigrationOutcome.switched,
      );
      verify(() => store.install(any())).called(1);
      expect(loaded.single.fingerprint, _pendingFp);
      expect(leases.first.$1, _pendingFp);
      expect(mitm().coreCa?.fingerprint, _pendingFp);
      expect(mitm().caP12, _pendingP12);
      expect(mitm().pendingCaCertificate, isNull);
      final setup = container.read(mitmSetupProvider)!;
      expect(setup['signer'], 'core');
      expect(setup['ca-fingerprint'], _pendingFp);
      // The legacy CA is left for the user to remove.
      expect(calls.where((call) => call.method == 'deleteLegacy'), isEmpty);
      expect(calls.where((call) => call.method == 'delete'), isEmpty);
    });

    test('a cancelled install leaves everything as it was', () async {
      setMitm(legacyMitm());
      await migration().generate();
      when(
        () => store.install(any()),
      ).thenThrow(const ProcessException('security', [], 'canceled', 1));
      expect(
        await migration().installAndSwitch(),
        MitmMigrationOutcome.cancelled,
      );
      expect(loaded, isEmpty);
      expect(mitm().coreCa, isNull);
      expect(mitm().trustedFingerprint, _legacyFp);
      expect(container.read(mitmSetupProvider), isNot(contains('signer')));
    });

    test('an untrusted CA is never switched to', () async {
      setMitm(legacyMitm());
      await migration().generate();
      verdict = MitmTrust.untrusted;
      expect(
        await migration().installAndSwitch(),
        MitmMigrationOutcome.untrusted,
      );
      expect(leases, isEmpty);
      expect(stops, 1);
      expect(mitm().coreCa, isNull);
      expect(mitm().pendingCaCertificate?.fingerprint, _pendingFp);
      expect(mitm().trustedFingerprint, _legacyFp);
    });

    test('a refused Core identity changes nothing', () async {
      setMitm(legacyMitm());
      await migration().generate();
      identity = 'none';
      expect(await migration().verify(), MitmMigrationOutcome.coreIdentity);
      expect(loaded, isEmpty);
      expect(mitm().coreCa, isNull);
    });

    test('deleting the Core CA turns decryption off and leaves the legacy '
        'one unused', () async {
      setMitm(legacyMitm());
      await migration().generate();
      await migration().installAndSwitch();
      expect(await container.read(mitmCaProvider.notifier).delete(), isTrue);
      await settle();
      expect(mitm().coreCa, isNull);
      expect(mitm().enable, isFalse);
      expect(container.read(mitmSetupProvider)?['decrypt-tls'], isNot(true));
      expect(passphrases.values, isNot(contains(_pendingFp)));
    });

    test('a delete whose trust removal failed says so', () async {
      setMitm(legacyMitm());
      await migration().generate();
      await migration().installAndSwitch();
      when(
        () => store.remove(any()),
      ).thenThrow(const ProcessException('security', [], 'denied', 1));
      expect(await container.read(mitmCaProvider.notifier).delete(), isFalse);
      expect(mitm().coreCa, isNull);
      expect(mitm().enable, isFalse);
    });

    test('removing the old certificate names the legacy one only', () async {
      setMitm(legacyMitm());
      await migration().generate();
      await migration().installAndSwitch();
      expect(
        (await migration().oldCertificates()).map((ca) => ca.fingerprint),
        [_legacyFp],
      );
      expect(await migration().removeOld(_legacyFp), isTrue);
      final deletes = calls.where((call) => call.method == 'deleteLegacy');
      expect(deletes.single.arguments, {'fingerprint': _legacyFp});
    });

    test(
      'listing, staging and removing the old CA read no private key',
      () async {
        setMitm(legacyMitm());
        await migration().generate();
        await migration().installAndSwitch();
        container.invalidate(mitmLegacyCaProvider);
        expect(
          (await migration().oldCertificates()).map((ca) => ca.fingerprint),
          [_legacyFp],
        );
        expect(await migration().removeOld(_legacyFp), isTrue);
        final methods = calls.map((call) => call.method);
        expect(methods, contains('legacyCertificate'));
        // `certificate` loads the legacy key; only `deleteLegacy` may touch it.
        expect(methods, isNot(contains('certificate')));
        expect(methods.where((m) => m == 'deleteLegacy'), hasLength(1));
      },
    );

    test('an import refused by the Core says why and keeps nothing', () async {
      setMitm(legacyMitm());
      await expectLater(
        migration().import(MitmCaP12('QUJD'), 'wrong'),
        throwsA(
          isA<CoreMethodException>().having(
            (error) => error.details,
            'details',
            {'reason': 'badPassphrase'},
          ),
        ),
      );
      expect(mitm().pendingCaCertificate, isNull);
      expect(passphrases.values, isNot(contains(_pendingFp)));
    });

    test(
      'a switch from one Core CA to another keeps the new one loaded',
      () async {
        passphrases.values[_pendingFp] = 'pending secret';
        setMitm(
          coreMitm().copyWith(
            pendingCaP12: _pendingP12,
            pendingCaCertificate: _cert(_pendingFp, 'Flash pending'),
          ),
        );
        await started();
        stops = 0;
        expect(await migration().verify(), MitmMigrationOutcome.switched);
        await settle();
        expect(stops, 0);
        expect(loaded.map((secret) => secret.fingerprint), [
          _coreFp,
          _pendingFp,
        ]);
        expect(mitm().coreCa?.fingerprint, _pendingFp);
        expect(mitm().retiredCaCertificates.map((ca) => ca.fingerprint), [
          _coreFp,
        ]);
        expect(
          container.read(mitmSetupProvider)!['ca-fingerprint'],
          _pendingFp,
        );
        expect(container.read(mitmSetupProvider)!['signer'], 'core');
      },
    );

    test(
      'the trust row reads ready right after a Core to Core switch',
      () async {
        passphrases.values[_pendingFp] = 'pending secret';
        setMitm(
          coreMitm().copyWith(
            pendingCaP12: _pendingP12,
            pendingCaCertificate: _cert(_pendingFp, 'Flash pending'),
          ),
        );
        await started();
        container.listen(mitmTrustStateProvider, (_, _) {});
        await container.read(mitmTrustStateProvider.future);
        passphrases.deleteGate = Completer<void>();

        final switched = migration().verify();
        await settle();
        final row = container.read(mitmTrustStateProvider);
        passphrases.deleteGate!.complete();

        expect(await switched, MitmMigrationOutcome.switched);
        expect(row.hasError, isFalse);
        await settle();
        expect(
          container.read(mitmTrustStateProvider).value?.trust,
          MitmTrust.ready,
        );
      },
    );

    test(
      'importing the CA in use is refused and keeps its passphrase',
      () async {
        setMitm(coreMitm());
        when(
          () => core.inspectMitmCa(any(), any()),
        ).thenAnswer((_) async => _cert(_coreFp, 'Flash core'));
        await expectLater(
          migration().import(_p12, 'other'),
          throwsA(
            isA<CoreMethodException>().having(
              (error) => error.details,
              'details',
              {'reason': 'inUse'},
            ),
          ),
        );
        expect(passphrases.values[_coreFp], 'core secret');
        expect(mitm().pendingCaCertificate, isNull);
      },
    );

    test('a pending copy of the CA in use is discarded without its '
        'passphrase', () async {
      setMitm(
        coreMitm().copyWith(
          pendingCaP12: _p12,
          pendingCaCertificate: _cert(_coreFp, 'Flash core'),
        ),
      );
      await migration().discard();
      expect(passphrases.values[_coreFp], 'core secret');
    });

    test(
      'switching to a pending copy of the CA in use retires nothing',
      () async {
        setMitm(
          coreMitm().copyWith(
            pendingCaP12: _p12,
            pendingCaCertificate: _cert(_coreFp, 'Flash core'),
          ),
        );
        await started();
        expect(await migration().verify(), MitmMigrationOutcome.switched);
        expect(passphrases.values[_coreFp], 'core secret');
        expect(mitm().retiredCaCertificates, isEmpty);
      },
    );

    test('the CA in use is never offered as the old one', () async {
      legacy = null;
      setMitm(
        coreMitm().copyWith(
          retiredCaCertificates: [_cert(_coreFp, 'Flash core')],
        ),
      );
      expect(await migration().oldCertificates(), isEmpty);
    });

    test('a second switch keeps the CA retired before it listed', () async {
      legacy = null;
      passphrases.values[_pendingFp] = 'pending secret';
      setMitm(
        coreMitm().copyWith(
          pendingCaP12: _pendingP12,
          pendingCaCertificate: _cert(_pendingFp, 'Flash pending'),
          retiredCaCertificates: [_cert('EA:RL:IE:R0', 'Flash earlier')],
        ),
      );
      await started();
      expect(await migration().verify(), MitmMigrationOutcome.switched);
      expect(
        (await migration().oldCertificates()).map((ca) => ca.fingerprint),
        ['EA:RL:IE:R0', _coreFp],
      );
      expect(await migration().removeOld('EA:RL:IE:R0'), isTrue);
      expect(mitm().retiredCaCertificates.map((ca) => ca.fingerprint), [
        _coreFp,
      ]);
      expect(await migration().removeOld('NO:NE'), isFalse);
    });

    test('the legacy CA and a retired Core CA are both listed', () async {
      setMitm(
        coreMitm().copyWith(
          retiredCaCertificates: [_cert('EA:RL:IE:R0', 'Flash earlier')],
        ),
      );
      expect(
        (await migration().oldCertificates()).map((ca) => ca.fingerprint),
        [_legacyFp, 'EA:RL:IE:R0'],
      );
    });

    test('a first CA after a delete drops the pending one', () async {
      legacy = null;
      passphrases.values[_pendingFp] = 'pending secret';
      setMitm(
        coreMitm().copyWith(
          pendingCaP12: _pendingP12,
          pendingCaCertificate: _cert(_pendingFp, 'Flash pending'),
        ),
      );
      expect(await container.read(mitmCaProvider.notifier).delete(), isTrue);
      when(() => core.generateMitmCa()).thenAnswer(
        (_) async => MitmGeneratedCa(
          p12: MitmCaP12('DDDD'),
          passphrase: 'new secret',
          certificate: _cert('DD:DD', 'Flash new'),
        ),
      );

      await migration().generate();

      expect(mitm().coreCa?.fingerprint, 'DD:DD');
      expect(mitm().pendingCaCertificate, isNull);
      expect(mitm().pendingCaP12, isNull);
      expect(passphrases.values, isNot(contains(_pendingFp)));
    });

    test('with no CA at all the first one is in use at once', () async {
      legacy = null;
      setMitm(const Mitm(enable: true, hostname: ['example.com']));
      await migration().generate();
      expect(mitm().coreCa?.fingerprint, _pendingFp);
      expect(mitm().pendingCaCertificate, isNull);
      expect(mitm().trustedFingerprint, isNull);
    });
  });
}
