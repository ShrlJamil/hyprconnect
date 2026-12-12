//! Batch 3 settings: trusted networks and the Bluetooth
//! transport. Both are phone-wide switches, off by default, so
//! they live here rather than in the per-device plugin page.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../platform/native_bridge.dart';
import 'app_state.dart';

class Batch3SettingsPage extends StatefulWidget {
  final AppState appState;

  const Batch3SettingsPage({super.key, required this.appState});

  @override
  State<Batch3SettingsPage> createState() => _Batch3SettingsPageState();
}

class _Batch3SettingsPageState extends State<Batch3SettingsPage>
    with WidgetsBindingObserver {
  String? _ssid;
  bool _hasLocation = false;
  Map<String, dynamic> _bluetooth = const {};
  bool _accessibilityEnabled = false;

  AppState get appState => widget.appState;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final ssid = await NativeBridge.currentSsid();
    final bluetooth = await NativeBridge.bluetoothStatus();
    final accessibility = await NativeBridge.accessibilityStatus();
    if (!mounted) return;
    setState(() {
      _ssid = ssid['ssid'] as String?;
      _hasLocation = ssid['hasLocationPermission'] == true;
      _bluetooth = bluetooth;
      _accessibilityEnabled = accessibility['enabled'] == true;
    });
  }

  Future<void> _addManualSsid() async {
    final l = context.l10n;
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.trustedAddManual),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: l.trustedSsidHint),
          onSubmitted: (value) => Navigator.of(context).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: Text(l.add),
          ),
        ],
      ),
    );
    if (name != null && name.trim().isNotEmpty) {
      await appState.addTrustedSsid(name);
      await _refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l.batch3Title)),
      body: AnimatedBuilder(
        animation: Listenable.merge([appState, appState.batch3]),
        builder: (context, _) {
          final batch3 = appState.batch3;
          final bonded =
              (_bluetooth['bonded'] as List?)?.whereType<String>().join(', ') ??
              '';
          return ListView(
            children: [
              // The Desktop Input tile lands here: the receiver
              // needs the accessibility grant before anything
              // else on this page matters for it.
              ListTile(
                leading: const Icon(Icons.accessibility_new),
                title: Text(l.accessibilityTitle),
                subtitle: Text(
                  _accessibilityEnabled
                      ? l.accessibilityGranted
                      : l.accessibilityMissing,
                ),
                trailing: _accessibilityEnabled
                    ? const Icon(Icons.check_circle, color: Colors.green)
                    : const Icon(Icons.chevron_right),
                onTap: _accessibilityEnabled
                    ? null
                    : () async {
                        await NativeBridge.openAccessibilitySettings();
                        await Future<void>.delayed(const Duration(seconds: 1));
                        await _refresh();
                      },
              ),
              const Divider(),
              ListTile(
                title: Text(
                  l.trustedNetworksTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                subtitle: Text(l.trustedNetworksBody),
              ),
              SwitchListTile(
                title: Text(l.trustedNetworksToggle),
                subtitle: Text(
                  _ssid == null
                      ? l.trustedSsidUnknown
                      : l.trustedCurrentSsid(_ssid!),
                ),
                value: batch3.trustedEnabled,
                onChanged: (enabled) async {
                  await appState.setTrustedNetworksEnabled(enabled);
                  await _refresh();
                },
              ),
              if (!_hasLocation) ...[
                ListTile(
                  leading: const Icon(Icons.location_off_outlined),
                  title: Text(l.trustedLocationMissing),
                ),
                ListTile(
                  leading: const Icon(Icons.my_location),
                  title: Text(l.trustedLocationButton),
                  onTap: () async {
                    await NativeBridge.requestLocationPermission();
                    await Future<void>.delayed(const Duration(seconds: 1));
                    await _refresh();
                  },
                ),
              ],
              for (final ssid in batch3.trustedSsids)
                ListTile(
                  leading: const Icon(Icons.wifi),
                  title: Text(ssid),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () async {
                      await appState.removeTrustedSsid(ssid);
                      await _refresh();
                    },
                  ),
                ),
              ListTile(
                leading: const Icon(Icons.add),
                title: Text(l.trustedAddCurrent),
                enabled: _ssid != null,
                onTap: _ssid == null
                    ? null
                    : () async {
                        await appState.addTrustedSsid(_ssid!);
                        await _refresh();
                      },
              ),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: Text(l.trustedAddManual),
                onTap: _addManualSsid,
              ),
              const Divider(),
              ListTile(
                title: Text(
                  l.bluetoothTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                subtitle: Text(l.bluetoothBody),
              ),
              SwitchListTile(
                title: Text(l.bluetoothToggle),
                subtitle: Text(
                  l.bluetoothState('${_bluetooth['state'] ?? 'off'}'),
                ),
                value: batch3.bluetoothEnabled,
                onChanged: (enabled) async {
                  await appState.setBluetoothEnabled(enabled);
                  await _refresh();
                },
              ),
              if (_bluetooth['hasPermission'] == false)
                ListTile(
                  leading: const Icon(Icons.bluetooth_disabled),
                  title: Text(l.bluetoothPermissionButton),
                  onTap: () async {
                    await NativeBridge.requestBluetoothPermission();
                    await Future<void>.delayed(const Duration(seconds: 1));
                    await _refresh();
                  },
                ),
              ListTile(
                leading: const Icon(Icons.devices_other),
                title: Text(l.bluetoothBonded(bonded.isEmpty ? '-' : bonded)),
              ),
              ListTile(
                leading: const Icon(Icons.bluetooth_searching),
                title: Text(l.bluetoothConnectBonded),
                enabled: batch3.bluetoothEnabled,
                onTap: batch3.bluetoothEnabled
                    ? () async {
                        await appState.bluetoothConnectBonded();
                        await _refresh();
                      }
                    : null,
              ),
            ],
          );
        },
      ),
    );
  }
}
