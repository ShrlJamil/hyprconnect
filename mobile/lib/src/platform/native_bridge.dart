//! Bridge to the Android side: the keep-alive foreground service,
//! pairing-request notifications, and the battery-optimization
//! exemption flow. Every call is best-effort: where the native side
//! does not exist (tests, other platforms) it silently does nothing.

import 'package:flutter/services.dart';

class NativeBridge {
  static const _channel = MethodChannel(
    'io.github.shrljamil.hyprconnect/native',
  );

  /// Start the foreground service that keeps this process (and with
  /// it discovery and the TCP listener) alive in the background.
  /// Returns the native side's own report of what happened, or null
  /// when the bridge is unavailable.
  static Future<String?> startKeepAlive() async {
    try {
      return await _channel.invokeMethod<String>('startKeepAlive');
    } catch (_) {
      // No native side: nothing to start.
      return null;
    }
  }

  /// Whether the keep-alive service is running right now, and what
  /// it last recorded about itself (started, crashed, destroyed).
  /// This is the evidence that separates "the service never
  /// started" from "the vendor power manager killed it later".
  static Future<String?> keepAliveStatus() async {
    try {
      return await _channel.invokeMethod<String>('keepAliveStatus');
    } catch (_) {
      return null;
    }
  }

  /// Open the vendor autostart page (Xiaomi's HyperOS / MIUI keeps
  /// its own switch for background survival) or, failing that, this
  /// app's system details page. Returns false when neither opened.
  static Future<bool> openAutostartSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openAutostartSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Post a system notification for an incoming pairing request, so
  /// it is seen even when the app is not open on the device page.
  static Future<void> showPairingNotification({
    required String deviceName,
    required String deviceId,
  }) async {
    try {
      await _channel.invokeMethod<void>('showPairingNotification', {
        'deviceName': deviceName,
        'deviceId': deviceId,
      });
    } catch (_) {}
  }

  static Future<void> cancelPairingNotification(String deviceId) async {
    try {
      await _channel.invokeMethod<void>('cancelPairingNotification', {
        'deviceId': deviceId,
      });
    } catch (_) {}
  }

  /// Callback for volume-key presses while presenter routing is
  /// on: 'up' or 'down'. Owned by the presentation remote page,
  /// which sets it while it is open and clears it on the way out.
  static void Function(String key)? onPresenterVolumeKey;

  /// A notification was posted or removed on this phone: the
  /// wire body of a kdeconnect.notification packet, built by the
  /// native listener service. Owned by AppState, which forwards
  /// it to paired desktops.
  static void Function(Map<String, dynamic> body)? onPhoneNotification;

  /// The phone's media player list changed: player names for a
  /// kdeconnect.mpris playerList packet.
  static void Function(List<String> players)? onPhonePlayerList;

  /// One phone player's state changed: the wire body of a
  /// kdeconnect.mpris state packet.
  static void Function(Map<String, dynamic> body)? onPhoneMediaState;

  static bool _handlerRegistered = false;

