import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kia_vpn/services/parsers.dart';
import 'package:kia_vpn/services/singbox_config.dart';
import 'package:kia_vpn/models/profile.dart';

Map<String, dynamic> vless(String addr, Map<String, dynamic> st, {String enc = 'none'}) => {
      'remarks': 'DE [x]',
      'outbounds': [
        {
          'tag': 'proxy',
          'protocol': 'vless',
          'settings': {
            'vnext': [
              {'address': addr, 'port': 443, 'users': [{'id': '22222222-2222-2222-2222-222222222222', 'encryption': enc}]}
            ]
          },
          'streamSettings': st,
        },
        {'protocol': 'freedom'},
      ],
    };

void main() {
  final info = {
    'remarks': '31 GB / 150 GB',
    'outbounds': [
      {'protocol': 'shadowsocks', 'settings': {'servers': [{'address': '127.0.0.1', 'port': 80, 'method': 'aes-128-gcm', 'password': 'p'}]}, 'streamSettings': {'network': 'tcp'}}
    ]
  };
  final cdn = vless('1.2.3.4', {
    'network': 'httpupgrade',
    'security': 'tls',
    'tlsSettings': {'fingerprint': 'unsafe', 'serverName': 'a.example'},
    'httpupgradeSettings': {'host': 'h.example', 'path': '/p?ed=2560'},
  });
  final rea = vless('5.6.7.8', {
    'network': 'grpc',
    'security': 'reality',
    'realitySettings': {'serverName': 'r.example', 'publicKey': 'PUB', 'shortId': 'ab', 'fingerprint': 'chrome'},
    'grpcSettings': {'serviceName': 'svc'},
  });
  final pq = vless('9.9.9.9', {'network': 'tcp'}, enc: 'mlkem768x25519plus.native.0rtt.xyz');

  test('Xray JSON subscription: usable servers kept, junk skipped', () {
    final list = parseSubscription(jsonEncode([info, cdn, rea, pq]));
    expect(list.length, 2);
    expect(list[0].name, 'DE [x]');
    expect(list[0].data['network'], 'httpupgrade');
    expect(list[0].data['sni'], 'a.example');
    expect(list[0].data['wsHost'], 'h.example');
    expect(list[0].data['path'], '/p?ed=2560');
    expect(list[0].data.containsKey('fingerprint'), false); // "unsafe" is not a valid fingerprint
    expect(list[1].data['security'], 'reality');
    expect(list[1].data['serviceName'], 'svc');
    expect(list[1].data['publicKey'], 'PUB');
  });

  test('httpupgrade becomes a sing-box transport', () {
    final p = parseSubscription(jsonEncode([cdn])).first;
    final out = SingBoxConfig.outbound(Profile(id: '1', name: p.name, proto: Proto.v2ray, data: p.data));
    expect(out['transport'], {'type': 'httpupgrade', 'path': '/p', 'host': 'h.example'});
  });

  test('early-data size in the path is not sent to the server', () {
    expect(SingBoxConfig.splitEarlyData('/p?ed=2560'), ('/p', 2560));
    expect(SingBoxConfig.splitEarlyData('/p?x=1&ed=2048'), ('/p?x=1', 2048));
    expect(SingBoxConfig.splitEarlyData('/p?ed=2048&x=1'), ('/p?x=1', 2048));
    expect(SingBoxConfig.splitEarlyData(null), ('/', 0));
    final ws = SingBoxConfig.outbound(Profile(id: '2', name: 'w', proto: Proto.v2ray, data: {'type': 'vless', 'host': 'h', 'port': 443, 'uuid': 'u', 'network': 'ws', 'path': '/w?ed=2048', 'security': 'tls'}));
    expect(ws['transport'], {'type': 'ws', 'path': '/w', 'max_early_data': 2048, 'early_data_header_name': 'Sec-WebSocket-Protocol'});
  });
}
