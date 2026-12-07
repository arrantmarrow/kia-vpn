import 'dart:convert';

import '../models/profile.dart';
import '../models/settings.dart';

/// Turns a saved profile into a sing-box configuration. Used by the Android and Windows engines.
/// Supported here: Outline/Shadowsocks, VLESS, VMess, Trojan, Hysteria2.
/// OpenVPN, SoftEther, PPTP and L2TP are not sing-box protocols and are handled by their own engines.
class SingBoxConfig {
  static bool supports(Profile p) => (p.proto == Proto.outline || p.proto == Proto.v2ray) && p.data['dynamic'] == null;

  /// One outbound named "proxy".
  static Map<String, dynamic> outbound(Profile p) {
    final d = p.data;
    final type = '${d['type'] ?? 'shadowsocks'}';
    final base = <String, dynamic>{'tag': 'proxy', 'type': type, 'server': d['host'], 'server_port': d['port']};
    switch (type) {
      case 'shadowsocks':
        return {...base, 'method': d['method'], 'password': d['password']};
      case 'vless':
        return {
          ...base,
          'uuid': d['uuid'],
          if (_s(d['flow']) != null) 'flow': d['flow'],
          ..._tls(d),
          ..._transport(d),
        };
      case 'vmess':
        return {
          ...base,
          'uuid': d['uuid'],
          'security': _s(d['cipher']) ?? 'auto',
          'alter_id': d['alterId'] ?? 0,
          ..._tls(d),
          ..._transport(d),
        };
      case 'trojan':
        return {...base, 'password': d['password'], ..._tls(d), ..._transport(d)};
      case 'hysteria2':
        return {...base, 'password': d['password'], 'tls': _tlsBlock(d, force: true)};
      default:
        throw ArgumentError('پروتکل پشتیبانی نمی‌شود: $type');
    }
  }

  static String? _s(Object? v) {
    final t = v == null ? '' : '$v'.trim();
    return t.isEmpty ? null : t;
  }

  static Map<String, dynamic> _tlsBlock(Map<String, dynamic> d, {bool force = false}) {
    final sec = '${d['security'] ?? 'none'}';
    final on = force || sec == 'tls' || sec == 'reality';
    if (!on) return {'enabled': false};
    return {
      'enabled': true,
      'server_name': _s(d['sni']) ?? _s(d['wsHost']) ?? d['host'],
      if (d['insecure'] == true) 'insecure': true,
      if (_s(d['alpn']) != null) 'alpn': '${d['alpn']}'.split(','),
      if (sec == 'reality' || _s(d['fingerprint']) != null) 'utls': {'enabled': true, 'fingerprint': _s(d['fingerprint']) ?? 'chrome'},
      if (sec == 'reality') 'reality': {'enabled': true, 'public_key': d['publicKey'], if (_s(d['shortId']) != null) 'short_id': d['shortId']},
    };
  }

  static Map<String, dynamic> _tls(Map<String, dynamic> d) {
    final t = _tlsBlock(d);
    return t['enabled'] == true ? {'tls': t} : {};
  }

  /// '/p?ed=2560' -> path '/p' and early-data size 2560. Xray reads `ed=` as the early-data size and never sends it in the URL;
  /// sending it literally makes CDN-fronted servers answer 404 and the connection never carries data.
  static (String, int) splitEarlyData(String? raw) {
    final path = (raw == null || raw.trim().isEmpty) ? '/' : raw.trim();
    final m = RegExp(r'[?&]ed=(\d+)').firstMatch(path);
    if (m == null) return (path, 0);
    var clean = path.replaceFirst(RegExp(r'[?&]ed=\d+'), '');
    if (!clean.contains('?') && clean.contains('&')) clean = clean.replaceFirst('&', '?');
    return (clean.isEmpty ? '/' : clean, int.parse(m.group(1)!));
  }

