//! Plugin settings page (menu titik tiga > Pengesetan plugin): the
//! per-device on/off switches for the 11 plugins, in the daemon's
//! PLUGIN_NAMES order. Switching a plugin off greys out its tile on
//! the device page and drops its packet types from the capabilities
//! this phone advertises to that device on the next connection.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../platform/native_bridge.dart';
import '../settings/plugin_settings.dart';
import 'app_state.dart';
import 'notification_filter_page.dart';
import 'plugin_text.dart';

class PluginSettingsPage extends StatelessWidget {
  final AppState appState;
  final DeviceListEntry entry;

  const PluginSettingsPage({
    super.key,
    required this.appState,
    required this.entry,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.pluginSettingsTitle)),
      body: AnimatedBuilder(
        animation: appState,
        builder: (context, _) {
          final settings = appState.pluginSettings;
          return ListView(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  context.l10n.pluginSettingsHeader(
                    entry.name.isEmpty ? entry.deviceId : entry.name,
                  ),
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              for (final plugin in pluginCatalog) ...[
                SwitchListTile(
                  title: Text(pluginTitle(context.l10n, plugin.id)),
                  subtitle: Text(pluginDescription(context.l10n, plugin.id)),
                  value: settings.isEnabled(entry.deviceId, plugin.id),
                  onChanged: (enabled) {
                    appState.setPluginEnabled(
                      entry.deviceId,
                      plugin.id,
                      enabled,
                    );
                  },
                ),
                if (plugin.id == 'sftp') ...[
                  _sftpAccessTile(context),
                  const _SftpRootsTile(),
                ],
                if (plugin.id == 'lockdevice') const _LockAdminTile(),
                if (plugin.id == 'connectivityreport')
                  const _ConnectivityPermTile(),
                if (plugin.id == 'shareinputdevices')
                  const _AccessibilityTile(),
                if (plugin.id == 'notification') ...[
                  const _NotificationAccessTile(),
                  ListTile(
                    leading: const Icon(Icons.filter_alt_outlined),
                    title: Text(context.l10n.notifFilterTitle),
                    subtitle: Text(context.l10n.notifFilterTileBody),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (context) =>
                              NotificationFilterPage(appState: appState),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ],
          );
        },
      ),
    );
  }

  /// The sftp plugin serves this phone's storage to the
  /// desktop, which needs the system's all-files access. The
  /// row sits next to the plugin's own switch and refreshes
  /// whenever this page rebuilds.
  Widget _sftpAccessTile(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<bool>(
      future: NativeBridge.hasAllFilesAccess(),
      builder: (context, snapshot) {
        final granted = snapshot.data ?? false;
        return ListTile(
          leading: const Icon(Icons.folder_shared_outlined),
          title: Text(l.sftpAccessTitle),
          subtitle: Text(granted ? l.sftpAccessGranted : l.sftpAccessMissing),
          trailing: granted ? null : const Icon(Icons.chevron_right),
          enabled: !granted,
          onTap: granted
              ? null
              : () => NativeBridge.openAllFilesAccessSettings(),
        );
      },
    );
  }
}

/// The notification plugin mirrors this phone's notifications to
/// the desktop, which needs the system's notification access.
/// The row sits next to the plugin's own switch and rechecks
/// whenever the app resumes, since the grant happens on a
/// system page.
class _NotificationAccessTile extends StatefulWidget {
  const _NotificationAccessTile();

  @override
  State<_NotificationAccessTile> createState() =>
      _NotificationAccessTileState();
}

class _NotificationAccessTileState extends State<_NotificationAccessTile>
    with WidgetsBindingObserver {
  bool? _granted;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final granted = await NativeBridge.hasNotificationAccess();
    if (mounted) setState(() => _granted = granted);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final granted = _granted ?? false;
    return ListTile(
      leading: const Icon(Icons.notifications_outlined),
      title: Text(l.notificationAccess),
      subtitle: Text(
        granted ? l.notificationAccessGranted : l.notificationAccessMissing,
      ),
      trailing: granted
          ? const Icon(Icons.check_circle, color: Colors.green)
          : const Icon(Icons.chevron_right),
      onTap: () async {
        await NativeBridge.openNotificationAccessSettings();
        await Future<void>.delayed(const Duration(seconds: 1));
        await _check();
      },
    );
  }
}

/// The extra SFTP roots: storage volumes are shared
/// automatically, and folders the user picks through the
/// system document-tree picker join them as their own roots
/// (persisted grants, removable here).
class _SftpRootsTile extends StatefulWidget {
  const _SftpRootsTile();

  @override
  State<_SftpRootsTile> createState() => _SftpRootsTileState();
}

class _SftpRootsTileState extends State<_SftpRootsTile> {
  late Future<Map<String, dynamic>> _roots = NativeBridge.sftpRoots();

