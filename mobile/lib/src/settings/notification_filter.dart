//! Per-app filter for phone notifications mirrored to desktops,
//! the same idea as the stock KDE Connect app's per-app privacy
//! switches. One global filter for every paired desktop, kept
//! simple: either every app may send, the selected apps are
//! blocked, or only the selected apps may send. Apps that have
//! sent a notification are remembered so they can be picked
//! even when they have no launcher icon.
//!
//! Storage: notification_filter.json in the app documents
//! directory, written through a temp file like the other
//! settings stores. No secrets live here.

import 'dart:convert';
import 'dart:io';

enum NotificationFilterMode {
  /// Every app's notifications are mirrored.
  all,

  /// Selected apps are blocked, the rest are mirrored.
  blockSelected,

  /// Only selected apps are mirrored.
  allowSelected,
}

class NotificationFilter {
  final Directory? _dir;
  NotificationFilterMode _mode;
  final Set<String> _selected;

  /// package -> label for apps seen sending notifications.
  final Map<String, String> _seenApps;

  NotificationFilter._(this._dir, this._mode, this._selected, this._seenApps);

  static Future<NotificationFilter> load(Directory dir) async {
    await dir.create(recursive: true);
    var mode = NotificationFilterMode.all;
    final selected = <String>{};
    final seen = <String, String>{};
    final file = File('${dir.path}/notification_filter.json');
    if (await file.exists()) {
      try {
        final json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        mode = switch (json['mode'] as String?) {
          'block' => NotificationFilterMode.blockSelected,
          'allow' => NotificationFilterMode.allowSelected,
          _ => NotificationFilterMode.all,
        };
        final rawSelected = json['selected'];
        if (rawSelected is List) {
          selected.addAll(rawSelected.whereType<String>());
        }
        final rawSeen = json['seenApps'];
        if (rawSeen is Map) {
          for (final entry in rawSeen.entries) {
            if (entry.value is String) {
              seen[entry.key.toString()] = entry.value as String;
            }
          }
        }
      } catch (_) {
        // A corrupt file falls back to mirroring everything; the
        // next change re-creates it.
      }
    }
    return NotificationFilter._(dir, mode, selected, seen);
  }

  factory NotificationFilter.inMemory() =>
      NotificationFilter._(null, NotificationFilterMode.all, {}, {});

  NotificationFilterMode get mode => _mode;
  Set<String> get selected => Set.unmodifiable(_selected);
  Map<String, String> get seenApps => Map.unmodifiable(_seenApps);

  bool isSelected(String packageName) => _selected.contains(packageName);

  /// Whether a notification from [packageName] may be mirrored.
  /// An unknown package (empty) always passes: the filter must
  /// never silently swallow notifications it cannot attribute.
  bool allows(String packageName) {
    if (packageName.isEmpty) return true;
    return switch (_mode) {
      NotificationFilterMode.all => true,
      NotificationFilterMode.blockSelected => !_selected.contains(packageName),
      NotificationFilterMode.allowSelected => _selected.contains(packageName),
    };
  }

  Future<void> setMode(NotificationFilterMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    await _save();
  }

  Future<void> setSelected(String packageName, bool selected) async {
    final changed = selected
        ? _selected.add(packageName)
        : _selected.remove(packageName);
    if (changed) await _save();
  }

  /// Remember an app that sent a notification, so it shows up in
  /// the filter list. Saves only when something actually changed.
  Future<void> noteSeenApp(String packageName, String label) async {
    if (packageName.isEmpty) return;
    final name = label.isEmpty ? packageName : label;
    if (_seenApps[packageName] == name) return;
    _seenApps[packageName] = name;
    await _save();
  }

  Future<void> _save() async {
    final dir = _dir;
    if (dir == null) return;
    final file = File('${dir.path}/notification_filter.json');
    final tmp = File('${dir.path}/notification_filter.json.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'mode': switch (_mode) {
          NotificationFilterMode.all => 'all',
          NotificationFilterMode.blockSelected => 'block',
          NotificationFilterMode.allowSelected => 'allow',
        },
        'selected': _selected.toList()..sort(),
        'seenApps': _seenApps,
      }),
    );
    await tmp.rename(file.path);
  }
}
