import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/direct_probe.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/test_profiles.dart';

const _testUrl = 'http://delay.test';
const _otherUrl = 'http://other.test';

const _direct = Proxy(name: 'DIRECT', type: 'Direct');
const _node = Proxy(name: 'HK-01', type: 'ss');
const _reject = Proxy(name: 'REJECT', type: 'Reject');

Group _group(String name, {String now = 'HK-01', String? testUrl}) => Group(
  type: GroupType.Selector,
  name: name,
  hidden: false,
  now: now,
  testUrl: testUrl,
  all: const [_node, _direct, _reject],
);

Profile _profile(int id, [Map<String, String> selectedMap = const {}]) =>
    Profile(
      id: id,
      autoUpdateDuration: Duration.zero,
      selectedMap: selectedMap,
    );

class _RecordingProxiesAction extends ProxiesAction {
  _RecordingProxiesAction(this.probes);

  final List<String> probes;

  @override
  Future<void> proxyDelayTest(Proxy proxy, [String? testUrl]) async {
    probes.add('${proxy.name}@$testUrl');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUpAll(() async {
    root = Directory.systemTemp.createTempSync('direct_probe_test');
    await useAppPaths(root);
    loadAppLocalizations(const Locale('en'));
  });

  tearDownAll(() {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      return;
    }
  });

  late List<String> probes;
  late ProviderContainer container;

  ProviderContainer build({
    Duration interval = const Duration(minutes: 5),
    Duration freshness = const Duration(seconds: 60),
  }) {
    probes = [];
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(
          () => TestProfiles([_profile(1), _profile(2)]),
        ),
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        proxiesActionProvider.overrideWith(
          () => _RecordingProxiesAction(probes),
        ),
        directProbeProvider.overrideWith(
          () => DirectProbe(
            interval: interval,
            freshness: freshness,
            debounce: const Duration(milliseconds: 10),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(patchClashConfigProvider.notifier).value =
        const PatchClashConfig(testUrl: _testUrl);
    container.listen(directProbeProvider, (_, _) {});
    return container;
  }

  void setGroups(List<Group> groups) =>
      container.read(groupsProvider.notifier).value = groups;

  void connect() =>
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;

  void settle([int profileId = 1]) {
    final settled = container.read(settledConfigProfileProvider.notifier);
    settled.settle(profileId, settled.epoch);
  }

  void select(String groupName, String proxyName) => container
      .read(profilesActionProvider.notifier)
      .updateCurrentSelectedMap(groupName, proxyName);

  Future<void> settleTimers([int ms = 60]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  test('selecting DIRECT probes it once per test URL', () async {
    build();
    connect();
    setGroups([
      _group('Proxy'),
      _group('China'),
      _group('Other', testUrl: _otherUrl),
    ]);
    settle();
    await settleTimers();
    expect(probes, isEmpty);

    select('Proxy', 'DIRECT');
    select('China', 'DIRECT');
    select('Other', 'DIRECT');
    await settleTimers();

    expect(probes, unorderedEquals(['DIRECT@$_testUrl', 'DIRECT@$_otherUrl']));
  });

  test('a pick the Core reports, as after a tray switch, probes too', () async {
    build();
    connect();
    settle();
    setGroups([_group('Proxy', now: 'DIRECT')]);
    await settleTimers();
    expect(probes, ['DIRECT@$_testUrl']);
  });

  test(
    'selecting DIRECT again within the window probes nothing more',
    () async {
      build();
      connect();
      setGroups([_group('Proxy')]);
      settle();
      for (var i = 0; i < 3; i++) {
        select('Proxy', 'DIRECT');
        await settleTimers();
        select('Proxy', 'HK-01');
        await settleTimers();
      }
      expect(probes, ['DIRECT@$_testUrl']);
    },
  );

  test('REJECT and ordinary nodes are never probed', () async {
    build();
    connect();
    setGroups([_group('Proxy', now: 'REJECT'), _group('Other')]);
    settle();
    await settleTimers();
    expect(probes, isEmpty);
  });

  test('re-tests only while a group picks DIRECT', () async {
    build(
      interval: const Duration(milliseconds: 80),
      freshness: const Duration(milliseconds: 5),
    );
    connect();
    setGroups([_group('Proxy'), _group('China')]);
    settle();
    select('Proxy', 'DIRECT');
    select('China', 'DIRECT');
    await settleTimers(300);
    final whileSelected = probes.length;
    expect(whileSelected, greaterThanOrEqualTo(3));
    expect(probes.toSet(), {'DIRECT@$_testUrl'});

    select('Proxy', 'HK-01');
    select('China', 'HK-01');
    await settleTimers(50);
    final afterDeselect = probes.length;
    await settleTimers(250);
    expect(probes.length, afterDeselect);
    expect(container.read(directProbeProvider), isEmpty);
  });

  test('stops when the Core stops and probes once it is ready again', () async {
    build(
      interval: const Duration(milliseconds: 80),
      freshness: const Duration(milliseconds: 5),
    );
    connect();
    setGroups([_group('Proxy', now: 'DIRECT')]);
    settle();
    await settleTimers(30);
    container.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    final stopped = probes.length;
    await settleTimers(250);
    expect(probes.length, stopped);

    connect();
    await settleTimers(30);
    expect(probes.length, stopped, reason: 'no config has settled yet');
    settle();
    await settleTimers(30);
    expect(probes.length, stopped + 1);
  });

  test('a profile switch stops the probe until its config settles', () async {
    build(
      interval: const Duration(milliseconds: 80),
      freshness: const Duration(milliseconds: 5),
    );
    connect();
    setGroups([_group('Proxy', now: 'DIRECT')]);
    settle();
    await settleTimers(30);
    expect(probes, hasLength(1));

    container.read(currentProfileIdProvider.notifier).value = 2;
    await settleTimers(250);
    expect(probes, hasLength(1));

    settle(2);
    await settleTimers(30);
    expect(probes, hasLength(2));
  });

  test('nothing is probed while a config is still being applied', () async {
    build();
    connect();
    setGroups([_group('Proxy', now: 'DIRECT')]);
    await settleTimers();
    expect(probes, isEmpty);

    final settled = container.read(settledConfigProfileProvider.notifier);
    settled.settle(1, settled.epoch, failed: true);
    await settleTimers();
    expect(probes, isEmpty, reason: 'a failed setup says nothing');

    settle();
    await settleTimers();
    expect(probes, ['DIRECT@$_testUrl']);
  });
}