  void _refresh() {
    setState(() {
      _roots = NativeBridge.sftpRoots();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<Map<String, dynamic>>(
      future: _roots,
      builder: (context, snapshot) {
        final data = snapshot.data ?? const {};
        final volumes = [
          for (final entry in (data['volumes'] as List? ?? const []))
            if (entry is Map) entry.cast<String, dynamic>(),
        ];
        final custom = [
          for (final entry in (data['custom'] as List? ?? const []))
            if (entry is Map) entry.cast<String, dynamic>(),
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(l.sftpRootsTitle),
              subtitle: Text(l.sftpRootsHint),
            ),
            for (final volume in volumes)
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.only(left: 72, right: 16),
                title: Text(volume['name'] as String? ?? ''),
                subtitle: Text(volume['path'] as String? ?? ''),
              ),
            for (final root in custom)
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.only(left: 72, right: 16),
                title: Text(root['name'] as String? ?? ''),
                subtitle: Text(root['path'] as String? ?? ''),
                trailing: TextButton(
                  onPressed: () async {
                    await NativeBridge.removeSftpRoot(
                      root['uri'] as String? ?? '',
                    );
                    _refresh();
                  },
                  child: Text(l.sftpRemoveFolder),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(left: 72, right: 16, bottom: 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: () async {
                    await NativeBridge.pickSftpRoot();
                    _refresh();
                  },
                  icon: const Icon(Icons.create_new_folder_outlined),
                  label: Text(l.sftpAddFolder),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Device-admin setup for the lock plugin: without it the
/// desktop cannot lock this phone, and the system page is
/// where the user grants it.
class _LockAdminTile extends StatefulWidget {
  const _LockAdminTile();

  @override
  State<_LockAdminTile> createState() => _LockAdminTileState();
}

class _LockAdminTileState extends State<_LockAdminTile>
    with WidgetsBindingObserver {
  late Future<Map<String, dynamic>> _status = NativeBridge.lockStatus();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      setState(() {
        _status = NativeBridge.lockStatus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<Map<String, dynamic>>(
      future: _status,
      builder: (context, snapshot) {
        final active = snapshot.data?['adminActive'] == true;
        return ListTile(
          leading: const Icon(Icons.admin_panel_settings_outlined),
          title: Text(l.lockAdminTitle),
          subtitle: Text(active ? l.lockAdminGranted : l.lockAdminMissing),
          trailing: active
              ? const Icon(Icons.check_circle_outline)
              : TextButton(
                  onPressed: () => NativeBridge.openLockAdminSettings(),
                  child: Text(l.lockAdminButton),
                ),
        );
      },
    );
  }
}

/// READ_PHONE_STATE setup for the connectivity report.
class _ConnectivityPermTile extends StatefulWidget {
  const _ConnectivityPermTile();

  @override
  State<_ConnectivityPermTile> createState() => _ConnectivityPermTileState();
}

class _ConnectivityPermTileState extends State<_ConnectivityPermTile>
    with WidgetsBindingObserver {
  late Future<Map<String, dynamic>> _report = NativeBridge.connectivityReport();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      setState(() {
        _report = NativeBridge.connectivityReport();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<Map<String, dynamic>>(
      future: _report,
      builder: (context, snapshot) {
        final granted = snapshot.data?['permission'] == true;
        return ListTile(
          leading: const Icon(Icons.signal_cellular_alt),
          title: Text(l.connectivityPermTitle),
          subtitle: Text(
            granted ? l.connectivityPermGranted : l.connectivityPermMissing,
          ),
          trailing: granted
              ? const Icon(Icons.check_circle_outline)
              : TextButton(
                  onPressed: () async {
                    await NativeBridge.requestPhoneStatePermission();
                    // The system dialog answers asynchronously;
                    // refresh shortly after, and on resume.
                    await Future<void>.delayed(const Duration(seconds: 1));
                    if (mounted) {
                      setState(() {
                        _report = NativeBridge.connectivityReport();
                      });
                    }
                  },
                  child: Text(l.connectivityPermButton),
                ),
        );
      },
    );
  }
}


/// The accessibility grant the shared-input receiver needs,
/// modelled on the lock-admin and connectivity tiles above:
/// shows the state and opens the system page that grants it.
class _AccessibilityTile extends StatefulWidget {
  const _AccessibilityTile();

  @override
  State<_AccessibilityTile> createState() => _AccessibilityTileState();
}

class _AccessibilityTileState extends State<_AccessibilityTile>
    with WidgetsBindingObserver {
  bool? _enabled;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final status = await NativeBridge.accessibilityStatus();
    if (mounted) setState(() => _enabled = status['enabled'] == true);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final enabled = _enabled ?? false;
    return ListTile(
      leading: const Icon(Icons.accessibility_new),
      title: Text(l.accessibilityTitle),
      subtitle: Text(
        enabled ? l.accessibilityGranted : l.accessibilityMissing,
      ),
      trailing: enabled
          ? const Icon(Icons.check_circle, color: Colors.green)
          : TextButton(
              onPressed: () async {
                await NativeBridge.openAccessibilitySettings();
                await Future<void>.delayed(const Duration(seconds: 1));
                await _check();
              },
              child: Text(l.accessibilityButton),
            ),
    );
  }
}
