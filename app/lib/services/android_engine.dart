import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

import '../models/profile.dart';
import '../models/settings.dart';
import 'dynamic_key.dart';
import 'resolve_host.dart';
import 'parsers.dart';
import 'delay_test.dart';
import 'singbox_config.dart';
import 'vpn_engine.dart';

/// Android: sing-box core + hev-socks5-tunnel inside a VpnService (see android/.../KiaVpnService.kt).
class AndroidEngine implements VpnEngine {
  AndroidEngine() {
    _events.receiveBroadcastStream().listen(_onEvent, onError: (Object e) => _out.add(EngineEvent(VpnStatus.failed, error: '$e')));
  }

  static const _m = MethodChannel('kia/vpn');
  static const _events = EventChannel('kia/vpn/events');
  final _out = StreamController<EngineEvent>.broadcast();

  @override
  bool get available => true;
  @override
  Stream<EngineEvent> get events => _out.stream;

  void _onEvent(dynamic e) {
    final m = Map<String, dynamic>.from(e as Map);
    final st = switch (m['status']) {
      'connecting' => VpnStatus.connecting,
      'connected' => VpnStatus.connected,
      'failed' => VpnStatus.failed,
      _ => VpnStatus.disconnected,
    };
    VpnStats? stats;
    if (m['down'] != null) {
      stats = VpnStats(
        downBps: (m['down'] as num).toInt(),
        upBps: (m['up'] as num).toInt(),
        totalDown: (m['totalDown'] as num).toInt(),
        totalUp: (m['totalUp'] as num).toInt(),
        elapsed: Duration(milliseconds: (m['elapsedMs'] as num).toInt()),
      );
    }
    _out.add(EngineEvent(st, stats: stats, error: m['error'] as String?));
  }

  @override
  Future<void> connect(Profile saved, AppSettings settings) async {
    final Profile profile;
    try {
      profile = await withServerIp(await resolveProfile(saved));
    } on ParseError catch (e) {
      throw StateError(e.message);
    }
    final perApp = settings.routeMode == RouteMode.apps && settings.selectedApps.isNotEmpty;
    final mode = !perApp ? 'all' : (settings.appsInvert ? 'except' : 'only');
    if (profile.proto == Proto.openvpn || profile.proto == Proto.softether) {
      final text = profile.data['ovpn'] as String?;
      if (text == null || text.trim().isEmpty) throw StateError('فایل .ovpn این کانفیگ خالی است');
      try {
        await _m.invokeMethod('connectOpenVpn', {
          'config': text,
          'mode': mode,
          'apps': settings.selectedApps,
          'user': profile.data['username'],
          'pass': profile.data['password'],
          'killSwitch': settings.killSwitch,
          'dnsLeak': settings.dnsLeakProtection,
        });
      } on PlatformException catch (e) {
        throw StateError(e.message ?? e.code);
      }
      return;
    }
    if (profile.proto == Proto.l2tp || profile.proto == Proto.pptp) {
      // Android runs these only from the system's own VPN settings (PPTP only up to Android 11): open them and show what to enter
      final pptp = profile.proto == Proto.pptp;
      final sdk = await _m.invokeMethod<int>('sdkInt') ?? 0;
      if (pptp && sdk >= 31) throw StateError('notOnAndroid');
      try {
        await _m.invokeMethod('openVpnSettings');
      } on PlatformException catch (_) {}
      final d = profile.data;
      throw StateError('sys:${pptp ? 'pptp' : 'l2tp'}|${d['host'] ?? ''}|${d['username'] ?? ''}|${d['password'] ?? ''}|${d['psk'] ?? ''}');
    }
    if (!SingBoxConfig.supports(profile)) {
      throw UnsupportedError('این پروتکل روی اندروید هنوز پشتیبانی نمی‌شود');
    }
    final port = 20000 + Random().nextInt(20000);
    try {
      await _m.invokeMethod('connect', {
        'config': SingBoxConfig.encode(SingBoxConfig.forAndroid(profile, localPort: port, level: 'info')),
        'port': port,
        'mode': mode,
        'apps': settings.selectedApps,
        'dns': settings.dns,
        'killSwitch': settings.killSwitch,
        'dnsLeak': settings.dnsLeakProtection,
        'autoStart': settings.autoStart,
      });
    } on PlatformException catch (e) {
      throw StateError(e.message ?? e.code);
    }
  }

  @override
  Future<void> applyStartup(AppSettings settings) async {
    // the boot receiver reconnects from the request saved at the last connect; turning the option off removes it
    if (!settings.autoStart) {
      try {
        await _m.invokeMethod('autoStartOff');
      } on PlatformException catch (_) {}
    }
  }

  @override
  Future<void> disconnect() async {
    try {
      await _m.invokeMethod('disconnect');
    } on PlatformException catch (_) {}
  }

  @override
  Future<List<AppInfo>> installedApps() async {
    final l = await _m.invokeMethod<List<dynamic>>('apps') ?? [];
    return l.map((e) => AppInfo((e as Map)['id'] as String, e['label'] as String)).toList();
  }

  /// Fetches a small page through every server with a temporary copy of the core (the VPN does not have to be on).
  @override
  Future<List<int?>> delays(List<Profile> profiles) async {
    try {
      final dir = await _m.invokeMethod<String>('nativeLibDir');
      if (dir == null) throw StateError('no dir');
      final r = await realDelays(exe: '$dir/libsingbox.so', workDir: Directory.systemTemp.path, profiles: [for (final p in profiles) await withServerIp(p)]);
      return [for (var i = 0; i < profiles.length; i++) SingBoxConfig.supports(profiles[i]) ? r[i] : await ping(profiles[i])];
    } catch (_) {
      return [for (final p in profiles) await ping(p)];
    }
  }

  @override
  Future<int?> ping(Profile profile) async {
    final host = profile.data['host'] as String?;
    final port = profile.data['port'];
    if (host == null || port is! int) return null;
    final sw = Stopwatch()..start();
    try {
      final s = await Socket.connect(host, port, timeout: const Duration(seconds: 4));
      s.destroy();
      return sw.elapsedMilliseconds;
    } catch (_) {
      return null;
    }
  }
}
