import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/format.dart';
import '../core/strings.dart';
import '../core/theme.dart';
import '../models/profile.dart';
import '../models/settings.dart';
import '../services/vpn_engine.dart';
import '../services/windows_engine.dart';
import '../state/app_state.dart';
import 'apps_page.dart';
import 'connect_button.dart';
import 'profile_editor.dart';
import 'settings_page.dart';

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final s = S.of(st.settings.locale);
    final rtl = isRtl(st.settings.locale);
    return Directionality(
      textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 20,
          title: Row(children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(color: Theme.of(context).colorScheme.primary, borderRadius: BorderRadius.circular(10)),
              child: const Icon(Icons.shield_rounded, color: Colors.white, size: 20),
            ),
            const SizedBox(width: 10),
            const Text('Kia VPN', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 20)),
          ]),
          actions: [
            IconButton(
              tooltip: s.t('settings'),
              icon: const Icon(Icons.tune_rounded),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsPage())),
            ),
            const SizedBox(width: 6),
          ],
        ),
        body: SafeArea(
          child: LayoutBuilder(builder: (context, box) {
            // Wide window (desktop): connection on one side, protocols and profiles on the other.
            if (box.maxWidth >= 900) {
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1120),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Expanded(
                        flex: 5,
                        child: ListView(padding: const EdgeInsets.only(bottom: 8), children: const [
                          _Hero(),
                          SizedBox(height: 18),
                          _RoutingCard(),
                        ]),
                      ),
                      const SizedBox(width: 24),
                      Expanded(
                        flex: 6,
                        child: ListView(padding: const EdgeInsets.only(bottom: 8), children: const [
                          _ProtoTabs(),
                          SizedBox(height: 18),
                          _ProfileList(),
                        ]),
                      ),
                    ]),
                  ),
                ),
              );
            }
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                  children: const [
                    _ProtoTabs(),
                    SizedBox(height: 18),
                    _Hero(),
                    SizedBox(height: 18),
                    _RoutingCard(),
                    SizedBox(height: 18),
                    _ProfileList(),
                  ],
                ),
              ),
            );
          }),
        ),
      ),
    );
  }
}

