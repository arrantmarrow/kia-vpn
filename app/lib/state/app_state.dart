import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../models/profile.dart';
import '../models/settings.dart';
import '../services/storage.dart';
import '../services/subscription.dart';
import '../services/vpn_engine.dart';

class AppState extends ChangeNotifier {
  AppState(this._store, this.engine) {
    profiles = _store.loadProfiles();
    settings = _store.loadSettings();
    _sub = engine.events.listen(_onEvent);
  }

  final Storage _store;
  final VpnEngine engine;
  late List<Profile> profiles;
  late AppSettings settings;
  StreamSubscription<EngineEvent>? _sub;

  Proto tab = Proto.outline;
  VpnStatus status = VpnStatus.disconnected;
  VpnStats stats = const VpnStats();
  String? error; // a strings key or a plain message
  String? connectedId;

  List<Profile> get tabProfiles => profiles.where((p) => p.proto == tab).toList();

  Profile? get selected {
    final list = tabProfiles;
    if (list.isEmpty) return null;
    return list.firstWhere((p) => p.id == settings.lastProfileId, orElse: () => list.first);
  }

  void setTab(Proto p) {
    tab = p;
    notifyListeners();
  }

  Future<void> select(Profile p) async {
    settings.lastProfileId = p.id;
    await _store.saveSettings(settings);
    notifyListeners();
  }

  String newId() => '${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(9999)}';

  Future<void> addProfiles(List<Profile> list) async {
    profiles.addAll(list);
    if (list.isNotEmpty) settings.lastProfileId = list.first.id;
    await _store.saveProfiles(profiles);
    await _store.saveSettings(settings);
    notifyListeners();
    if (list.length > 1) unawaited(pingGroup(list, pickBest: true));
  }

  Future<void> updateProfile(Profile p) async {
    await _store.saveProfiles(profiles);
    notifyListeners();
  }

  Future<void> deleteProfile(Profile p) async {
    if (connectedId == p.id && status != VpnStatus.disconnected) await disconnect();
    profiles.removeWhere((x) => x.id == p.id);
    if (settings.lastProfileId == p.id) settings.lastProfileId = null;
    await _store.saveProfiles(profiles);
    await _store.saveSettings(settings);
    notifyListeners();
  }

  Future<void> saveSettings() async {
    await _store.saveSettings(settings);
    unawaited(engine.applyStartup(settings));
    notifyListeners();
  }

  Future<void> toggle() async {
    if (status == VpnStatus.connected || status == VpnStatus.connecting) {
      await disconnect();
      return;
    }
    var p = selected;
    if (p == null) return;
    error = null;
    if (p.pingMs == -1) {
      // The last test said this server does not answer: test again before using it.
      await pingGroup(tabProfiles.where((x) => x.group == p!.group).toList(), pickBest: true);
      p = selected;
      if (p == null || p.pingMs == -1) {
        status = VpnStatus.failed;
        error = 'این سرور پاسخ نمی‌دهد. سرور دیگری انتخاب کنید.';
        notifyListeners();
        return;
      }
    }
    connectedId = p.id;
    status = VpnStatus.connecting;
    notifyListeners();
    try {
      await engine.connect(p, settings);
    } catch (e) {
      status = VpnStatus.failed;
      error = e is StateError ? e.message : (e is UnsupportedError ? '${e.message}' : '$e');
      notifyListeners();
    }
  }

  /// "Connect when the app opens": reconnects the last profile once, unless something is already connecting.
  Future<void> autoConnectIfWanted() async {
    if (!settings.autoConnect || status != VpnStatus.disconnected) return;
    final id = settings.lastProfileId;
    final p = profiles.where((x) => x.id == id).firstOrNull;
    if (p == null || !ProtoInfo.shown.contains(p.proto)) return;
    tab = p.proto;
    notifyListeners();
    await toggle();
  }

