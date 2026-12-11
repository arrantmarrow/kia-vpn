import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../models/profile.dart';
import '../models/settings.dart';
import 'dynamic_key.dart';
import 'parsers.dart';
import 'delay_test.dart';
import 'singbox_config.dart';
import 'vpn_engine.dart';

/// Turns the Windows system proxy on and off. Replaceable so tests never touch the real settings.
abstract class SystemProxy {
  Future<void> enable(String hostPort);
  Future<void> restore();
}

/// Writes the current user's Internet Settings (no admin needed) and tells running programs to re-read them.
class RegistrySystemProxy implements SystemProxy {
  String? _oldEnable, _oldServer;

  static const _key = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';

  Future<String?> _query(String name) async {
    final r = await Process.run('reg', ['query', _key, '/v', name]);
    if (r.exitCode != 0) return null;
    final m = RegExp(r'REG_\w+\s+(.*)').firstMatch('${r.stdout}');
    return m?.group(1)?.trim();
  }

  Future<void> _refresh() async {
    const ps = r'''
$sig = '[DllImport("wininet.dll")] public static extern bool InternetSetOption(IntPtr h, int o, IntPtr b, int l);'
$t = Add-Type -MemberDefinition $sig -Name W -Namespace K -PassThru
$t::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0) | Out-Null
$t::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0) | Out-Null
''';
    await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', ps]);
  }

  @override
  Future<void> enable(String hostPort) async {
    _oldEnable ??= await _query('ProxyEnable');
    _oldServer ??= await _query('ProxyServer');
    await Process.run('reg', ['add', _key, '/v', 'ProxyServer', '/t', 'REG_SZ', '/d', hostPort, '/f']);
    await Process.run('reg', ['add', _key, '/v', 'ProxyEnable', '/t', 'REG_DWORD', '/d', '1', '/f']);
    await _refresh();
  }

  @override
  Future<void> restore() async {
    final on = _oldEnable == '0x1';
    await Process.run('reg', ['add', _key, '/v', 'ProxyEnable', '/t', 'REG_DWORD', '/d', on ? '1' : '0', '/f']);
    if (_oldServer != null) {
      await Process.run('reg', ['add', _key, '/v', 'ProxyServer', '/t', 'REG_SZ', '/d', _oldServer!, '/f']);
    } else {
      await Process.run('reg', ['delete', _key, '/v', 'ProxyServer', '/f']);
    }
    _oldEnable = null;
    _oldServer = null;
    await _refresh();
  }
}

/// Windows: runs sing-box.exe.
///  * Not administrator, "all traffic" without kill switch -> system-proxy mode (programs that obey the system proxy).
///  * Administrator (installed version), selected programs or kill switch -> TUN mode (Wintun), the whole device.
class WindowsEngine implements VpnEngine {
  WindowsEngine({String? singBoxPath, SystemProxy? proxy, String? dataDir})
      : _proxy = proxy ?? RegistrySystemProxy(),
        _dataDir = dataDir ?? '${Platform.environment['APPDATA'] ?? Directory.systemTemp.path}\\KiaVPN',
        _exe = singBoxPath {
    Directory(_dataDir).createSync(recursive: true);
  }

  final SystemProxy _proxy;
  final String _dataDir;
  final String? _exe;
  final _out = StreamController<EngineEvent>.broadcast();

  Process? _proc;
  Timer? _poll;
  bool _stopping = false;
  bool _usedProxy = false;
  final _tail = <String>[];
  DateTime? _since;
  int _lastDown = 0, _lastUp = 0;

  @override
  bool get available => true;
  @override
  Stream<EngineEvent> get events => _out.stream;

  String get _logPath => '$_dataDir\\singbox.log';

  String? _findExe() {
    if (_exe != null) return File(_exe).existsSync() ? _exe : null;
    final here = File(Platform.resolvedExecutable).parent.path;
    for (final p in ['$here\\core\\sing-box.exe', '$here\\sing-box.exe', '$_dataDir\\sing-box.exe']) {
      if (File(p).existsSync()) return p;
    }
    return null;
  }

  static Future<bool> isAdmin() async => (await Process.run('net', ['session'])).exitCode == 0;