class _ProtoTabs extends StatelessWidget {
  const _ProtoTabs();

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: ProtoInfo.shown.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final p = ProtoInfo.shown[i];
          final sel = st.tab == p;
          final count = st.profiles.where((x) => x.proto == p).length;
          return Semantics(
            button: true,
            selected: sel,
            child: InkWell(
              borderRadius: BorderRadius.circular(22),
              onTap: st.status == VpnStatus.disconnected || st.status == VpnStatus.failed ? () => st.setTab(p) : null,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(horizontal: 16),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: sel ? primary : Theme.of(context).cardTheme.color,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: sel ? primary : Theme.of(context).dividerColor),
                ),
                child: Row(children: [
                  Text(p.title, style: TextStyle(fontWeight: FontWeight.w700, color: sel ? Colors.white : Theme.of(context).colorScheme.onSurface)),
                  if (count > 0) ...[
                    const SizedBox(width: 6),
                    Text('$count', style: TextStyle(fontSize: 12, color: sel ? Colors.white70 : Theme.of(context).hintColor)),
                  ],
                ]),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// A plain message, a strings key, or "sys:<kind>|server|user|password|key" (what to type into the phone's own VPN settings).
String _errorText(S s, String e) {
  if (!e.startsWith('sys:')) return s.t(e);
  final parts = e.substring(4).split('|');
  final kind = parts.first;
  String at(int i) => i < parts.length ? parts[i] : '';
  final lines = [
    s.t(kind == 'pptp' ? 'pptpSystem' : 'l2tpSystem'),
    '',
    '${s.t('server')}: ${at(1)}',
    '${s.t('username')}: ${at(2)}',
    '${s.t('password')}: ${at(3)}',
    if (kind == 'l2tp' && at(4).isNotEmpty) '${s.t('psk')}: ${at(4)}',
  ];
  return lines.join('\n');
}

class _Hero extends StatelessWidget {
  const _Hero();

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final s = S.of(st.settings.locale);
    final p = st.selected;
    final label = switch (st.status) {
      VpnStatus.connected => s.t('connected'),
      VpnStatus.connecting => s.t('connecting'),
      VpnStatus.failed => s.t('failed'),
      VpnStatus.disconnected => p == null ? s.t('noProfile') : s.t('tapToConnect'),
    };
    final color = switch (st.status) {
      VpnStatus.connected => Theme.of(context).colorScheme.primary,
      VpnStatus.failed => Kia.bad,
      _ => Theme.of(context).colorScheme.onSurface,
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
        child: Column(children: [
          ConnectButton(status: st.status, enabled: p != null, onTap: st.toggle),
          const SizedBox(height: 6),
          Text(label, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: color)),
          const SizedBox(height: 4),
          if (st.status == VpnStatus.failed && st.error != null)
            Column(children: [
              SelectableText(_errorText(s, st.error!), textAlign: TextAlign.center, style: const TextStyle(color: Kia.bad, height: 1.7)),
              if (Platform.isWindows && st.error!.contains('ادمین'))
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: FilledButton.icon(
                    icon: const Icon(Icons.admin_panel_settings_outlined, size: 18),
                    label: Text(s.t('adminYes')),
                    onPressed: () async {
                      if (await WindowsEngine.relaunchAsAdmin()) {
                        exit(0);
                      } else if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s.t('adminDenied'))));
                      }
                    },
                  ),
                ),
            ])
          else if (p != null)
            Text('${p.name}  ·  ${p.proto.title}', style: TextStyle(color: Theme.of(context).hintColor)),
          if (p == null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(s.t('noProfileHint', {'proto': st.tab.title}), textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).hintColor, height: 1.7))),
          const SizedBox(height: 16),
          Row(children: [
            _Stat(Icons.arrow_downward_rounded, s.t('download'), st.status == VpnStatus.connected ? fmtSpeed(st.stats.downBps) : '—'),
            _Stat(Icons.arrow_upward_rounded, s.t('upload'), st.status == VpnStatus.connected ? fmtSpeed(st.stats.upBps) : '—'),
            _Stat(Icons.data_usage_rounded, s.t('total'), st.status == VpnStatus.connected ? fmtBytes(st.stats.totalDown + st.stats.totalUp) : '—'),
            _Stat(Icons.timer_outlined, s.t('time'), st.status == VpnStatus.connected ? fmtDuration(st.stats.elapsed) : '—'),
          ]),
        ]),
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat(this.icon, this.label, this.value);
  final IconData icon;
  final String label, value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(children: [
        Icon(icon, size: 18, color: Theme.of(context).hintColor),
        const SizedBox(height: 4),
        Text(value, textDirection: TextDirection.ltr, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
        Text(label, style: TextStyle(fontSize: 11, color: Theme.of(context).hintColor)),
      ]),
    );
  }
}

class _RoutingCard extends StatelessWidget {
  const _RoutingCard();

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final s = S.of(st.settings.locale);
    final locked = st.status == VpnStatus.connected || st.status == VpnStatus.connecting;
    final apps = st.tab.supportsPerApp;
    final mode = apps ? st.settings.routeMode : RouteMode.all;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(s.t('routing'), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<RouteMode>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(value: RouteMode.all, label: Text(s.t('routeAll')), icon: const Icon(Icons.public_rounded, size: 18)),
                ButtonSegment(value: RouteMode.apps, label: Text(s.t('routeApps')), icon: const Icon(Icons.apps_rounded, size: 18), enabled: apps),
              ],
              selected: {mode},
              onSelectionChanged: locked
                  ? null
                  : (v) {
                      st.settings.routeMode = v.first;
                      st.saveSettings();
                    },
            ),
          ),
          const SizedBox(height: 10),
          Text(!apps ? s.t('perAppUnsupported') : (mode == RouteMode.all ? s.t('routeAllHint') : s.t('routeAppsHint')), style: TextStyle(color: Theme.of(context).hintColor, height: 1.7, fontSize: 13)),
          if (mode == RouteMode.apps) ...[
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: locked ? null : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AppsPage())),
              icon: const Icon(Icons.checklist_rounded),
              label: Text(st.settings.selectedApps.isEmpty ? s.t('manageApps') : '${s.t('manageApps')} · ${s.t('appsCount', {'n': '${st.settings.selectedApps.length}'})}'),
            ),
          ],
        ]),
      ),
    );
  }
}

