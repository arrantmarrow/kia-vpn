import 'dart:io';

import '../models/profile.dart';

/// The core's own name lookup is unreliable on some networks and on Android, even though the system resolves names fine,
/// so the server name is turned into an address here and the original name is kept for TLS/Host.
Future<Profile> withServerIp(Profile p) async {
  final host = p.data['host'];
  if (host is! String || host.isEmpty || InternetAddress.tryParse(host) != null) return p;
  for (var i = 0; i < 3; i++) {
    try {
      final r = await InternetAddress.lookup(host).timeout(const Duration(seconds: 6));
      if (r.isEmpty) continue;
      final ip = (r.firstWhere((a) => a.type == InternetAddressType.IPv4, orElse: () => r.first)).address;
      final d = Map<String, dynamic>.from(p.data);
      d['host'] = ip;
      if ('${d['sni'] ?? ''}'.isEmpty) d['sni'] = host;
      if ('${d['wsHost'] ?? ''}'.isEmpty) d['wsHost'] = host;
      return Profile(id: p.id, name: p.name, proto: p.proto, data: d, createdAt: p.createdAt, pingMs: p.pingMs);
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }
  return p;
}
