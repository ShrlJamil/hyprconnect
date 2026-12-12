//! Per-app notification filter: which apps may mirror their
//! notifications to paired desktops. Reached from the
//! notification row in plugin settings; the filter itself is
//! global, one choice for every desktop, like the stock app's
//! per-app privacy switches kept simple.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../platform/native_bridge.dart';
import '../settings/notification_filter.dart';
import 'app_state.dart';

class NotificationFilterPage extends StatefulWidget {
  final AppState appState;

  const NotificationFilterPage({super.key, required this.appState});

  @override
  State<NotificationFilterPage> createState() => _NotificationFilterPageState();
}

class _NotificationFilterPageState extends State<NotificationFilterPage> {
  String _query = '';
  List<({String package, String label})> _launcherApps = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadApps();
  }

  Future<void> _loadApps() async {
    final apps = await NativeBridge.launcherApps();
    if (!mounted) return;
    setState(() {
      _launcherApps = [
        for (final app in apps)
          if (app['package'] is String)
            (
              package: app['package'] as String,
              label: app['label'] as String? ?? app['package'] as String,
            ),
      ];
      _loading = false;
    });
  }

  /// Launcher apps merged with apps seen sending notifications
  /// (which may have no launcher icon), sorted by label.
  List<({String package, String label})> _allApps() {
    final byPackage = <String, String>{};
    for (final app in _launcherApps) {
      byPackage[app.package] = app.label;
    }
    for (final entry in widget.appState.notificationFilter.seenApps.entries) {
      byPackage.putIfAbsent(entry.key, () => entry.value);
    }
    final apps = [
      for (final entry in byPackage.entries)
        (package: entry.key, label: entry.value),
    ]..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));
    if (_query.isEmpty) return apps;
    final query = _query.toLowerCase();
    return apps
        .where(
          (app) =>
              app.label.toLowerCase().contains(query) ||
              app.package.toLowerCase().contains(query),
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l.notifFilterTitle)),
      body: AnimatedBuilder(
        animation: widget.appState,
        builder: (context, _) {
          final filter = widget.appState.notificationFilter;
          final mode = filter.mode;
          final apps = _allApps();
          return ListView(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  l.notifFilterBody,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              RadioGroup<NotificationFilterMode>(
                groupValue: mode,
                onChanged: (value) {
                  if (value != null) {
                    widget.appState.setNotificationFilterMode(value);
                  }
                },
                child: Column(
                  children: [
                    RadioListTile<NotificationFilterMode>(
                      title: Text(l.notifFilterAll),
                      value: NotificationFilterMode.all,
                    ),
                    RadioListTile<NotificationFilterMode>(
                      title: Text(l.notifFilterBlock),
                      value: NotificationFilterMode.blockSelected,
                    ),
                    RadioListTile<NotificationFilterMode>(
                      title: Text(l.notifFilterAllow),
                      value: NotificationFilterMode.allowSelected,
                    ),
                  ],
                ),
              ),
              const Divider(),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: TextField(
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: l.notifFilterSearch,
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (value) => setState(() => _query = value),
                ),
              ),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (apps.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(l.notifFilterEmpty, textAlign: TextAlign.center),
                )
              else
                for (final app in apps)
                  SwitchListTile(
                    title: Text(app.label),
                    subtitle: Text(app.package),
                    value: filter.isSelected(app.package),
                    onChanged: mode == NotificationFilterMode.all
                        ? null
                        : (selected) {
                            widget.appState.setNotificationFilterSelected(
                              app.package,
                              selected,
                            );
                          },
                  ),
            ],
          );
        },
      ),
    );
  }
}