class _ProfileList extends StatelessWidget {
  const _ProfileList();

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final s = S.of(st.settings.locale);
    final list = st.tabProfiles;
    final sel = st.selected;
    final locked = st.status == VpnStatus.connected || st.status == VpnStatus.connecting;
    final groups = <String?, List<Profile>>{};
    for (final p in list) {
      (groups[p.group] ??= []).add(p);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text('${s.t('profiles')} · ${st.tab.title}', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16))),
        if (list.length > 1) TextButton.icon(onPressed: st.pingAll, icon: const Icon(Icons.speed_rounded, size: 18), label: Text(s.t('testPing'))),
      ]),
      const SizedBox(height: 8),
      for (final g in groups.entries) ...[
        if (g.key != null) _GroupHeader(name: g.key!, items: g.value, locked: locked),
        for (final p in g.value) _tile(context, st, s, p, sel, locked),
      ],
      const SizedBox(height: 4),
      FilledButton.icon(
        onPressed: locked ? null : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ProfileEditorPage(proto: st.tab))),
        icon: const Icon(Icons.add_rounded),
        label: Text(s.t('addProfile')),
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
      ),
    ]);
  }

  Widget _tile(BuildContext context, AppState st, S s, Profile p, Profile? sel, bool locked) {
    return
Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Card(
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: locked ? null : () => st.select(p),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Row(children: [
                  Icon(sel?.id == p.id ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded, color: sel?.id == p.id ? Theme.of(context).colorScheme.primary : Theme.of(context).hintColor),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
                      Text(p.server, maxLines: 1, overflow: TextOverflow.ellipsis, textDirection: TextDirection.ltr, style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor)),
                    ]),
                  ),
                  if (p.pingMs == -1) Padding(padding: const EdgeInsetsDirectional.only(end: 6), child: Icon(Icons.block_rounded, size: 16, color: Kia.warn))
                  else if (p.pingMs != null) Padding(padding: const EdgeInsetsDirectional.only(end: 6), child: Text('${p.pingMs} ms', textDirection: TextDirection.ltr, style: TextStyle(fontSize: 12, color: p.pingMs! < 150 ? Theme.of(context).colorScheme.primary : Kia.warn))),
                  IconButton(
                    tooltip: s.t('editProfile'),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    onPressed: locked ? null : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ProfileEditorPage(proto: p.proto, existing: p))),
                  ),
                ]),
              ),
            ),
          ),
        );
  }
}

/// Title of a list (category) of servers with its own "update" and "delete" buttons.
class _GroupHeader extends StatefulWidget {
  const _GroupHeader({required this.name, required this.items, required this.locked});
  final String name;
  final List<Profile> items;
  final bool locked;
  @override
  State<_GroupHeader> createState() => _GroupHeaderState();
}

class _GroupHeaderState extends State<_GroupHeader> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final st = context.read<AppState>();
    final s = S.of(st.settings.locale);
    final canUpdate = widget.items.first.subUrl != null;
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 6),
      child: Row(children: [
        const Icon(Icons.folder_outlined, size: 20),
        const SizedBox(width: 8),
        Expanded(child: Text('${widget.name} · ${widget.items.length}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w800))),
        if (canUpdate)
          _busy
              ? const Padding(padding: EdgeInsets.all(10), child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)))
              : IconButton(
                  tooltip: s.t('updateSub'),
                  icon: const Icon(Icons.sync_rounded, size: 20),
                  onPressed: widget.locked
                      ? null
                      : () async {
                          final messenger = ScaffoldMessenger.of(context);
                          setState(() => _busy = true);
                          try {
                            final n = await st.updateSubscription(widget.items.first);
                            messenger.showSnackBar(SnackBar(content: Text(s.t('subUpdated', {'n': '$n'}))));
                          } catch (e) {
                            messenger.showSnackBar(SnackBar(content: Text('$e')));
                          } finally {
                            if (mounted) setState(() => _busy = false);
                          }
                        },
                ),
        IconButton(
          tooltip: s.t('deleteGroup'),
          icon: const Icon(Icons.delete_outline_rounded, size: 20),
          onPressed: widget.locked
              ? null
              : () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (c) => AlertDialog(
                      content: Text(s.t('confirmDeleteGroup', {'name': widget.name})),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(s.t('cancel'))),
                        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(s.t('delete'))),
                      ],
                    ),
                  );
                  if (ok == true) await st.deleteGroup(widget.name);
                },
        ),
      ]),
    );
  }
}
