import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/strings.dart';
import '../state/app_state.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final c = st.settings;
    final s = S.of(c.locale);
    Widget sw(String key, String hint, bool v, void Function(bool) f) => SwitchListTile(
          value: v,
          onChanged: (x) {
            f(x);
            st.saveSettings();
          },
          title: Text(s.t(key), style: const TextStyle(fontWeight: FontWeight.w700)),
          subtitle: Text(s.t(hint), style: const TextStyle(height: 1.7)),
        );
    Widget head(String key) => Padding(padding: const EdgeInsets.fromLTRB(20, 20, 20, 6), child: Text(s.t(key), style: TextStyle(fontWeight: FontWeight.w800, color: Theme.of(context).colorScheme.primary)));
    return Directionality(
      textDirection: isRtl(c.locale) ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        appBar: AppBar(title: Text(s.t('settings'))),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(children: [
              head('appearance'),
              ListTile(
                title: Text(s.t('theme')),
                trailing: SegmentedButton<ThemeMode>(
                  showSelectedIcon: false,
                  segments: [ButtonSegment(value: ThemeMode.system, label: Text(s.t('themeSystem'))), ButtonSegment(value: ThemeMode.light, label: Text(s.t('themeLight'))), ButtonSegment(value: ThemeMode.dark, label: Text(s.t('themeDark')))],
                  selected: {c.themeMode},
                  onSelectionChanged: (v) {
                    c.themeMode = v.first;
                    st.saveSettings();
                  },
                ),
              ),
              ListTile(
                title: Text(s.t('language')),
                trailing: DropdownButton<String>(
                  value: c.locale,
                  underline: const SizedBox.shrink(),
                  items: [for (final l in languages) DropdownMenuItem(value: l.$1, child: Text(l.$2, style: const TextStyle(fontWeight: FontWeight.w600)))],
                  onChanged: (v) {
                    if (v == null) return;
                    c.locale = v;
                    st.saveSettings();
                  },
                ),
              ),
              head('general'),
              sw('autoStart', 'autoStartHint', c.autoStart, (v) => c.autoStart = v),
              sw('autoConnect', 'autoConnectHint', c.autoConnect, (v) => c.autoConnect = v),
              head('security'),
              sw('killSwitch', 'killSwitchHint', c.killSwitch, (v) => c.killSwitch = v),
              sw('dnsLeak', 'dnsLeakHint', c.dnsLeakProtection, (v) => c.dnsLeakProtection = v),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                child: TextFormField(
                  initialValue: c.dns,
                  textDirection: TextDirection.ltr,
                  decoration: InputDecoration(labelText: s.t('dnsServer')),
                  onChanged: (v) {
                    c.dns = v.trim();
                    st.saveSettings();
                  },
                ),
              ),
              head('about'),
              if (Platform.isAndroid)
                ListTile(
                  title: const Text('گزارش هسته (برای رفع مشکل)'),
                  trailing: const Icon(Icons.article_outlined),
                  onTap: () async {
                    final text = await const MethodChannel('kia/vpn').invokeMethod<String>('readLog') ?? '';
                    if (!context.mounted) return;
                    showDialog<void>(
                      context: context,
                      builder: (_) => AlertDialog(
                        title: const Text('گزارش هسته'),
                        content: SingleChildScrollView(child: SelectableText(text.isEmpty ? 'خالی است. اول وصل شوید و کمی صبر کنید.' : text, textDirection: TextDirection.ltr, style: const TextStyle(fontSize: 11))),
                        actions: [
                          TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: text)), child: const Text('کپی')),
                          TextButton(onPressed: () => Navigator.pop(context), child: const Text('بستن')),
                        ],
                      ),
                    );
                  },
                ),
              ListTile(title: Text(s.t('version')), trailing: const Text('0.4.2', textDirection: TextDirection.ltr)),
              const SizedBox(height: 24),
            ]),
          ),
        ),
      ),
    );
  }
}