  static void _ensureHandler() {
    if (_handlerRegistered) return;
    _handlerRegistered = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'presenterVolumeKey':
          onPresenterVolumeKey?.call(call.arguments as String? ?? '');
        case 'phoneNotification':
          final args = call.arguments;
          if (args is Map) {
            onPhoneNotification?.call(args.cast<String, dynamic>());
          }
        case 'phonePlayerList':
          final args = call.arguments;
          if (args is Map) {
            final list = args['playerList'];
            if (list is List) {
              onPhonePlayerList?.call(list.whereType<String>().toList());
            }
          }
        case 'phoneMediaState':
          final args = call.arguments;
          if (args is Map) {
            onPhoneMediaState?.call(args.cast<String, dynamic>());
          }
      }
      return null;
    });
  }

  /// While [enabled], the activity consumes the volume keys (the
  /// system volume does not change and no volume panel appears)
  /// and reports each press through [onPresenterVolumeKey].
  static Future<void> setPresenterVolumeKeys(bool enabled) async {
    _ensureHandler();
    try {
      await _channel.invokeMethod<void>('setPresenterVolumeKeys', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  /// True when the system already lets the app run without battery
  /// restrictions; false elsewhere (and on any error).
  static Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Ask the user to exempt the app from battery optimization. This
  /// must only be called from a user action.
  static Future<void> openBatteryOptimizationSettings() async {
    try {
      await _channel.invokeMethod<void>('openBatteryOptimizationSettings');
    } catch (_) {}
  }

  /// Open this app's page in the system notification settings,
  /// where the persistent (keep-alive) notification and the
  /// pairing notifications are switched on or off. This is the
  /// settings page's "Persistent notification" row.
  static Future<void> openNotificationSettings() async {
    try {
      await _channel.invokeMethod<void>('openNotificationSettings');
    } catch (_) {}
  }

  /// This install's full version as "1.0.0+4" (version name plus
  /// build number), or null when the bridge is unavailable. The
  /// update checker compares it against the latest release tag.
  static Future<String?> appVersion() async {
    try {
      return await _channel.invokeMethod<String>('appVersion');
    } catch (_) {
      return null;
    }
  }

  /// Whether Android currently lets this app install packages
  /// (the per-app "install unknown apps" switch). True below
  /// Android 8, where no such switch exists.
  static Future<bool> canInstallPackages() async {
    try {
      return await _channel.invokeMethod<bool>('canInstallPackages') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Open the system page where the user allows this app to
  /// install packages.
  static Future<void> openInstallPermissionSettings() async {
    try {
      await _channel.invokeMethod<void>('openInstallPermissionSettings');
    } catch (_) {}
  }

  /// Hand an APK file to the system package installer. Returns
  /// false when the installer could not be opened.
  static Future<bool> installApk(String path) async {
    try {
      return await _channel.invokeMethod<bool>('installApk', {'path': path}) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// The phone's current battery state as {level: 0-100,
  /// charging: bool}, or null when it cannot be read. The battery
  /// plugin answers kdeconnect.battery.request packets with this
  /// and reports changes with it.
  static Future<Map<String, dynamic>?> batteryStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'batteryStatus',
      );
      if (raw == null) return null;
      return raw.map((key, value) => MapEntry(key.toString(), value));
    } catch (_) {
      return null;
    }
  }

  /// Copy a received file from the app's private staging folder
  /// into the public Download/HyprConnect folder through
  /// MediaStore, so it shows up in the file manager like a normal
  /// download. Returns the public display path (for example
  /// "Download/HyprConnect/name.ext"), or null when the export
  /// failed and the staged copy is the only one.
  static Future<String?> exportToDownloads(String path, String name) async {
    try {
      return await _channel.invokeMethod<String>('exportToDownloads', {
        'path': path,
        'name': name,
      });
    } catch (_) {
      return null;
    }
  }

  /// Whether the system grants this app access to all files,
  /// which the SFTP server needs to serve the shared storage.
  /// True below Android 11, where the broad access does not
  /// exist as a separate grant.
  static Future<bool> hasAllFilesAccess() async {
    try {
      return await _channel.invokeMethod<bool>('hasAllFilesAccess') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Open the system page where the user grants all-files
  /// access to this app.
  static Future<void> openAllFilesAccessSettings() async {
    try {
      await _channel.invokeMethod<void>('openAllFilesAccessSettings');
    } catch (_) {}
  }

  /// Start the embedded SFTP server that lets a paired desktop
  /// browse this phone's shared storage. Returns {port, user,
  /// password} for the kdeconnect.sftp parameter packet, or null
  /// when the server could not start.
  static Future<Map<String, dynamic>?> startSftpServer() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'startSftpServer',
      );
      if (raw == null) return null;
      return raw.map((key, value) => MapEntry(key.toString(), value));
    } catch (_) {
      return null;
    }
  }

  /// Stop the embedded SFTP server, if it is running.
  static Future<void> stopSftpServer() async {
    try {
      await _channel.invokeMethod<void>('stopSftpServer');
    } catch (_) {}
  }

  /// Register the native-event callbacks and tell the native
  /// side Dart is listening, flushing any notification or media
  /// events it buffered during engine startup.
  static Future<void> signalEventsReady() async {
    _ensureHandler();
    try {
      await _channel.invokeMethod<void>('eventsReady');
    } catch (_) {}
  }

  /// Whether the user has granted notification access, which
  /// the notification and multimedia plugins need before the
  /// native listener service is ever bound.
  static Future<bool> hasNotificationAccess() async {
    try {
      return await _channel.invokeMethod<bool>('hasNotificationAccess') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Open the system page where notification access is granted.
  static Future<void> openNotificationAccessSettings() async {
    try {
      await _channel.invokeMethod<void>('openNotificationAccessSettings');
    } catch (_) {}
  }

  /// Every notification currently in the shade, as silent
  /// kdeconnect.notification bodies: the answer to a desktop's
  /// kdeconnect.notification.request.
  static Future<List<Map<String, dynamic>>> activeNotifications() async {
    try {
      final list = await _channel.invokeMethod<List<dynamic>>(
        'activeNotifications',
      );
      return [
        for (final entry in list ?? const [])
          if (entry is Map) entry.cast<String, dynamic>(),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// The phone's media players and their states right now, for
  /// the snapshot sent when a desktop connects or asks.
  static Future<({List<String> playerList, List<Map<String, dynamic>> states})>
  mediaSnapshot() async {
    try {
      final map = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'mediaSnapshot',
      );
      final list = map?['playerList'];
      final states = map?['states'];
      return (
        playerList: list is List
            ? list.whereType<String>().toList()
            : <String>[],
        states: [
          if (states is List)
            for (final entry in states)
              if (entry is Map) entry.cast<String, dynamic>(),
        ],
      );
    } catch (_) {
      return (playerList: <String>[], states: <Map<String, dynamic>>[]);
    }
  }

  /// Drive one phone media player from a desktop command.
  /// [value] carries the seek position or volume when the
  /// action needs one.
  static Future<bool> mediaControl({
    required String player,
    required String action,
    int value = 0,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('mediaControl', {
            'player': player,
            'action': action,
            'value': value,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Fire one action button of a phone notification, clicked
  /// on the desktop.
  static Future<bool> notificationAction({
    required String id,
    required String action,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('notificationAction', {
            'id': id,
            'action': action,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Deliver a desktop inline reply into the phone
  /// notification's RemoteInput.
  static Future<bool> notificationReply({
    required String requestReplyId,
    required String message,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('notificationReply', {
            'requestReplyId': requestReplyId,
            'message': message,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }
}
