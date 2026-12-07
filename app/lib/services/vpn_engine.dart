import 'dart:async';
import 'dart:math';

import '../models/profile.dart';
import '../models/settings.dart';

enum VpnStatus { disconnected, connecting, connected, failed }

class VpnStats {
  const VpnStats({this.downBps = 0, this.upBps = 0, this.totalDown = 0, this.totalUp = 0, this.elapsed = Duration.zero});
  final int downBps, upBps, totalDown, totalUp;
  final Duration elapsed;
}

class AppInfo {
  const AppInfo(this.id, this.label);
  final String id; // package name on Android, exe path on Windows
  final String label;
}

class EngineEvent {
  const EngineEvent(this.status, {this.stats, this.error});
  final VpnStatus status;
  final VpnStats? stats;
  final String? error;
}

/// What the screens talk to. The Android (VpnService + sing-box) and Windows (service + sing-box/RAS) engines implement this.
abstract class VpnEngine {
  /// False for the interface preview: connecting then shows an honest "core not active" message.
  bool get available;
  Stream<EngineEvent> get events;
  Future<void> connect(Profile profile, AppSettings settings);
  Future<void> disconnect();
  Future<List<AppInfo>> installedApps();
  Future<int?> ping(Profile profile);

  /// Tests all the servers at once, as close to real use as the engine can (null = no traffic passes / no answer).
  Future<List<int?>> delays(List<Profile> profiles);

  /// Makes the system start the app (or reconnect) at boot/login, or stops doing so, as the setting says.
  Future<void> applyStartup(AppSettings settings);
}

/// Used until the native cores are wired in: it never pretends to connect.
class PreviewEngine implements VpnEngine {
  final _c = StreamController<EngineEvent>.broadcast();
  @override
  bool get available => false;
  @override
  Future<void> applyStartup(AppSettings settings) async {}
  @override
  Stream<EngineEvent> get events => _c.stream;

  @override
  Future<void> connect(Profile profile, AppSettings settings) async {
    _c.add(const EngineEvent(VpnStatus.connecting));
    await Future<void>.delayed(const Duration(milliseconds: 900));
    _c.add(const EngineEvent(VpnStatus.failed, error: 'engineMissing'));
  }

  @override
  Future<void> disconnect() async => _c.add(const EngineEvent(VpnStatus.disconnected));

  @override
  Future<List<AppInfo>> installedApps() async => const [
        AppInfo('org.telegram.messenger', 'Telegram'),
        AppInfo('com.whatsapp', 'WhatsApp'),
        AppInfo('com.instagram.android', 'Instagram'),
        AppInfo('com.google.android.youtube', 'YouTube'),
        AppInfo('com.android.chrome', 'Chrome'),
        AppInfo('com.discord', 'Discord'),
        AppInfo('com.spotify.music', 'Spotify'),
        AppInfo('com.twitter.android', 'X'),
      ];

  @override
  Future<int?> ping(Profile profile) async => 40 + Random().nextInt(120);
  @override
  Future<List<int?>> delays(List<Profile> profiles) async => [for (final _ in profiles) 40 + Random().nextInt(120)];
}
