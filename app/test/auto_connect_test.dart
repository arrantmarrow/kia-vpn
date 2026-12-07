import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kia_vpn/models/profile.dart';
import 'package:kia_vpn/models/settings.dart';
import 'package:kia_vpn/services/storage.dart';
import 'package:kia_vpn/services/vpn_engine.dart';
import 'package:kia_vpn/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Fake implements VpnEngine {
  final connected = <String>[];
  final startupCalls = <bool>[];
  @override
  bool get available => true;
  @override
  Stream<EngineEvent> get events => const Stream.empty();
  @override
  Future<void> connect(Profile profile, AppSettings settings) async => connected.add(profile.id);
  @override
  Future<void> disconnect() async {}
  @override
  Future<List<AppInfo>> installedApps() async => const [];
  @override
  Future<int?> ping(Profile profile) async => 50;
  @override
  Future<List<int?>> delays(List<Profile> profiles) async => [for (final _ in profiles) 50];
  @override
  Future<void> applyStartup(AppSettings settings) async => startupCalls.add(settings.autoStart);
}

Profile _p(String id, Proto proto) => Profile(id: id, name: id, proto: proto, data: {'host': 'h', 'port': 1});

Future<(AppState, _Fake)> _make({required bool autoConnect}) async {
  SharedPreferences.setMockInitialValues({});
  final store = Storage(await SharedPreferences.getInstance());
  final fake = _Fake();
  final st = AppState(store, fake);
  st.settings.autoConnect = autoConnect;
  await st.addProfiles([_p('a', Proto.outline), _p('b', Proto.v2ray)]);
  await st.select(st.profiles[1]);
  return (st, fake);
}

void main() {
  test('auto-connect reconnects the last used profile, switching to its tab', () async {
    final (st, fake) = await _make(autoConnect: true);
    await st.autoConnectIfWanted();
    expect(fake.connected, ['b']);
    expect(st.tab, Proto.v2ray);
  });

  test('auto-connect does nothing when the option is off', () async {
    final (st, fake) = await _make(autoConnect: false);
    await st.autoConnectIfWanted();
    expect(fake.connected, isEmpty);
  });

  test('saving settings tells the engine about the start-with-system option', () async {
    final (st, fake) = await _make(autoConnect: false);
    st.settings.autoStart = true;
    await st.saveSettings();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fake.startupCalls, [true]);
  });
}