  /// Starts the app again with full rights and returns true when that worked (the caller then closes this copy).
  /// The installed launcher task does it without any prompt; otherwise Windows shows its one confirmation window.
  static Future<bool> relaunchAsAdmin() async {
    final task = await Process.run('schtasks', ['/query', '/tn', 'Kia VPN']);
    if (task.exitCode == 0) return (await Process.run('schtasks', ['/run', '/tn', 'Kia VPN'])).exitCode == 0;
    final exe = Platform.resolvedExecutable.replaceAll("'", "''");
    final r = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', "Start-Process -FilePath '$exe' -Verb RunAs"]);
    return r.exitCode == 0;
  }

  static bool needsTun(AppSettings s) => (s.routeMode == RouteMode.apps && s.selectedApps.isNotEmpty) || s.killSwitch;

  Future<int> _freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final p = s.port;
    await s.close();
    return p;
  }

  @override
  Future<void> connect(Profile saved, AppSettings settings) async {
    await disconnect();
    _out.add(const EngineEvent(VpnStatus.connecting));
    try {
      if (saved.proto == Proto.pptp || saved.proto == Proto.l2tp) {
        await _connectRas(saved);
        return;
      }
      if (saved.proto == Proto.openvpn || saved.proto == Proto.softether) {
        Profile ovpn;
        try {
          ovpn = await resolveProfile(saved); // SoftEther: builds the .ovpn from server/hub/user
        } on ParseError catch (e) {
          throw StateError(e.message);
        }
        await _connectOpenVpn(ovpn);
        return;
      }
      final exe = _findExe();
      if (exe == null) throw StateError('فایل sing-box.exe پیدا نشد. برنامه را دوباره نصب کن.');
      Profile profile;
      try {
        profile = await resolveProfile(saved);
      } on ParseError catch (e) {
        throw StateError(e.message);
      }
      if (!SingBoxConfig.supports(profile)) throw StateError('این پروتکل روی ویندوز هنوز پشتیبانی نمی‌شود.');
      profile = await _withServerIp(profile);

      final admin = await isAdmin();
      // With administrator rights the whole device goes through the tunnel (Telegram and other programs that ignore the
      // Windows proxy work too). Without them only programs that obey the system proxy are covered.
      final tun = needsTun(settings) || admin;
      if (needsTun(settings) && !admin) {
        throw StateError('انتخاب برنامه‌ها و کیل‌سوییچ به دسترسی ادمین نیاز دارد (کارت شبکه‌ی مجازی). دکمه‌ی «باز شدن با ادمین» را بزن، یا حالت «همه‌ی ترافیک» را انتخاب کن.');
      }
      final apiPort = await _freePort();
      final localPort = tun ? 0 : await _freePort();
      final cfg = tun ? SingBoxConfig.forWindowsTun(profile, settings) : SingBoxConfig.forWindowsProxy(profile, localPort: localPort);
      // Reach the server over the real network card, not through another VPN that may be running on this PC
      // (such a tunnel can loop back to the same server and the connection then hangs).
      final nic = await _physicalInterface();
      if (nic != null) {
        for (final o in cfg['outbounds'] as List) {
          if (o is Map && o['tag'] == 'proxy') o['bind_interface'] = nic;
        }
      }
      cfg['experimental'] = {
        'clash_api': {'external_controller': '127.0.0.1:$apiPort'}
      };
      final cfgPath = '$_dataDir\\config.json';
      File(cfgPath).writeAsStringSync(SingBoxConfig.encode(cfg));

      _stopping = false;
      _tail.clear();
      final proc = await Process.start(exe, ['run', '-c', cfgPath, '-D', _dataDir], workingDirectory: _dataDir);
      _proc = proc;
      final log = File(_logPath).openWrite();
      void onLine(String l) {
        log.writeln(l);
        _tail.add(l);
        if (_tail.length > 12) _tail.removeAt(0);
      }

      proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
      proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
      unawaited(proc.exitCode.then((code) async {
        await log.close();
        if (!identical(_proc, proc)) return;
        _poll?.cancel();
        if (_usedProxy) await _proxy.restore();
        _usedProxy = false;
        _proc = null;
        if (!_stopping) {
          _out.add(EngineEvent(VpnStatus.failed, error: 'هسته متوقف شد (کد $code). ${_tail.where((e) => e.contains('ERROR') || e.contains('FATAL')).join(' ')}'.trim()));
        }
      }));

      if (!await _waitReady(apiPort)) {
        final why = _tail.isEmpty ? '' : _tail.last;
        await disconnect();
        throw StateError('هسته بالا نیامد. $why');
      }
      if (!tun) {
        await _proxy.enable('127.0.0.1:$localPort');
        _usedProxy = true;
      }
      _since = DateTime.now();
      _lastDown = _lastUp = 0;
      _out.add(const EngineEvent(VpnStatus.connected));
      _poll = Timer.periodic(const Duration(seconds: 1), (_) => _tick(apiPort));
    } catch (e) {
      _out.add(EngineEvent(VpnStatus.failed, error: e is StateError ? e.message : '$e'));
      rethrow;
    }
  }

  /// Name of the physical network card that has the default gateway (Wi-Fi or Ethernet), or null when unknown.
  Future<String?> _physicalInterface() async {
    const ps = r'''
Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' -and $_.NetAdapter.HardwareInterface } |
  Sort-Object { $_.IPv4DefaultGateway.RouteMetric } | Select-Object -First 1 -ExpandProperty InterfaceAlias
''';
    try {
      final r = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', ps], stdoutEncoding: utf8).timeout(const Duration(seconds: 8));
      final n = '${r.stdout}'.trim();
      return r.exitCode == 0 && n.isNotEmpty ? n.split(RegExp(r'[\r\n]+')).first.trim() : null;
    } catch (_) {
      return null;
    }
  }

  /// The core's own name lookup times out on some networks even though Windows resolves names fine,
  /// so the server name is turned into an address here and the original name is kept for TLS/Host.
  Future<Profile> _withServerIp(Profile p) async {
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

  // ---- OpenVPN (and SoftEther through its OpenVPN mode): the OpenVPN program installed on this PC, its virtual network card, needs admin ----

  Socket? _mgmt;

  /// The OpenVPN program installed by the Kia VPN installer (or by OpenVPN's own installer).
  String? _findOpenVpn() {
    final pf = [Platform.environment['ProgramFiles'], Platform.environment['ProgramW6432'], r'C:\Program Files'];
    for (final base in pf.whereType<String>()) {
      final p = base + r'\OpenVPN\bin\openvpn.exe';
      if (File(p).existsSync()) return p;
    }
    return null;
  }

  /// First use on a PC without OpenVPN: installs the official package that ships next to the app, silently.
  Future<String> _installOpenVpn() async {
    final deps = Directory('${File(Platform.resolvedExecutable).parent.path}\\deps');
    final msi = deps.existsSync()
        ? deps.listSync().whereType<File>().where((f) => f.path.toLowerCase().endsWith('.msi') && f.path.contains('OpenVPN')).firstOrNull
        : null;
    if (msi == null) throw StateError('OpenVPN نصب نیست و فایل نصب آن کنار برنامه پیدا نشد. Kia VPN را دوباره نصب کن.');
    final r = await Process.run('msiexec', ['/i', msi.path, '/qn', '/norestart', 'ADDLOCAL=OpenVPN,Drivers.TAPWindows6,Drivers.OvpnDco']);
    final exe = _findOpenVpn();
    // 3010 = installed, Windows asks for a restart later.
    if ((r.exitCode != 0 && r.exitCode != 3010) || exe == null) throw StateError('نصب خودکار OpenVPN انجام نشد (کد ${r.exitCode}).');
    return exe;
  }

  static const _adapter = 'Kia VPN';

  /// Our own virtual network card. Without it OpenVPN grabs the first free TAP card, which may belong to another VPN
  /// program (Outline, for one) and cuts that program off.
  Future<void> _ensureAdapter(String openVpnExe) async {
    final tapctl = '${File(openVpnExe).parent.path}\\tapctl.exe';
    final list = await Process.run(tapctl, ['list']);
    if (RegExp('\\t$_adapter\\s*\$', multiLine: true).hasMatch('${list.stdout}')) return;
    final r = await Process.run(tapctl, ['create', '--name', _adapter, '--hwid', r'root\tap0901']);
    if (r.exitCode != 0) throw StateError('ساخت کارت شبکه‌ی مجازی انجام نشد (کد ${r.exitCode}).');
  }

  Future<void> _connectOpenVpn(Profile p) async {
    if (!await isAdmin()) throw StateError('OpenVPN به دسترسی ادمین نیاز دارد (کارت شبکه‌ی مجازی). دکمه‌ی «باز شدن با ادمین» را بزن.');
    final exe = _findOpenVpn() ?? await _installOpenVpn();
    final text = p.data['ovpn'] as String?;
    if (text == null || text.trim().isEmpty) throw StateError('فایل .ovpn این کانفیگ خالی است.');
    final cfg = '$_dataDir\\kia.ovpn';
    File(cfg).writeAsStringSync(text);
    final args = <String>['--config', cfg, '--cd', _dataDir];
    final user = '${p.data['username'] ?? ''}';
    final authPath = '$_dataDir\\auth.txt';
    if (user.isNotEmpty) {
      File(authPath).writeAsStringSync('$user\n${p.data['password'] ?? ''}\n');
      args.addAll(['--auth-user-pass', authPath]);
    }
    final mgmtPort = await _freePort();
    args.addAll(['--management', '127.0.0.1', '$mgmtPort', '--verb', '3']);
    await _ensureAdapter(exe);
    args.addAll(['--dev-node', _adapter, '--disable-dco']);
    final log = File('$_dataDir\\openvpn.log')..writeAsStringSync('');

    _stopping = false;
    _tail.clear();
    final proc = await Process.start(exe, args, workingDirectory: _dataDir);
    _proc = proc;
    final up = Completer<String?>(); // null = connected, otherwise the reason it failed
    void onLine(String l) {
      log.writeAsStringSync('$l\n', mode: FileMode.append);
      _tail.add(l);
      if (_tail.length > 12) _tail.removeAt(0);
      if (l.contains('Initialization Sequence Completed') && !up.isCompleted) up.complete(null);
      if (l.contains('AUTH_FAILED') && !up.isCompleted) up.complete('نام کاربری یا رمز درست نیست، یا گواهی پذیرفته نشد.');
    }

    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
    proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
    unawaited(proc.exitCode.then((code) {
      if (File(authPath).existsSync()) File(authPath).deleteSync();
      if (!up.isCompleted) up.complete('OpenVPN بسته شد (کد $code). ${_tail.isEmpty ? '' : _tail.last}');
      if (!identical(_proc, proc)) return;
      _poll?.cancel();
      _mgmt?.destroy();
      _mgmt = null;
      _proc = null;
      if (!_stopping) _out.add(EngineEvent(VpnStatus.failed, error: 'اتصال OpenVPN قطع شد (کد $code). ${_tail.isEmpty ? '' : _tail.last}'.trim()));
    }));

    final why = await up.future.timeout(const Duration(seconds: 60), onTimeout: () => 'اتصال OpenVPN زمان‌بر شد. سرور یا شبکه را بررسی کن.');
    if (why != null) {
      await disconnect();
      throw StateError(why);
    }
    _since = DateTime.now();
    _lastDown = _lastUp = 0;
    _out.add(const EngineEvent(VpnStatus.connected));
    unawaited(_watchBytes(mgmtPort));
  }

  /// Traffic counters from OpenVPN's local management port.
  Future<void> _watchBytes(int port) async {
    try {
      final s = await Socket.connect('127.0.0.1', port, timeout: const Duration(seconds: 3));
      _mgmt = s;
      s.write('bytecount 1\r\n');
      s.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
        final m = RegExp(r'>BYTECOUNT:(\d+),(\d+)').firstMatch(l);
        if (m == null) return;
        final down = int.parse(m.group(1)!), up = int.parse(m.group(2)!);
        _out.add(EngineEvent(VpnStatus.connected,
            stats: VpnStats(
              downBps: max(0, down - _lastDown),
              upBps: max(0, up - _lastUp),
              totalDown: down,
              totalUp: up,
              elapsed: DateTime.now().difference(_since ?? DateTime.now()),
            )));
        _lastDown = down;
        _lastUp = up;
      }, onError: (_) {});
    } catch (_) {
      // no counters, the tunnel itself still works
    }
  }

  // ---- PPTP and L2TP/IPsec: the VPN client that is built into Windows (no extra program, no admin needed) ----

  static const _rasName = 'KiaVPN';
  bool _ras = false;

  static String _q(String v) => v.replaceAll("'", "''");

  Future<void> _connectRas(Profile p) async {
    final d = p.data;
    final host = '${d['host'] ?? ''}'.trim();
    final user = '${d['username'] ?? ''}';
    final pass = '${d['password'] ?? ''}';
    if (host.isEmpty || user.isEmpty) throw StateError('آدرس سرور و نام کاربری را وارد کن.');
    final l2tp = p.proto == Proto.l2tp;
    final psk = '${d['psk'] ?? ''}';
    final enc = d['mppe'] == false ? 'Optional' : 'Required';
    final script = "\$ErrorActionPreference = 'Stop'\n"
        "Remove-VpnConnection -Name '$_rasName' -Force -ErrorAction SilentlyContinue\n"
        "Add-VpnConnection -Name '$_rasName' -ServerAddress '${_q(host)}' -TunnelType ${l2tp ? 'L2tp' : 'Pptp'} "
        "${l2tp && psk.isNotEmpty ? "-L2tpPsk '${_q(psk)}' " : ''}"
        "-EncryptionLevel ${l2tp ? 'Optional' : enc} -AuthenticationMethod MsChapv2 -SplitTunneling:\$false -RememberCredential:\$false -Force";
    final add = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', script], stdoutEncoding: utf8, stderrEncoding: utf8);
    if (add.exitCode != 0) throw StateError('ساخت اتصال در ویندوز انجام نشد: ${'${add.stderr}'.trim()}');
    final dial = await Process.run('rasdial', [_rasName, user, pass], stdoutEncoding: systemEncoding);
    if (dial.exitCode != 0) {
      await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', "Remove-VpnConnection -Name '$_rasName' -Force -ErrorAction SilentlyContinue"]);
      throw StateError('اتصال برقرار نشد (کد ${dial.exitCode}). نام کاربری، رمز و آدرس سرور را بررسی کن.');
    }
    _ras = true;
    _since = DateTime.now();
    _lastDown = _lastUp = 0;
    _out.add(const EngineEvent(VpnStatus.connected));
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _tickRas());
  }

  Future<void> _tickRas() async {
    try {
      final r = await Process.run('powershell', [
        '-NoProfile', '-NonInteractive', '-Command',
        "\$s = Get-NetAdapterStatistics -Name '$_rasName' -ErrorAction SilentlyContinue; if (\$s) { '{0} {1}' -f \$s.ReceivedBytes, \$s.SentBytes }"
      ]);
      final parts = '${r.stdout}'.trim().split(' ');
      if (parts.length != 2) return;
      final down = int.tryParse(parts[0]) ?? 0, up = int.tryParse(parts[1]) ?? 0;
      _out.add(EngineEvent(VpnStatus.connected,
          stats: VpnStats(
            downBps: max(0, down - _lastDown) ~/ 2,
            upBps: max(0, up - _lastUp) ~/ 2,
            totalDown: down,
            totalUp: up,
            elapsed: DateTime.now().difference(_since ?? DateTime.now()),
          )));
      _lastDown = down;
      _lastUp = up;
    } catch (_) {}
  }

  Future<bool> _waitReady(int apiPort) async {
    for (var i = 0; i < 40; i++) {
      if (_proc == null) return false;
      try {
        final s = await Socket.connect('127.0.0.1', apiPort, timeout: const Duration(milliseconds: 300));
        s.destroy();
        return true;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    return false;
  }

  Future<void> _tick(int apiPort) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final req = await c.getUrl(Uri.parse('http://127.0.0.1:$apiPort/connections'));
      final res = await req.close();
      final j = jsonDecode(await res.transform(utf8.decoder).join()) as Map<String, dynamic>;
      final down = (j['downloadTotal'] as num?)?.toInt() ?? 0;
      final up = (j['uploadTotal'] as num?)?.toInt() ?? 0;
      _out.add(EngineEvent(VpnStatus.connected,
          stats: VpnStats(
            downBps: max(0, down - _lastDown),
            upBps: max(0, up - _lastUp),
            totalDown: down,
            totalUp: up,
            elapsed: DateTime.now().difference(_since ?? DateTime.now()),
          )));
      _lastDown = down;
      _lastUp = up;
    } catch (_) {
      // the core is shutting down or busy; the next tick tries again
    } finally {
      c.close(force: true);
    }
  }

  /// Starts the app when the user signs in to Windows. Uses the installed launcher task (full rights, no prompt) when there is one.
  @override
  Future<void> applyStartup(AppSettings settings) async {
    const key = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
    if (!settings.autoStart) {
      await Process.run('reg', ['delete', key, '/v', 'KiaVPN', '/f']);
      return;
    }
    final task = await Process.run('schtasks', ['/query', '/tn', 'Kia VPN']);
    final cmd = task.exitCode == 0 ? 'schtasks /run /tn "Kia VPN"' : '"${Platform.resolvedExecutable}"';
    await Process.run('reg', ['add', key, '/v', 'KiaVPN', '/t', 'REG_SZ', '/d', cmd, '/f']);
  }

  @override
  Future<void> disconnect() async {
    _poll?.cancel();
    _mgmt?.destroy();
    _mgmt = null;
    if (_ras) {
      _ras = false;
      await Process.run('rasdial', [_rasName, '/disconnect']);
      await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', "Remove-VpnConnection -Name '$_rasName' -Force -ErrorAction SilentlyContinue"]);
    }
    final p = _proc;
    if (p != null) {
      _stopping = true;
      _proc = null;
      p.kill();
      await p.exitCode.timeout(const Duration(seconds: 4), onTimeout: () {
        Process.run('taskkill', ['/PID', '${p.pid}', '/T', '/F']);
        return -1;
      });
    }
    if (_usedProxy) {
      await _proxy.restore();
      _usedProxy = false;
    }
    _out.add(const EngineEvent(VpnStatus.disconnected));
  }

  /// Programs found in the Start menu (name + exe path), the list the user picks from.
  @override
  Future<List<AppInfo>> installedApps() async {
    const ps = r'''
$dirs = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs")
$sh = New-Object -ComObject WScript.Shell
Get-ChildItem $dirs -Recurse -Filter *.lnk -ErrorAction SilentlyContinue | ForEach-Object {
  $t = $sh.CreateShortcut($_.FullName).TargetPath
  if ($t -and $t.ToLower().EndsWith('.exe') -and (Test-Path $t)) { [pscustomobject]@{ n = $_.BaseName; p = $t } }
} | ConvertTo-Json -Compress
''';
    final r = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', ps], stdoutEncoding: utf8);
    if (r.exitCode != 0 || '${r.stdout}'.trim().isEmpty) return const [];
    final d = jsonDecode('${r.stdout}');
    final list = d is List ? d : [d];
    final seen = <String>{};
    final out = <AppInfo>[];
    for (final e in list) {
      final p = '${e['p']}';
      final n = '${e['n']}';
      if (n.toLowerCase().contains('uninstall') || !seen.add(p.toLowerCase())) continue;
      out.add(AppInfo(p, n));
    }
    out.sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));
    return out;
  }

  /// Fetches a small page through every server (same network card the connection will use). Null = nothing passes.
  @override
  Future<List<int?>> delays(List<Profile> profiles) async {
    final exe = _findExe();
    if (exe == null) return [for (final p in profiles) await ping(p)];
    try {
      final nic = await _physicalInterface();
      final prepared = [for (final p in profiles) SingBoxConfig.supports(p) ? await _withServerIp(p) : p];
      final r = await realDelays(exe: exe, workDir: _dataDir, profiles: prepared, bindInterface: nic);
      return [for (var i = 0; i < profiles.length; i++) SingBoxConfig.supports(profiles[i]) ? r[i] : await ping(profiles[i])];
    } catch (_) {
      return [for (final p in profiles) await ping(p)];
    }
  }

  /// Time to open a TCP connection to the server, in milliseconds. Null when it cannot be reached.
  @override
  Future<int?> ping(Profile profile) async {
    final host = profile.data['host'] as String?;
    final port = profile.data['port'];
    if (host == null || port is! int) return null;
    final t = Stopwatch()..start();
    try {
      final s = await Socket.connect(host, port, timeout: const Duration(seconds: 4));
      s.destroy();
      return t.elapsedMilliseconds;
    } catch (_) {
      return null;
    }
  }
}
