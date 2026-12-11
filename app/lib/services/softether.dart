import 'dart:async';
import 'dart:io';

import '../models/profile.dart';
import 'parsers.dart';

/// SoftEther VPN Server speaks OpenVPN too ("OpenVPN Clone Server Function"). The user only knows the server, hub, name and
/// password, so the OpenVPN file is built here: the server's own certificate is read from its SSL port and used as the trust anchor.
typedef CertFetcher = Future<String> Function(String host, List<int> ports);

/// PEM certificate the server shows on its SSL ports (443, 992 or 5555). First use pins it for this connection.
Future<String> fetchServerCert(String host, List<int> ports) async {
  Object? last;
  for (final port in ports) {
    try {
      String? pem;
      final s = await SecureSocket.connect(host, port, timeout: const Duration(seconds: 6), onBadCertificate: (c) {
        pem = c.pem;
        return true;
      });
      pem ??= s.peerCertificate?.pem;
      await s.close();
      s.destroy();
      if (pem != null && pem!.isNotEmpty) return pem!;
    } catch (e) {
      last = e;
    }
  }
  throw ParseError('گواهی سرور SoftEther خوانده نشد (پورت ۴۴۳ و ۹۹۲ و ۵۵۵۵ جواب ندادند). آدرس سرور را بررسی کن. ${last ?? ''}'.trim());
}

/// The OpenVPN file for a SoftEther server. [certPem] is the server certificate.
String softEtherOvpn({required String host, required int port, required String transport, required String certPem}) {
  final proto = transport.toLowerCase() == 'tcp' ? 'tcp-client' : 'udp';
  return [
    'client',
    'dev tun',
    'proto $proto',
    'remote $host $port',
    'cipher AES-128-CBC',
    'data-ciphers AES-256-GCM:AES-128-GCM:AES-128-CBC',
    'auth SHA1',
    'resolv-retry infinite',
    'nobind',
    'persist-key',
    'persist-tun',
    'setenv CLIENT_CERT 0',
    'auth-user-pass',
    'verb 3',
    '<ca>',
    certPem.trim(),
    '</ca>',
    '',
  ].join('\n');
}

/// A SoftEther profile (server, hub, name, password) turned into an OpenVPN profile the OpenVPN core can run.
Future<Profile> softEtherToOpenVpn(Profile p, {CertFetcher fetch = fetchServerCert}) async {
  final d = p.data;
  final host = '${d['host'] ?? ''}'.trim();
  if (host.isEmpty) throw ParseError('آدرس سرور SoftEther را وارد کن');
  final port = d['port'] is int ? d['port'] as int : int.tryParse('${d['port']}') ?? 1194;
  final transport = '${d['transport'] ?? 'udp'}';
  final hub = '${d['hub'] ?? ''}'.trim();
  final user = '${d['username'] ?? ''}'.trim();
  final pem = await fetch(host, const [443, 992, 5555]);
  return Profile(
    id: p.id,
    name: p.name,
    proto: p.proto,
    createdAt: p.createdAt,
    pingMs: p.pingMs,
    data: {
      ...d,
      'ovpn': softEtherOvpn(host: host, port: port, transport: transport, certPem: pem),
      // SoftEther picks the virtual hub from the user name: NAME@HUB
      'username': hub.isEmpty || user.contains('@') ? user : '$user@$hub',
    },
  );
}
