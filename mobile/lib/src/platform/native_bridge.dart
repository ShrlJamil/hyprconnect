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

  /// A transport command from the system media controls for the
  /// mirrored desktop player: Play, Pause, PlayPause, Next,
  /// Previous, Stop, SeekTo (value in milliseconds) or
  /// SetVolume (value 0..100). Owned by AppState, which routes
  /// it to the mirrored device.
  static void Function(String action, int value)? onRemoteMediaControl;

  /// Content arrived through the Android share sheet: a map
  /// with optional "text" and "files" (a list of {path, name,
  /// size} maps for copies staged in the app cache). Owned by
  /// AppState, which asks the user for a target device.
  static void Function(Map<String, dynamic> share)? onShareIntent;

  /// This phone's volume changed on the phone itself; AppState
  /// republishes the sinks to paired desktops.
  static void Function()? onPhoneVolumeChanged;

  /// A desktop notification shown on this phone was swiped
  /// away; AppState syncs the dismissal to the desktop.
  static void Function(String id)? onDesktopNotificationDismissed;

  /// Cellular signal or network type changed; AppState sends
  /// a throttled connectivity report.
  static void Function()? onConnectivityChanged;

  /// A Bluetooth peer exchanged identity packets with this
  /// phone; the argument is its device name. Owned by AppState,
  /// which only logs it: plugin traffic is not routed over
  /// Bluetooth yet.
  static void Function(String deviceName)? onBluetoothIdentity;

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
        case 'shareIntent':
          final args = call.arguments;
          if (args is Map) {
            onShareIntent?.call(args.cast<String, dynamic>());
          }
        case 'phoneVolumeChanged':
          onPhoneVolumeChanged?.call();
        case 'desktopNotificationDismissed':
          final args = call.arguments;
          if (args is Map) {
            onDesktopNotificationDismissed?.call(args['id'] as String? ?? '');
          }
        case 'connectivityChanged':
          onConnectivityChanged?.call();
        case 'bluetoothIdentity':
          final args = call.arguments;
          if (args is Map) {
            onBluetoothIdentity?.call(args['deviceName'] as String? ?? '');
          }
        case 'remoteMediaControl':
          final args = call.arguments;
          if (args is Map) {
            onRemoteMediaControl?.call(
              args['action'] as String? ?? '',
              (args['value'] as num?)?.toInt() ?? 0,
            );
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

  /// Mirror one desktop player's state into the local Android
  /// media session behind the system media controls (Control
  /// Center tile, lock screen), or clear the session with null
  /// when no desktop player should be shown.
  static Future<void> updateRemoteMediaSession(
    Map<String, dynamic>? state,
  ) async {
    _ensureHandler();
    try {
      await _channel.invokeMethod<void>('updateRemoteMedia', state);
    } catch (_) {}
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

  /// Ring this phone loudly (alarm stream, vibration,
  /// flashlight) for a kdeconnect.findmyphone.request. Stops on
  /// user tap or after about thirty seconds, natively.
  static Future<void> ringPhone(String deviceName) async {
    try {
      await _channel.invokeMethod<void>('ringPhone', {
        'deviceName': deviceName,
      });
    } catch (_) {}
  }

  /// Launchable installed apps as {package, label} maps, for
  /// the notification filter list. Empty when unavailable.
  static Future<List<Map<String, dynamic>>> launcherApps() async {
    try {
      final list = await _channel.invokeMethod<List<dynamic>>('launcherApps');
      return [
        for (final entry in list ?? const [])
          if (entry is Map) entry.cast<String, dynamic>(),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// The default name for a fresh identity: the user's
  /// device name, else the phone model. Null when the
  /// platform does not answer.
  static Future<String?> defaultDeviceName() async {
    try {
      final name = await _channel.invokeMethod<String>('defaultDeviceName');
      return (name == null || name.trim().isEmpty) ? null : name.trim();
    } catch (_) {
      return null;
    }
  }

  /// This phone's volume streams as kdeconnect.systemvolume
  /// sink maps ({name, description, volume, maxVolume, muted,
  /// enabled}), volume in stream steps.
  static Future<List<Map<String, dynamic>>> phoneSinks() async {
    _ensureHandler();
    try {
      final list = await _channel.invokeMethod<List<dynamic>>('phoneSinks');
      return [
        for (final entry in list ?? const [])
          if (entry is Map) entry.cast<String, dynamic>(),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Apply a desktop volume request to one phone stream;
  /// returns the sink's new state, or null.
  static Future<Map<String, dynamic>?> setPhoneSink({
    required String name,
    int? volume,
    bool? muted,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'setPhoneSink',
        {'name': name, 'volume': volume, 'muted': muted},
      );
      return raw?.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  /// Post a desktop notification on this phone
  /// (receivenotifications).
  static Future<void> showDesktopNotification({
    required String id,
    required String appName,
    required String title,
    required String text,
  }) async {
    _ensureHandler();
    try {
      await _channel.invokeMethod<void>('showDesktopNotification', {
        'id': id,
        'appName': appName,
        'title': title,
        'text': text,
      });
    } catch (_) {}
  }

  static Future<void> cancelDesktopNotification(String id) async {
    try {
      await _channel.invokeMethod<void>('cancelDesktopNotification', {
        'id': id,
      });
    } catch (_) {}
  }

  /// Dismiss one of this phone's own notifications by wire
  /// id, because its desktop mirror was dismissed.
  static Future<bool> dismissPhoneNotification(String id) async {
    try {
      return await _channel.invokeMethod<bool>('dismissPhoneNotification', {
            'id': id,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// {adminActive, locked} for the lock plugin.
  static Future<Map<String, dynamic>> lockStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'lockStatus',
      );
      return raw?.cast<String, dynamic>() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  static Future<void> openLockAdminSettings() async {
    try {
      await _channel.invokeMethod<void>('openLockAdminSettings');
    } catch (_) {}
  }

  static Future<bool> lockPhone() async {
    try {
      return await _channel.invokeMethod<bool>('lockPhone') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// {permission, signalStrengths} in the KDE
  /// connectivity_report shape.
  static Future<Map<String, dynamic>> connectivityReport() async {
    _ensureHandler();
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'connectivityReport',
      );
      return raw?.cast<String, dynamic>() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  static Future<bool> requestPhoneStatePermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestPhoneStatePermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// SFTP roots: {volumes: [{name, path, primary, removable}],
  /// custom: [{name, uri, path}]}.
  static Future<Map<String, dynamic>> sftpRoots() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'sftpRoots',
      );
      return raw?.cast<String, dynamic>() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  /// Open the system folder picker for a new SFTP root;
  /// returns the stored {name, uri, path}, or null when the
  /// user cancelled.
  static Future<Map<String, dynamic>?> pickSftpRoot() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'pickSftpRoot',
      );
      return raw?.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  static Future<void> removeSftpRoot(String uri) async {
    try {
      await _channel.invokeMethod<void>('removeSftpRoot', {'uri': uri});
    } catch (_) {}
  }

  /// Album-art bytes for one phone player and the albumArtUrl
  /// it published, answering a desktop art pull. Null when the
  /// art is gone (track changed) or cannot be read.
  static Future<Uint8List?> albumArtBytes({
    required String player,
    required String albumArtUrl,
  }) async {
    try {
      return await _channel.invokeMethod<Uint8List>('albumArt', {
        'player': player,
        'albumArtUrl': albumArtUrl,
      });
    } catch (_) {
      return null;
    }
  }

  // ---- Batch 3 ------------------------------------------------

  /// Take a photo with the system camera app; returns the
  /// captured file's path, or null when cancelled or no camera
  /// app answered. No CAMERA permission is involved.
  static Future<String?> capturePhoto() async {
    try {
      return await _channel.invokeMethod<String>('capturePhoto');
    } catch (_) {
      return null;
    }
  }

  /// Apply one desktop mousepad packet body through the
  /// accessibility input receiver. False when the service is
  /// not enabled or the body cannot be applied.
  static Future<bool> remoteInput(Map<String, dynamic> body) async {
    try {
      return await _channel.invokeMethod<bool>('remoteInput', {
            'body': body,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// {enabled, running} for the accessibility input receiver.
  static Future<Map<String, dynamic>> accessibilityStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'accessibilityStatus',
      );
      return raw?.cast<String, dynamic>() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  static Future<void> openAccessibilitySettings() async {
    try {
      await _channel.invokeMethod<void>('openAccessibilitySettings');
    } catch (_) {}
  }

  /// {ssid, hasLocationPermission}: the current Wi-Fi SSID, or
  /// null when unknown (not on Wi-Fi, or location permission
  /// missing, which Android requires to reveal the SSID).
  static Future<Map<String, dynamic>> currentSsid() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'currentSsid',
      );
      return raw?.cast<String, dynamic>() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  static Future<bool> requestLocationPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestLocationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// {state, supported, adapterEnabled, hasPermission, bonded}.
  static Future<Map<String, dynamic>> bluetoothStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'bluetoothStatus',
      );
      return raw?.cast<String, dynamic>() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  /// Start listening for KDE Connect Bluetooth connections and
  /// exchange identities. [identityLine] is this phone's
  /// identity packet as one JSON line.
  static Future<String?> bluetoothStart(String identityLine) async {
    _ensureHandler();
    try {
      return await _channel.invokeMethod<String>('bluetoothStart', {
        'identity': identityLine,
      });
    } catch (_) {
      return null;
    }
  }

  static Future<String?> bluetoothConnectBonded(String identityLine) async {
    _ensureHandler();
    try {
      return await _channel.invokeMethod<String>('bluetoothConnectBonded', {
        'identity': identityLine,
      });
    } catch (_) {
      return null;
    }
  }

  static Future<void> bluetoothStop() async {
    try {
      await _channel.invokeMethod<void>('bluetoothStop');
    } catch (_) {}
  }

  static Future<bool> requestBluetoothPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestBluetoothPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }
}