  Future<void> disconnect() async {
    await engine.disconnect();
    status = VpnStatus.disconnected;
    stats = const VpnStats();
    notifyListeners();
  }

  /// Downloads the subscription again and replaces the servers of that list (same place in the list, same name kept selected).
  /// Throws ParseError with a readable message when the address does not answer.
  Future<int> updateSubscription(Profile any) async {
    final url = any.subUrl;
    if (url == null) return 0;
    final old = profiles.where((p) => p.subUrl == url && p.proto == any.proto).toList();
    final fresh = await fetchSubscription(url);
    final at = profiles.indexOf(old.first);
    final keepName = old.where((p) => p.id == settings.lastProfileId).map((p) => p.name).firstOrNull;
    profiles.removeWhere((p) => old.contains(p));
    final made = [
      for (final f in fresh) Profile(id: newId(), name: f.name, proto: any.proto, data: f.data, group: any.group, subUrl: url),
    ];
    profiles.insertAll(at.clamp(0, profiles.length), made);
    if (old.any((p) => p.id == settings.lastProfileId)) {
      settings.lastProfileId = (made.where((p) => p.name == keepName).firstOrNull ?? made.first).id;
    }
    await _store.saveProfiles(profiles);
    await _store.saveSettings(settings);
    notifyListeners();
    if (made.length > 1) await pingGroup(made, pickBest: true);
    return made.length;
  }

  /// Removes a whole list (category) from the current tab.
  Future<void> deleteGroup(String group) async {
    final gone = profiles.where((p) => p.proto == tab && p.group == group).toList();
    if (gone.any((p) => p.id == connectedId) && status != VpnStatus.disconnected) await disconnect();
    profiles.removeWhere((p) => gone.contains(p));
    if (gone.any((p) => p.id == settings.lastProfileId)) settings.lastProfileId = null;
    await _store.saveProfiles(profiles);
    await _store.saveSettings(settings);
    notifyListeners();
  }

  /// Tests every server of one list at the same time, puts the fastest at the top and the unreachable ones at the bottom.
  /// pingMs: null = not tested, -1 = no answer.
  Future<void> pingGroup(List<Profile> items, {bool pickBest = false}) async {
    final testable = items.where((p) => p.data['host'] is String && p.data['port'] is int).toList();
    if (testable.isEmpty) return;
    final before = settings.lastProfileId; // the user may choose a server while the test runs
    final res = await engine.delays(testable);
    for (var i = 0; i < testable.length; i++) {
      testable[i].pingMs = res[i] ?? -1;
    }
    notifyListeners();
    final slots = [for (final p in testable) profiles.indexOf(p)]..sort();
    final ranked = [...testable]..sort((a, b) {
        final x = a.pingMs! < 0 ? 1 << 30 : a.pingMs!;
        final y = b.pingMs! < 0 ? 1 << 30 : b.pingMs!;
        return x.compareTo(y);
      });
    for (var i = 0; i < slots.length; i++) {
      profiles[slots[i]] = ranked[i];
    }
    final cur = profiles.where((p) => p.id == settings.lastProfileId).firstOrNull;
    final curDead = cur == null || cur.pingMs == -1;
    if (settings.lastProfileId == before && (pickBest || (testable.contains(cur) && curDead)) && ranked.first.pingMs! >= 0) {
      settings.lastProfileId = ranked.first.id;
      await _store.saveSettings(settings);
    }
    await _store.saveProfiles(profiles);
    notifyListeners();
  }

  Future<void> pingAll() async {
    final groups = <String?, List<Profile>>{};
    for (final p in tabProfiles) {
      (groups[p.group] ??= []).add(p);
    }
    for (final g in groups.values) {
      await pingGroup(g, pickBest: g.any((p) => p.id == settings.lastProfileId));
    }
  }

  void _onEvent(EngineEvent e) {
    status = e.status;
    if (e.stats != null) stats = e.stats!;
    if (e.error != null) error = e.error;
    notifyListeners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}
