//! Batch 3 switches that belong to the phone as a whole, not to
//! one peer: trusted networks (only connect and advertise on
//! listed Wi-Fi SSIDs) and the Bluetooth transport. Both default
//! off, so an upgraded install behaves exactly like before until
//! the user opts in. Storage follows the PluginSettings pattern:
//! batch3_prefs.json in the app documents directory.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// The trusted-networks gate, pure so it is unit-testable and
/// identical to the daemon's ssid_allowed: off means every
/// network is allowed; on means only a listed SSID is, and an
/// unknown SSID (no location permission, not on Wi-Fi) is not
/// trusted.
bool ssidAllowed({
  required bool enabled,
  required List<String> trustedSsids,
  required String? currentSsid,
}) {
  if (!enabled) return true;
  if (currentSsid == null) return false;
  return trustedSsids.contains(currentSsid);
}

class Batch3Prefs extends ChangeNotifier {
  final Directory? _dir;
  bool _trustedEnabled;
  final List<String> _trustedSsids;
  bool _bluetoothEnabled;

  Batch3Prefs._(
    this._dir,
    this._trustedEnabled,
    this._trustedSsids,
    this._bluetoothEnabled,
  );

  static Future<Batch3Prefs> load(Directory dir) async {
    await dir.create(recursive: true);
    var trustedEnabled = false;
    var ssids = <String>[];
    var bluetoothEnabled = false;
    final file = File('${dir.path}/batch3_prefs.json');
    if (await file.exists()) {
      try {
        final json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        trustedEnabled = json['trustedNetworksEnabled'] as bool? ?? false;
        final raw = json['trustedSsids'];
        if (raw is List) ssids = raw.whereType<String>().toList();
        bluetoothEnabled = json['bluetoothEnabled'] as bool? ?? false;
      } catch (_) {
        // Corrupt prefs fall back to everything off.
      }
    }
    return Batch3Prefs._(dir, trustedEnabled, ssids, bluetoothEnabled);
  }

  factory Batch3Prefs.inMemory() => Batch3Prefs._(null, false, [], false);

  bool get trustedEnabled => _trustedEnabled;
  List<String> get trustedSsids => List.unmodifiable(_trustedSsids);
  bool get bluetoothEnabled => _bluetoothEnabled;

  bool networkAllowed(String? currentSsid) => ssidAllowed(
    enabled: _trustedEnabled,
    trustedSsids: _trustedSsids,
    currentSsid: currentSsid,
  );

  Future<void> setTrustedEnabled(bool enabled) async {
    if (_trustedEnabled == enabled) return;
    _trustedEnabled = enabled;
    notifyListeners();
    await _save();
  }

  Future<void> addTrustedSsid(String ssid) async {
    final trimmed = ssid.trim();
    if (trimmed.isEmpty || _trustedSsids.contains(trimmed)) return;
    _trustedSsids.add(trimmed);
    notifyListeners();
    await _save();
  }

  Future<void> removeTrustedSsid(String ssid) async {
    if (!_trustedSsids.remove(ssid)) return;
    notifyListeners();
    await _save();
  }

  Future<void> setBluetoothEnabled(bool enabled) async {
    if (_bluetoothEnabled == enabled) return;
    _bluetoothEnabled = enabled;
    notifyListeners();
    await _save();
  }

  Future<void> _save() async {
    final dir = _dir;
    if (dir == null) return;
    final file = File('${dir.path}/batch3_prefs.json');
    final tmp = File('${dir.path}/batch3_prefs.json.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'trustedNetworksEnabled': _trustedEnabled,
        'trustedSsids': _trustedSsids,
        'bluetoothEnabled': _bluetoothEnabled,
      }),
    );
    await tmp.rename(file.path);
  }
}
