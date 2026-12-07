import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/profile.dart';
import 'singbox_config.dart';

/// Real test of every server at once: one temporary sing-box core opens each server and fetches a small page through it.
/// A server whose port answers but which carries no traffic (blocked or throttled on this network) gets null.
/// Returns the time in milliseconds per profile, in the given order. Profiles the core cannot run are null too.
Future<List<int?>> realDelays({
  required String exe,
  required String workDir,
  required List<Profile> profiles,
  String? bindInterface,
  String url = 'https://www.gstatic.com/generate_204',
  Duration timeout = const Duration(seconds: 7),
}) async {
  final out = List<int?>.filled(profiles.length, null);
  final outbounds = <Map<String, dynamic>>[];
  final tags = <int, String>{};
  for (var i = 0; i < profiles.length; i++) {
    final p = profiles[i];
    if (!SingBoxConfig.supports(p)) continue;
    try {
      final o = SingBoxConfig.outbound(p);
      o['tag'] = 't$i';
      if (bindInterface != null) o['bind_interface'] = bindInterface;
      outbounds.add(o);
      tags[i] = 't$i';
    } catch (_) {}
  }
  if (outbounds.isEmpty) return out;

  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  final dir = Directory('$workDir${Platform.pathSeparator}delay')..createSync(recursive: true);
  final cfg = File('${dir.path}${Platform.pathSeparator}config.json');
  cfg.writeAsStringSync(jsonEncode({
    'log': {'level': 'error'},
    'outbounds': [...outbounds, {'type': 'direct', 'tag': 'direct'}],
    'route': {'final': 'direct', 'default_domain_resolver': {'server': 'local'}},
    'dns': {'servers': [{'type': 'local', 'tag': 'local'}]},
    'experimental': {'clash_api': {'external_controller': '127.0.0.1:$port'}},
  }));
  final proc = await Process.start(exe, ['run', '-c', cfg.path, '-D', dir.path], workingDirectory: dir.path);
  proc.stdout.drain<void>();
  proc.stderr.drain<void>();
  final http = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    var ready = false;
    for (var i = 0; i < 30 && !ready; i++) {
      try {
        final r = await (await http.getUrl(Uri.parse('http://127.0.0.1:$port/version'))).close();
        await r.drain<void>();
        ready = r.statusCode == 200;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    if (!ready) return out;
    await Future.wait(tags.entries.map((e) async {
      try {
        final u = Uri.parse('http://127.0.0.1:$port/proxies/${e.value}/delay').replace(queryParameters: {'url': url, 'timeout': '${timeout.inMilliseconds}'});
        final r = await (await http.getUrl(u)).close().timeout(timeout + const Duration(seconds: 3));
        final body = await r.transform(utf8.decoder).join();
        final d = (jsonDecode(body) as Map)['delay'];
        if (r.statusCode == 200 && d is num && d > 0) out[e.key] = d.toInt();
      } catch (_) {}
    }));
  } finally {
    http.close(force: true);
    proc.kill();
  }
  return out;
}