  static Map<String, dynamic> _transport(Map<String, dynamic> d) {
    switch ('${d['network'] ?? 'tcp'}') {
      case 'ws':
        final (wsPath, wsEd) = splitEarlyData(_s(d['path']));
        return {
          'transport': {
            'type': 'ws',
            'path': wsPath,
            if (_s(d['wsHost']) != null) 'headers': {'Host': d['wsHost']},
            if (wsEd > 0) 'max_early_data': wsEd,
            if (wsEd > 0) 'early_data_header_name': 'Sec-WebSocket-Protocol',
          }
        };
      case 'grpc':
        return {
          'transport': {'type': 'grpc', 'service_name': _s(d['serviceName']) ?? ''}
        };
      case 'httpupgrade':
        return {
          'transport': {
            'type': 'httpupgrade',
            'path': splitEarlyData(_s(d['path'])).$1,
            if (_s(d['wsHost']) != null) 'host': d['wsHost'],
          }
        };
      case 'h2':
      case 'http':
        return {
          'transport': {
            'type': 'http',
            if (_s(d['path']) != null) 'path': d['path'],
            if (_s(d['wsHost']) != null) 'host': [d['wsHost']],
          }
        };
      default:
        return {};
    }
  }

  /// Android: the VPN service owns the TUN device and a tun2socks library forwards it to this local mixed (SOCKS/HTTP) inbound.
  static Map<String, dynamic> forAndroid(Profile p, {required int localPort, String level = 'warn'}) => {
        'log': {'level': level, 'timestamp': true},
        'inbounds': [
          {'type': 'mixed', 'tag': 'in', 'listen': '127.0.0.1', 'listen_port': localPort}
        ],
        'outbounds': [
          outbound(p),
          {'type': 'direct', 'tag': 'direct'}
        ],
        'route': {'final': 'proxy', 'default_domain_resolver': {'server': 'local'}},
        'dns': {
          'servers': [
            {'type': 'local', 'tag': 'local'}
          ]
        },
      };

  /// Windows, system-proxy mode: no admin needed. Only programs that obey the system proxy are covered.
  static Map<String, dynamic> forWindowsProxy(Profile p, {required int localPort}) => forAndroid(p, localPort: localPort);

  /// Windows, TUN mode (needs admin): whole device, or only / except the listed programs.
  static Map<String, dynamic> forWindowsTun(Profile p, AppSettings s) {
    final apps = s.selectedApps.map((e) => e.split(RegExp(r'[\\/]')).last).toList();
    final perApp = s.routeMode == RouteMode.apps && apps.isNotEmpty;
    final rules = <Map<String, dynamic>>[
      {'action': 'sniff'},
      {'protocol': 'dns', 'action': 'hijack-dns'},
      {'ip_is_private': true, 'outbound': 'direct'},
    ];
    var final_ = 'proxy';
    if (perApp && !s.appsInvert) {
      rules.add({'process_name': apps, 'outbound': 'proxy'});
      final_ = 'direct';
    } else if (perApp && s.appsInvert) {
      rules.add({'process_name': apps, 'outbound': 'direct'});
    }
    final dnsAddr = s.dns.trim().isEmpty ? '1.1.1.1' : s.dns.trim();
    return {
      'log': {'level': 'warn', 'timestamp': true},
      'dns': {
        'servers': [
          {'type': 'udp', 'tag': 'remote', 'server': dnsAddr, 'detour': 'proxy'},
          {'type': 'local', 'tag': 'local'}
        ],
        'final': s.dnsLeakProtection ? 'remote' : 'local',
      },
      'inbounds': [
        {'type': 'tun', 'tag': 'tun-in', 'address': ['172.19.0.1/30'], 'auto_route': true, 'strict_route': s.killSwitch, 'stack': 'mixed'}
      ],
      'outbounds': [
        outbound(p),
        {'type': 'direct', 'tag': 'direct'}
      ],
      'route': {'rules': rules, 'final': final_, 'auto_detect_interface': true, 'default_domain_resolver': {'server': 'local'}},
    };
  }

  static String encode(Map<String, dynamic> c) => const JsonEncoder.withIndent('  ').convert(c);
}
