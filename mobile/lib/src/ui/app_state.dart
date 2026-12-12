//! Shared app state for the M1 shell: local identity, trusted devices,
//! plugin settings, discovery results, and live connections. The home
//! page and the device page both listen to this one object, so a
//! pairing accept, an incoming ping, or a dropped connection updates
//! every visible page at once.
//!
//! All networking still lives in the protocol layer (lib/src/protocol/);
//! this class only wires it to the UI.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../platform/native_bridge.dart';
import '../protocol/protocol.dart';
import '../settings/app_prefs.dart';
import '../settings/batch3_prefs.dart';
import '../settings/notification_filter.dart';
import '../settings/plugin_settings.dart';
import '../settings/remote_input_prefs.dart';

/// One row of the home device list: a discovered device, a trusted
/// device that is currently offline, or both.
class DeviceListEntry {
  final String deviceId;
  final String name;
  final String deviceType;
  final InternetAddress? address;
  final int? tcpPort;

  /// Seen in a discovery broadcast recently.
  final bool online;

  /// Paired before (its certificate is in the trust store).
  final bool trusted;

  const DeviceListEntry({
    required this.deviceId,
    required this.name,
    required this.deviceType,
    required this.address,
    required this.tcpPort,
    required this.online,
    required this.trusted,
  });
}

/// Result of asking AppState to open a connection to a device.
enum ConnectOutcome {
  /// The encrypted channel is up.
  connected,

  /// The connection attempt failed; details are in the log.
  failed,
}

/// Content that arrived through the Android share sheet and
/// is waiting for the user to pick a target device. Files are
/// copies staged in the app cache by the native side.
class PendingShare {
  final String? text;
  final List<({String path, String name, int size})> files;

  const PendingShare({this.text, this.files = const []});

  bool get isEmpty => (text == null || text!.isEmpty) && files.isEmpty;
}

class AppState extends ChangeNotifier {
  LocalIdentity? _identity;
  TrustStore? _trust;
  PluginSettings? _pluginSettings;
  NotificationFilter? _notificationFilter;
  Batch3Prefs? _batch3;
  Timer? _networkGateTimer;
  bool _networkAllowed = true;
  String? _currentSsid;
  final Map<String, Map<String, dynamic>> _shareInputState = {};
  PendingShare? _pendingShare;
  RemoteInputPrefsStore? _remoteInputPrefs;
  AppPrefs? _prefs;
  Directory? _appDir;
  TcpListener? _listener;
  Discovery? _discovery;
  final Map<String, DiscoveredDevice> _found = {};

  /// Auto-connect bookkeeping: trusted devices heard on discovery
  /// are connected without the user tapping anything, with a short
  /// cooldown so a flapping peer is not dialled in a tight loop.
  final Set<String> _autoConnectInFlight = {};
  final Map<String, DateTime> _autoConnectLast = {};
  final Map<String, DeviceConnection> _connections = {};
  final List<String> _log = [];
  Directory? _receiveDir;
  final List<ReceivedFile> _receivedFiles = [];
  // Battery reporting: the last state sent per device, so the
  // periodic refresh only talks when something changed.
  final Map<String, String> _lastBatterySent = {};
  Timer? _batteryTimer;
  String? _lastReceivedClipboard;
  String? _lastReceivedFrom;
  DateTime? _lastReceivedAt;
  Directory? _artDir;
  // M3: per-device multimedia state (deviceId -> ...).
  final Map<String, List<String>> _playerLists = {};
  final Map<String, List<SinkState>> _sinks = {};
  final Map<String, Map<String, MprisPlayerState>> _playerStates = {};
  final Map<String, String> _selectedPlayers = {};
  final Map<String, String> _albumArtPaths = {};
  final Set<String> _artRequested = {};
  // The desktop player currently mirrored into the local media
  // session behind the system media controls, so transport
  // commands from the Control Center tile route back to it.
  String? _mirroredDeviceId;
  String? _mirroredPlayer;
  // M5: per-device presenter state (deviceId -> ...).
  final Map<String, List<String>> _monitorLists = {};
  final Map<String, String?> _presenterMonitors = {};
  // M5: presenter notes, kept on this phone only (deviceId -> text).
  final Map<String, String> _presenterNotes = {};
  File? _notesFile;
  // M3: per-device run-command state (deviceId -> ...).
  final Map<String, List<RunCommand>> _commandLists = {};
  final Map<String, bool> _canAddCommands = {};
  final Map<String, List<RunCommandOutput>> _commandEvents = {};
  final Map<String, int?> _runningCommandIds = {};
  // Batch 2: last reported desktop lock state per device,
  // plus throttle/dedupe state for the connectivity report
  // and phone-sink publishing.
  final Map<String, bool> _desktopLocked = {};
  String? _lastConnectivitySent;
  DateTime? _lastConnectivityAt;
  Timer? _connectivityTimer;
  DateTime? _lastPhoneSinksAt;
  Timer? _phoneSinksTimer;
  String? _lastClipboardSent;
  String? _lastClipboardApplied;
  String _status = 'Starting...';
  bool _started = false;

  LocalIdentity? get identity => _identity;
  TrustStore? get trust => _trust;

  /// Plugin settings; an in-memory default until initialize() loads
  /// the stored ones, so pages never see a null.
  PluginSettings get pluginSettings =>
      _pluginSettings ?? PluginSettings.inMemory();

  /// Per-app notification filter; an in-memory default until
  /// initialize() loads the stored one.
  NotificationFilter get notificationFilter =>
      _notificationFilter ?? NotificationFilter.inMemory();

  /// Batch 3 switches (trusted networks, Bluetooth); an
  /// in-memory default until initialize() loads the stored ones.
  Batch3Prefs get batch3 => _batch3 ?? Batch3Prefs.inMemory();

  /// Whether the current network passes the trusted-networks
  /// gate (always true while the switch is off).
  bool get networkAllowed => _networkAllowed;

  /// Last SSID the gate saw, or null when unknown.
  String? get currentSsid => _currentSsid;

  /// Last shared-input state a desktop reported, if any.
  Map<String, dynamic>? shareInputStateFor(String deviceId) =>
      _shareInputState[deviceId];

  /// Share-sheet content waiting for a target device, if any.
  PendingShare? get pendingShare => _pendingShare;

  RemoteInputPrefsStore get remoteInputPrefsStore =>
      _remoteInputPrefs ?? RemoteInputPrefsStore.inMemory();

  /// App-wide preferences (theme, devices added by IP, setup
  /// gate). An in-memory default until one is injected, so pages
  /// and tests never see a null.
  AppPrefs get prefs => _prefs ?? _fallbackPrefs;
  final AppPrefs _fallbackPrefs = AppPrefs.inMemory();

  /// The remote input (mousepad) preferences for one device.
  RemoteInputPrefs remoteInputPrefsFor(String deviceId) =>
      remoteInputPrefsStore.forDevice(deviceId);

  Future<void> updateRemoteInputPrefs(
    String deviceId,
    RemoteInputPrefs prefs,
  ) async {
    await remoteInputPrefsStore.save(deviceId, prefs);
    notifyListeners();
  }

  String get status => _status;
  List<String> get log => List.unmodifiable(_log);

  /// Files received from peers, newest first.
  List<ReceivedFile> get receivedFiles => List.unmodifiable(_receivedFiles);

  List<ReceivedFile> receivedFilesFor(String deviceId) {
    return _receivedFiles.where((f) => f.deviceId == deviceId).toList();
  }

  /// Last clipboard text received from a peer, if any.
  String? get lastReceivedClipboard => _lastReceivedClipboard;
  String? get lastReceivedFrom => _lastReceivedFrom;
  DateTime? get lastReceivedAt => _lastReceivedAt;

  /// Where files from peers are saved, if known yet.
  /// Where received files end up for the user: they are staged
  /// in the app's private dir during transfer, then published
  /// into the public Download/HyprConnect folder. This label is
  /// what the settings page shows.
  String? get receiveDirPath =>
      _receiveDir == null ? null : 'Download/HyprConnect';

  /// M3: desktop player names known for a device (empty when none
  /// reported yet).
  List<String> playerListFor(String deviceId) {
    return List.unmodifiable(_playerLists[deviceId] ?? const []);
  }

  /// M3: last known now-playing state of one player, if any.
  MprisPlayerState? playerStateFor(String deviceId, String player) {
    return _playerStates[deviceId]?[player];
  }

  /// M3: the player the multimedia page currently controls, if any.
  String? selectedPlayerFor(String deviceId) => _selectedPlayers[deviceId];

  /// M3: local path of the downloaded album art for a player, if any.
  String? albumArtPathFor(String deviceId, String player) {
    return _albumArtPaths['$deviceId|$player'];
  }

  /// M3: predefined commands the desktop offers, if the list arrived.
  List<RunCommand> commandsFor(String deviceId) {
    return List.unmodifiable(_commandLists[deviceId] ?? const []);
  }

  /// M3: whether the desktop lets this phone open the command editor.
  bool canAddCommandFor(String deviceId) {
    return _canAddCommands[deviceId] ?? false;
  }

  /// M3: streamed output events of commands run on a device, oldest
  /// first (capped, so a chatty command cannot grow memory forever).
  List<RunCommandOutput> commandEventsFor(String deviceId) {
    return List.unmodifiable(_commandEvents[deviceId] ?? const []);
  }

  /// M3: id of the command currently running on a device, if any.
  int? runningCommandIdFor(String deviceId) => _runningCommandIds[deviceId];

  /// Whether a desktop last reported itself locked
  /// (kdeconnect.lock), or null when it never reported.
  bool? desktopLockedFor(String deviceId) => _desktopLocked[deviceId];

  /// M5: monitor names the desktop reported (empty when it never
  /// answered the request — a stock desktop never does).
  List<String> monitorListFor(String deviceId) {
    return List.unmodifiable(_monitorLists[deviceId] ?? const []);
  }

  /// M5: whether the desktop answered the monitor list at all.
  bool hasMonitorListFor(String deviceId) {
    return _monitorLists.containsKey(deviceId);
  }

  /// M5: the monitor the presenter pointer is pinned to, or null
  /// for automatic (also null when nothing was ever reported).
  String? presenterMonitorFor(String deviceId) {
    return _presenterMonitors[deviceId];
  }

  /// M5: presenter notes stored on this phone for a device.
  String presenterNotesFor(String deviceId) {
    return _presenterNotes[deviceId] ?? '';
  }

  DeviceConnection? connectionFor(String deviceId) {
    return _connections[deviceId];
  }

  /// Home list: every discovered device, plus every trusted device
  /// that is not currently discovered (shown as offline).
  List<DeviceListEntry> get entries {
    final trust = _trust;
    final list = <DeviceListEntry>[];
    for (final device in _found.values) {
      list.add(
        DeviceListEntry(
          deviceId: device.deviceId,
          name: device.name,
          deviceType: device.deviceType,
          address: device.address,
          tcpPort: device.tcpPort,
          online: true,
          trusted: trust?.isTrusted(device.deviceId) ?? false,
        ),
      );
    }
    if (trust != null) {
      for (final trusted in trust.devices) {
        if (_found.containsKey(trusted.deviceId)) continue;
        list.add(
          DeviceListEntry(
            deviceId: trusted.deviceId,
            name: trusted.name,
            deviceType: trusted.deviceType,
            address: null,
            tcpPort: null,
            online: false,
            trusted: true,
          ),
        );
      }
    }
    list.sort((a, b) => a.name.compareTo(b.name));
    return list;
  }

  /// Test-only hook: register a connection built by a test so pages
  /// can render their connected UI without a live socket.
  @visibleForTesting
  void registerTestConnection(DeviceConnection conn) {
    _registerConnection(conn);
  }

  /// Test-only constructor: state with the given plugin settings and
  /// nothing started. Production code uses AppState() + initialize().
  AppState.test({
    required PluginSettings settings,
    RemoteInputPrefsStore? remoteInputPrefs,
    NotificationFilter? notificationFilter,
  }) : _pluginSettings = settings {
    _remoteInputPrefs = remoteInputPrefs;
    _notificationFilter = notificationFilter;
  }

  AppState({AppPrefs? prefs}) {
    _prefs = prefs;
  }

  Future<void> initialize() async {
    if (_started) return;
    _started = true;
    // Phone notifications and media sessions arrive from the
    // native listener service; register before anything can
    // connect, then flush whatever it buffered during startup.
    NativeBridge.onPhoneNotification = _forwardPhoneNotification;
    NativeBridge.onPhonePlayerList = _forwardPhonePlayerList;
    NativeBridge.onPhoneMediaState = _forwardPhoneMediaState;
    NativeBridge.onRemoteMediaControl = _handleRemoteMediaControl;
    NativeBridge.onShareIntent = _onShareIntent;
    NativeBridge.onPhoneVolumeChanged = _onPhoneVolumeChanged;
    NativeBridge.onDesktopNotificationDismissed =
        _onDesktopNotificationDismissed;
    NativeBridge.onConnectivityChanged = _onConnectivityChanged;
    NativeBridge.onBluetoothIdentity = (name) {
      _logLine('Bluetooth identity exchanged with $name');
      notifyListeners();
    };
    unawaited(NativeBridge.signalEventsReady());
    try {
      final appDir = await getApplicationDocumentsDirectory();
      _appDir = appDir;
      // A fresh identity starts named after the phone (the
      // user's device name, else the model), like stock KDE
      // Connect. An existing identity keeps its stored name
      // and id, so pairing never breaks.
      final identity = await LocalIdentity.loadOrCreate(
        appDir,
        deviceName: await NativeBridge.defaultDeviceName() ?? 'HyprConnect',
      );
      final trust = await TrustStore.load(appDir);
      final pluginSettings = await PluginSettings.load(appDir);
      final remoteInputPrefs = await RemoteInputPrefsStore.load(appDir);
      final notificationFilter = await NotificationFilter.load(appDir);
      final batch3 = await Batch3Prefs.load(appDir);
      _receiveDir = await _resolveReceiveDir();
      _artDir = Directory('${appDir.path}/album-art');
      await _artDir!.create(recursive: true);
      _notesFile = File('${appDir.path}/presenter_notes.json');
      await _loadPresenterNotes();
      final listener = TcpListener();
      final port = await listener.start();
      final discovery = Discovery(identity: identity, tcpPort: port);
      unawaited(listener.connections.forEach(_onIncoming));
      discovery.devices.listen((device) {
        _found[device.deviceId] = device;
        _maybeAutoConnect(device);
        notifyListeners();
      });
      await discovery.start();
      unawaited(() async {
        final report = await NativeBridge.startKeepAlive();
        if (report != null) _logLine('Keep-alive service: $report');
      }());
      _identity = identity;
      _trust = trust;
      _pluginSettings = pluginSettings;
      _remoteInputPrefs = remoteInputPrefs;
      _notificationFilter = notificationFilter;
      _batch3 = batch3;
      _listener = listener;
      _discovery = discovery;
      if (!prefs.setupComplete && trust.devices.isNotEmpty) {
        // An install that already has paired devices is not a
        // fresh install: the first-run setup gate does not
        // apply to it.
        await prefs.markSetupComplete();
      }
      for (final ip in prefs.manualAddresses) {
        final address = InternetAddress.tryParse(ip);
        if (address != null) unawaited(discovery.probeAddress(address));
      }
      _status = 'Listening on port $port';
      _logLine('Identity: ${identity.deviceId}');
      // Battery levels drift while a connection lives: re-check
      // every minute and report only changes (explicit requests
      // from the desktop are answered separately, in the packet
      // dispatch).
      _batteryTimer = Timer.periodic(const Duration(seconds: 60), (_) {
        for (final conn in _connections.values) {
          unawaited(_sendBattery(conn));
        }
      });
      // Trusted networks: re-check the SSID periodically and on
      // every settings change. Fifteen seconds is plenty for a
      // network switch and costs one WifiManager read.
      unawaited(_refreshNetworkGate());
      _networkGateTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        unawaited(_refreshNetworkGate());
      });
      if (batch3.bluetoothEnabled) {
        unawaited(_startBluetooth());
      }
      notifyListeners();
    } catch (e) {
      _status = 'Failed to start: $e';
      notifyListeners();
    }
  }

  /// Staging dir for incoming files: HyprConnect/ under the
  /// app-specific external dir on Android. Files only pass
  /// through here; on completion they are published into the
  /// public Download/HyprConnect folder (see
  /// _publishReceivedFile), because the app-specific dir is
  /// hidden from file managers on modern Android.
  Future<Directory> _resolveReceiveDir() async {
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        final dir = Directory('${ext.path}/HyprConnect');
        await dir.create(recursive: true);
        return dir;
      }
    } catch (_) {
      // External storage is unsupported on this platform.
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/HyprConnect');
    await dir.create(recursive: true);
    return dir;
  }

  /// M5: presenter notes live in presenter_notes.json under the app
  /// documents dir; a missing or broken file just means no notes yet.
  Future<void> _loadPresenterNotes() async {
    final file = _notesFile;
    if (file == null) return;
    try {
      if (!await file.exists()) return;
      final raw = jsonDecode(await file.readAsString());
      if (raw is Map) {
        for (final entry in raw.entries) {
          if (entry.value is String) {
            _presenterNotes[entry.key as String] = entry.value as String;
          }
        }
      }
    } catch (_) {
      // Notes are a convenience; never block startup over them.
    }
  }

  /// Handle one packet that arrived on [conn]: ping logging, clipboard
  /// receive (sets the phone clipboard), and share requests (text and
  /// url like the daemon handles them; files are downloaded to the
  /// receive dir). Errors are logged, never thrown to the read loop.
  Future<void> handleIncomingPacket(
    DeviceConnection conn,
    Packet packet,
  ) async {
    try {
      switch (packet.type) {
        case 'kdeconnect.ping':
          _logLine('Ping from ${conn.remoteName}');
        case 'kdeconnect.clipboard':
        case 'kdeconnect.clipboard.connect':
          final content = packet.body['content'] as String?;
          if (content != null) {
            await _applyRemoteClipboard(conn, content);
          }
        case 'kdeconnect.share.request':
          await _handleShareRequest(conn, packet);
        case 'kdeconnect.mpris':
          await _handleMpris(conn, packet);
        case 'kdeconnect.systemvolume':
          _handleSystemVolume(conn, packet);
        case 'kdeconnect.runcommand':
          _handleRunCommandList(conn, packet);
        case 'kdeconnect.runcommand.output':
          _handleRunCommandOutput(conn, packet);
        case 'kdeconnect.presenter':
          _handlePresenter(conn, packet);
        case 'kdeconnect.battery.request':
          if (packet.body['request'] == true) {
            await _sendBattery(conn, force: true);
          }
        case 'kdeconnect.sftp.request':
          await _handleSftpRequest(conn);
        case 'kdeconnect.notification.request':
          await _handleNotificationRequest(conn, packet);
        case 'kdeconnect.notification.action':
          await _handleNotificationAction(conn, packet);
        case 'kdeconnect.notification.reply':
          await _handleNotificationReply(conn, packet);
        case 'kdeconnect.mpris.request':
          await _handlePhoneMediaRequest(conn, packet);
        case 'kdeconnect.findmyphone.request':
          await _handleFindMyPhone(conn);
        case 'kdeconnect.systemvolume.request':
          await _handlePhoneVolumeRequest(conn, packet);
        case 'kdeconnect.notification':
          await _handleDesktopNotification(conn, packet);
        case 'kdeconnect.lock':
          _handleDesktopLockState(conn, packet);
        case 'kdeconnect.lock.request':
          await _handleLockRequest(conn, packet);
        case 'kdeconnect.photo':
          await _handlePhotoRequest(conn, packet);
        case 'kdeconnect.mousepad.request':
          await _handleRemoteInput(conn, packet);
        case 'kdeconnect.shareinputdevices.request':
          await _handleShareInputRequest(conn, packet);
        case 'kdeconnect.shareinputdevices':
        case 'kdeconnect.mousepad.keyboardstate':
          final id = conn.remoteDeviceId;
          if (id != null) _shareInputState[id] = packet.body;
          _logLine('${packet.type} from ${conn.remoteName}: ${packet.body}');
      }
    } catch (e) {
      _logLine('Failed to handle ${packet.type}: $e');
    }
    notifyListeners();
  }

  /// M3: a kdeconnect.mpris packet arrived: a player list, a
  /// now-playing state, or an album-art payload. State updates pick
  /// the first player automatically; art is pulled once per url.
  Future<void> _handleMpris(DeviceConnection conn, Packet packet) async {
    final deviceId = conn.remoteDeviceId;
    if (deviceId == null) return;
    final list = MprisPlayerState.playerListOf(packet);
    if (list != null) {
      _playerLists[deviceId] = list;
      final selected = _selectedPlayers[deviceId];
      if ((selected == null || !list.contains(selected)) && list.isNotEmpty) {
        _selectedPlayers[deviceId] = list.first;
      }
      if (list.isEmpty) _selectedPlayers.remove(deviceId);
      _syncRemoteMediaSession();
      return;
    }
    if (MprisPlayerState.isAlbumArtPacket(packet)) {
      await _saveAlbumArt(conn, packet);
      return;
    }
    final state = MprisPlayerState.fromPacket(packet);
    if (state.player.isEmpty) return;
    (_playerStates[deviceId] ??= {})[state.player] = state;
    _selectedPlayers.putIfAbsent(deviceId, () => state.player);
    _syncRemoteMediaSession();
    final artUrl = state.albumArtUrl;
    if (artUrl.startsWith('file://') &&
        albumArtPathFor(deviceId, state.player) == null) {
      final key = '$deviceId|${state.player}|$artUrl';
      if (_artRequested.add(key)) {
        try {
          await conn.requestMprisAlbumArt(state.player, artUrl);
        } catch (e) {
          _logLine('Failed to request album art: $e');
        }
      }
    }
  }

  /// M3: the art payload for a player arrived; save it under the
  /// app's art dir and remember the path for the multimedia page.
  Future<void> _saveAlbumArt(DeviceConnection conn, Packet packet) async {
    final deviceId = conn.remoteDeviceId;
    final dir = _artDir;
    if (deviceId == null || dir == null) return;
    final player = packet.body['player'] as String? ?? '';
    final url = packet.body['albumArtUrl'] as String? ?? '';
    final ext = url.split('.').lastOrNull ?? '';
    final safePlayer = player.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final filename = ext.length <= 5 && ext.isNotEmpty
        ? '$deviceId-$safePlayer.$ext'
        : '$deviceId-$safePlayer';
    try {
      final bytes = await conn.receiveBytes(packet);
      final file = File('${dir.path}/$filename');
      await file.writeAsBytes(bytes);
      _albumArtPaths['$deviceId|$player'] = file.path;
      _syncRemoteMediaSession();
      _logLine('Album art received for $player (${bytes.length} bytes)');
    } catch (e) {
      _logLine('Failed to receive album art: $e');
    }
  }

  /// M3: a kdeconnect.runcommand packet arrived with the desktop's
  /// predefined command list (a JSON string, see runcommand.dart).
  void _handleRunCommandList(DeviceConnection conn, Packet packet) {
    final deviceId = conn.remoteDeviceId;
    if (deviceId == null) return;
    _commandLists[deviceId] = parseCommandList(packet);
    _canAddCommands[deviceId] = canAddCommandOf(packet);
    _logLine(
      'Command list received from ${conn.remoteName} '
      '(${_commandLists[deviceId]!.length} commands)',
    );
  }

  /// M3: one streamed runcommand.output event arrived (started,
  /// output lines, or finished with the exit code).
  void _handleRunCommandOutput(DeviceConnection conn, Packet packet) {
    final deviceId = conn.remoteDeviceId;
    if (deviceId == null) return;
    final event = RunCommandOutput.fromPacket(packet);
    if (event == null) return;
    final events = _commandEvents[deviceId] ??= [];
    events.add(event);
    if (events.length > 500) events.removeRange(0, events.length - 500);
    switch (event.kind) {
      case RunCommandOutput.started:
        _runningCommandIds[deviceId] = event.id;
      case RunCommandOutput.finished:
        if (_runningCommandIds[deviceId] == event.id) {
          _runningCommandIds[deviceId] = null;
        }
      default:
        break;
    }
  }

  /// M5: a kdeconnect.presenter reply arrived (monitor list).
  /// Pointer packets never come back, so anything without
  /// "monitors" is ignored.
  void _handlePresenter(DeviceConnection conn, Packet packet) {
    final deviceId = conn.remoteDeviceId;
    if (deviceId == null) return;
    final list = PresenterMonitorList.fromPacket(packet);
    if (list == null) return;
    _monitorLists[deviceId] = list.monitors;
    _presenterMonitors[deviceId] = list.presenterMonitor;
    _logLine(
      'Monitor list received from ${conn.remoteName} '
      '(${list.monitors.length} monitor)',
    );
  }

  /// Clipboard text arrived from a peer: set the phone clipboard,
  /// unless it is what we just sent or already applied (echo guard,
  /// same idea as the daemon's last_clipboard).
  Future<void> _applyRemoteClipboard(
    DeviceConnection conn,
    String content,
  ) async {
    if (content.isEmpty) return;
    if (content == _lastClipboardSent || content == _lastClipboardApplied) {
      return;
    }
    _lastClipboardApplied = content;
    _lastReceivedClipboard = content;
    _lastReceivedFrom = conn.remoteName ?? conn.remoteDeviceId ?? '';
    _lastReceivedAt = DateTime.now();
    await Clipboard.setData(ClipboardData(text: content));
    _logLine(
      'Clipboard received from ${conn.remoteName} '
      '(${content.length} characters)',
    );
  }

  /// A share.request arrived: text is applied as clipboard and url is
  /// only logged, exactly like the daemon; a file is downloaded over
  /// its payload connection into the receive dir.
  Future<void> _handleShareRequest(DeviceConnection conn, Packet packet) async {
    final text = packet.body['text'] as String?;
    if (text != null) {
      await _applyRemoteClipboard(conn, text);
      return;
    }
    final url = packet.body['url'] as String?;
    if (url != null) {
      _logLine('Link shared from ${conn.remoteName}: $url');
      return;
    }
    final dir = _receiveDir;
    if (dir == null) {
      _logLine('No receive folder, file rejected');
      return;
    }
    try {
      final received = await conn.receiveFile(packet, dir);
      final published = await _publishReceivedFile(received);
      _receivedFiles.insert(0, published);
      _logLine(
        'File received: ${published.filename} (${published.size} bytes) '
        '-> ${published.path}',
      );
    } catch (e) {
      _logLine('Failed to receive file from ${conn.remoteName}: $e');
    }
  }

  /// Publish a freshly received file from the private staging
  /// dir into the public Download/HyprConnect folder, where the
  /// user can actually find it in a file manager. Falls back to
  /// the staged copy when the export is unavailable.
  Future<ReceivedFile> _publishReceivedFile(ReceivedFile received) async {
    final publicPath = await NativeBridge.exportToDownloads(
      received.path,
      received.filename,
    );
    if (publicPath == null) return received;
    try {
      await File(received.path).delete();
    } catch (_) {
      // A leftover staged copy is harmless.
    }
    return ReceivedFile(
      filename: received.filename,
      path: publicPath,
      size: received.size,
      deviceId: received.deviceId,
      deviceName: received.deviceName,
      receivedAt: received.receivedAt,
    );
  }

  /// Answer a battery request (and report changes while a
  /// connection lives): read the phone's battery natively and
  /// send the kdeconnect.battery packet the daemon stores for
  /// the desktop's device page. [force] bypasses the unchanged
  /// check for explicit requests.
  Future<void> _sendBattery(DeviceConnection conn, {bool force = false}) async {
    if (!conn.isPaired || conn.disabledPlugins.contains('battery')) return;
    final status = await NativeBridge.batteryStatus();
    if (status == null) return;
    final level = (status['level'] as num?)?.toInt();
    final id = conn.remoteDeviceId;
    if (level == null || id == null) return;
    final charging = status['charging'] == true;
    final signature = '$level|$charging';
    if (!force && _lastBatterySent[id] == signature) return;
    _lastBatterySent[id] = signature;
    await conn.sendPacket(
      Packet.now('kdeconnect.battery', {
        'currentCharge': level,
        'isCharging': charging,
        'thresholdEvent': 0,
      }),
    );
  }

  /// A desktop wants to browse this phone: start the embedded
  /// SFTP server and answer with the kdeconnect.sftp parameter
  /// packet, like the stock app does. Without all-files access
  /// the shared storage cannot be served; the refusal is logged
  /// here and the desktop shows its own error.
  Future<void> _handleSftpRequest(DeviceConnection conn) async {
    if (!conn.isPaired || conn.disabledPlugins.contains('sftp')) return;
    await conn.sendPacket(
      Packet.now('kdeconnect.sftp', {'serverRunning': false}),
    );
    final roots = await NativeBridge.sftpRoots();
    final volumes = [
      for (final entry in (roots['volumes'] as List? ?? const []))
        if (entry is Map) entry.cast<String, dynamic>(),
    ];
    final custom = [
      for (final entry in (roots['custom'] as List? ?? const []))
        if (entry is Map) entry.cast<String, dynamic>(),
    ];
    final allFiles = await NativeBridge.hasAllFilesAccess();
    if (!allFiles && custom.isEmpty) {
      _logLine(
        'SFTP browse from ${conn.remoteName} refused: '
        'all-files access is not granted and no folder is shared',
      );
      return;
    }
    // The native side is expected to always answer, but a lost
    // reply must never hang this handler (and with it the send
    // chain) forever.
    final server = await NativeBridge.startSftpServer().timeout(
      const Duration(seconds: 15),
      onTimeout: () => null,
    );
    if (server == null) {
      _logLine('SFTP server failed to start for ${conn.remoteName}');
      return;
    }
    final ip = await _localAddressFor(conn.remoteAddress);
    if (ip == null) {
      _logLine('SFTP: no local address to advertise');
      return;
    }
    // Every storage volume (internal, SD card) plus the
    // user-chosen folders, in the stock multiPaths/pathNames
    // shape. Without all-files access only the chosen folders
    // are advertised; the persisted SAF grant is what the
    // user approved for those.
    final multiPaths = <String>[];
    final pathNames = <String>[];
    void addRoot(String? path, String? name) {
      if (path == null || path.isEmpty || multiPaths.contains(path)) return;
      multiPaths.add(path);
      pathNames.add(name == null || name.isEmpty ? path : name);
    }

    if (allFiles) {
      for (final volume in volumes) {
        addRoot(volume['path'] as String?, volume['name'] as String?);
      }
      if (multiPaths.isEmpty) {
        addRoot('/storage/emulated/0', 'Internal storage');
      }
    }
    for (final root in custom) {
      addRoot(root['path'] as String?, root['name'] as String?);
    }
    await conn.sendPacket(
      Packet.now('kdeconnect.sftp', {
        'ip': ip,
        'port': server['port'],
        'user': server['user'],
        'password': server['password'],
        'path': multiPaths.first,
        'multiPaths': multiPaths,
        'pathNames': pathNames,
      }),
    );
    _logLine(
      'SFTP server started for ${conn.remoteName} on port ${server['port']}',
    );
  }

  /// The local IPv4 address a peer can reach us at: the one on
  /// the same subnet as the peer when that can be determined.
  Future<String?> _localAddressFor(InternetAddress? remote) async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final addresses = [for (final iface in interfaces) ...iface.addresses];
      if (addresses.isEmpty) return null;
      if (remote != null && remote.type == InternetAddressType.IPv4) {
        final remoteParts = remote.address.split('.');
        for (final address in addresses) {
          final parts = address.address.split('.');
          if (parts.length == 4 &&
              remoteParts.length == 4 &&
              parts[0] == remoteParts[0] &&
              parts[1] == remoteParts[1] &&
              parts[2] == remoteParts[2]) {
            return address.address;
          }
        }
      }
      return addresses.first.address;
    } catch (_) {
      return null;
    }
  }

  Future<void> _onIncoming(Socket raw) async {
    if (batch3.trustedEnabled && !_networkAllowed) {
      _logLine('Incoming connection refused (untrusted network)');
      await raw.close();
      return;
    }
    final identity = _identity;
    final trust = _trust;
    final listener = _listener;
    if (identity == null || trust == null || listener == null) {
      await raw.close();
      return;
    }
    // Capture the peer address before the TLS upgrade: upgrading
    // closes the raw socket, and reading remoteAddress afterwards
    // throws, which used to lose the first-contact list entry.
    final remoteAddress = raw.remoteAddress;
    try {
      final conn = DeviceConnection(
        identity: identity,
        trust: trust,
        tcpPort: listener.port,
      );
      await conn.acceptIncoming(raw);
      conn.disabledPlugins = pluginSettings.disabledPluginsFor(
        conn.remoteDeviceId ?? '',
      );
      _registerConnection(conn);
      final remoteId = conn.remoteDeviceId;
      if (remoteId != null && !_found.containsKey(remoteId)) {
        // First contact that did not come through a discovery
        // broadcast (for example a desktop added by IP that
        // connected back): give it a list entry so it can be
        // paired and opened like any discovered device. The
        // tcpPort is the protocol's first port; a broadcast
        // heard later corrects it.
        _found[remoteId] = DiscoveredDevice(
          deviceId: remoteId,
          name: conn.remoteName ?? '',
          deviceType: '',
          address: remoteAddress,
          tcpPort: 1714,
        );
      }
      _logLine(
        'Connected (incoming) from ${conn.remoteName} (${conn.remoteDeviceId})',
      );
    } catch (e) {
      _logLine('Incoming connection failed: $e');
      await raw.close();
    }
  }

  void _registerConnection(DeviceConnection conn) {
    final id = conn.remoteDeviceId;
    if (id == null) return;
    unawaited(_connections[id]?.close());
    _connections[id] = conn;
    conn.pairStates.listen((state) {
      _logLine('Pair ${conn.remoteName}: $state');
      if (state == PairState.pendingIn) {
        unawaited(
          NativeBridge.showPairingNotification(
            deviceName: conn.remoteName ?? '',
            deviceId: id,
          ),
        );
      } else {
        unawaited(NativeBridge.cancelPairingNotification(id));
      }
      if (state == PairState.paired) {
        // A freshly paired (or reconnected) desktop gets the
        // phone's current media players at once; notifications
        // are resent when it asks, which it does on connect.
        unawaited(_sendPhoneMediaSnapshot(conn));
        unawaited(_sendBatch2Snapshot(conn));
      }
      notifyListeners();
    });
    conn.packets.listen(
      (packet) {
        unawaited(handleIncomingPacket(conn, packet));
      },
      onDone: () {
        // The channel ended: forget the connection so offline
        // devices disappear from the drawer and the shell again.
        if (_connections[id] == conn) {
          _connections.remove(id);
          _lastBatterySent.remove(id);
          _syncRemoteMediaSession();
          // The browse server only exists for a live peer.
          unawaited(NativeBridge.stopSftpServer());
          notifyListeners();
        }
      },
    );
    notifyListeners();
  }

  /// Connections that may receive one plugin's packets: paired,
  /// connected, and with the plugin enabled for that device.
  Iterable<DeviceConnection> _pluginTargets(String pluginId) {
    return _connections.values.where((conn) {
      final id = conn.remoteDeviceId;
      return conn.isPaired &&
          conn.isConnected &&
          id != null &&
          pluginSettings.isEnabled(id, pluginId);
    });
  }

  /// Fire-and-forget send for forwarded events: a channel that
  /// died between the target check and the write is not an
  /// error worth surfacing.
  Future<void> _sendQuietly(DeviceConnection conn, Packet packet) async {
    try {
      await conn.sendPacket(packet);
    } catch (_) {}
  }

  /// A notification was posted or removed on this phone:
  /// forward it to every paired desktop, exactly as the stock
  /// app does.
  void _forwardPhoneNotification(Map<String, dynamic> body) {
    for (final conn in _pluginTargets('notification')) {
      unawaited(_sendNotificationBody(conn, body));
    }
  }

  /// Send one phone notification to one desktop, honouring the
  /// per-app filter and attaching the app icon as the packet
  /// payload (with its payloadHash) like the stock app. The
  /// internal _package and _iconPng fields from the native
  /// side never go on the wire. Cancellations always pass, so
  /// a notification mirrored before its app was blocked still
  /// disappears from the desktop.
  Future<void> _sendNotificationBody(
    DeviceConnection conn,
    Map<String, dynamic> rawBody,
  ) async {
    final body = Map<String, dynamic>.of(rawBody);
    final packageName = body.remove('_package') as String? ?? '';
    final icon = body.remove('_iconPng');
    final isCancel = body['isCancel'] == true;
    if (!isCancel && packageName.isNotEmpty) {
      unawaited(
        notificationFilter.noteSeenApp(
          packageName,
          body['appName'] as String? ?? packageName,
        ),
      );
      if (!notificationFilter.allows(packageName)) return;
    }
    try {
      if (icon is Uint8List && icon.isNotEmpty && !isCancel) {
        await conn.sendPayloadPacket(
          type: 'kdeconnect.notification',
          body: body,
          size: icon.length,
          bytes: Stream<List<int>>.value(icon),
        );
      } else {
        // No icon: the hash would name a payload that is not
        // attached, so it goes too.
        body.remove('payloadHash');
        await conn.sendPacket(Packet.now('kdeconnect.notification', body));
      }
    } catch (_) {
      // A channel that died mid-send is not worth surfacing.
    }
  }

  /// A desktop asked this phone to ring: loud alarm, vibration
  /// and flashlight, natively, unless the plugin is off for
  /// that device or the channel is not paired.
  Future<void> _handleFindMyPhone(DeviceConnection conn) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    if (!pluginSettings.isEnabled(id, 'findmyphone')) {
      _logLine('Find my phone from ${conn.remoteName} ignored: plugin off');
      return;
    }
    _logLine('Ringing for ${conn.remoteName} (find my phone)');
    await NativeBridge.ringPhone(conn.remoteName ?? '');
  }

  // ---- Batch 2 ------------------------------------------------

  /// Everything batch 2 publishes when a desktop pairs or
  /// reconnects: this phone's volume sinks, its connectivity
  /// report and lock state, a request for the desktop's lock
  /// state, and a request for its notifications (the stock
  /// receive-notifications plugin asks on start).
  Future<void> _sendBatch2Snapshot(DeviceConnection conn) async {
    final id = conn.remoteDeviceId;
    if (id == null) return;
    if (pluginSettings.isEnabled(id, 'systemvolume')) {
      await _publishPhoneSinks(conn);
    }
    if (pluginSettings.isEnabled(id, 'connectivityreport')) {
      await _sendConnectivityReport(conn, force: true);
    }
    if (pluginSettings.isEnabled(id, 'lockdevice')) {
      await _sendLockState(conn);
      await conn.sendPacket(
        Packet.now('kdeconnect.lock.request', {'requestLocked': true}),
      );
    }
    if (pluginSettings.isEnabled(id, 'receivenotifications')) {
      await conn.sendPacket(
        Packet.now('kdeconnect.notification.request', {'request': true}),
      );
    }
  }

  Future<void> _publishPhoneSinks(DeviceConnection conn) async {
    final sinks = await NativeBridge.phoneSinks();
    if (sinks.isEmpty) return;
    await conn.sendPacket(
      Packet.now('kdeconnect.systemvolume', {'sinkList': sinks}),
    );
  }

  /// Phone volume changed on the phone: republish, throttled
  /// so a held volume key does not flood the channel.
  void _onPhoneVolumeChanged() {
    final now = DateTime.now();
    final last = _lastPhoneSinksAt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 400)) {
      _phoneSinksTimer ??= Timer(const Duration(milliseconds: 450), () {
        _phoneSinksTimer = null;
        _onPhoneVolumeChanged();
      });
      return;
    }
    _lastPhoneSinksAt = now;
    for (final conn in _pluginTargets('systemvolume')) {
      unawaited(_publishPhoneSinks(conn));
    }
  }

  /// The desktop asked for this phone's sinks or set one
  /// stream's volume/mute (kdeconnect.systemvolume.request,
  /// the same shape this phone sends the desktop).
  Future<void> _handlePhoneVolumeRequest(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    if (!pluginSettings.isEnabled(id, 'systemvolume')) return;
    if (packet.body['requestSinks'] == true) {
      await _publishPhoneSinks(conn);
      return;
    }
    final name = packet.body['name'] as String?;
    if (name == null) return;
    final updated = await NativeBridge.setPhoneSink(
      name: name,
      volume: (packet.body['volume'] as num?)?.toInt(),
      muted: packet.body['muted'] as bool?,
    );
    if (updated != null) {
      await conn.sendPacket(
        Packet.now('kdeconnect.systemvolume', {
          'name': updated['name'],
          'volume': updated['volume'],
          'muted': updated['muted'],
        }),
      );
    }
  }

  /// A desktop notification arrived for this phone
  /// (receivenotifications), or a dismissal: a desktop- id
  /// cancels the copy shown here, any other id is one of this
  /// phone's notifications dismissed on the desktop.
  Future<void> _handleDesktopNotification(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    final notifId = packet.body['id'] as String? ?? '';
    if (notifId.isEmpty) return;
    if (packet.body['isCancel'] == true) {
      if (notifId.startsWith('desktop-')) {
        await NativeBridge.cancelDesktopNotification(notifId);
      } else {
        await NativeBridge.dismissPhoneNotification(notifId);
      }
      return;
    }
    if (!pluginSettings.isEnabled(id, 'receivenotifications')) return;
    if (packet.body['silent'] == true) return;
    final appName = packet.body['appName'] as String? ?? '';
    final ticker = packet.body['ticker'] as String? ?? '';
    final title = packet.body['title'] as String? ?? '';
    final text = packet.body['text'] as String? ?? '';
    await NativeBridge.showDesktopNotification(
      id: notifId,
      appName: appName,
      title: title,
      text: text.isNotEmpty ? text : ticker,
    );
    _logLine('Desktop notification from ${conn.remoteName}: $ticker');
  }

  /// A desktop notification was swiped away on this phone:
  /// sync the dismissal back.
  void _onDesktopNotificationDismissed(String id) {
    if (id.isEmpty) return;
    for (final conn in _pluginTargets('receivenotifications')) {
      unawaited(
        _sendQuietly(
          conn,
          Packet.now('kdeconnect.notification', {'id': id, 'isCancel': true}),
        ),
      );
    }
  }

  void _handleDesktopLockState(DeviceConnection conn, Packet packet) {
    final id = conn.remoteDeviceId;
    final locked = packet.body['isLocked'] as bool?;
    if (id == null || locked == null) return;
    _desktopLocked[id] = locked;
    _logLine('${conn.remoteName} reports locked=$locked');
  }

  Future<void> _sendLockState(DeviceConnection conn) async {
    final status = await NativeBridge.lockStatus();
    await conn.sendPacket(
      Packet.now('kdeconnect.lock', {'isLocked': status['locked'] == true}),
    );
  }

  /// The desktop asked to lock this phone or for its state
  /// (kdeconnect.lock.request {setLocked|requestLocked}).
  Future<void> _handleLockRequest(DeviceConnection conn, Packet packet) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    if (!pluginSettings.isEnabled(id, 'lockdevice')) return;
    if (packet.body['setLocked'] == true) {
      final done = await NativeBridge.lockPhone();
      _logLine(
        done
            ? 'Locked by ${conn.remoteName}'
            : 'Lock from ${conn.remoteName} refused: device admin not granted',
      );
    }
    // Unlocking this phone remotely is not possible through
    // device admin; the state reply says so honestly. After a
    // lock, give the keyguard a moment to engage so the reply
    // does not report the pre-lock state.
    if (packet.body['setLocked'] == true) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
    }
    await _sendLockState(conn);
  }

  /// Ring the desktop (findthisdevice tile).
  Future<bool> ringDesktop(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null || !conn.isPaired) return false;
    try {
      await conn.sendPacket(
        Packet.now('kdeconnect.findthisdevice.request', {}),
      );
      _logLine('Ringing ${conn.remoteName} (find this device)');
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Lock the desktop (lockdevice tile).
  Future<bool> lockDesktop(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null || !conn.isPaired) return false;
    try {
      await conn.sendPacket(
        Packet.now('kdeconnect.lock.request', {'setLocked': true}),
      );
      _logLine('Lock requested on ${conn.remoteName}');
      return true;
    } catch (_) {
      return false;
    }
  }

  void _onConnectivityChanged() {
    // Throttle to one report per five seconds, trailing edge.
    final now = DateTime.now();
    final last = _lastConnectivityAt;
    if (last != null && now.difference(last) < const Duration(seconds: 5)) {
      _connectivityTimer ??= Timer(const Duration(seconds: 5), () {
        _connectivityTimer = null;
        _onConnectivityChanged();
      });
      return;
    }
    for (final conn in _pluginTargets('connectivityreport')) {
      unawaited(_sendConnectivityReport(conn));
    }
  }

  Future<void> _sendConnectivityReport(
    DeviceConnection conn, {
    bool force = false,
  }) async {
    final report = await NativeBridge.connectivityReport();
    if (report['permission'] != true) return;
    final strengths = report['signalStrengths'];
    if (strengths is! Map || strengths.isEmpty) return;
    final body = {'signalStrengths': strengths};
    final encoded = jsonEncode(body);
    if (!force && encoded == _lastConnectivitySent) return;
    _lastConnectivitySent = encoded;
    _lastConnectivityAt = DateTime.now();
    await conn.sendPacket(Packet.now('kdeconnect.connectivity_report', body));
  }

  void _forwardPhonePlayerList(List<String> players) {
    final packet = Packet.now('kdeconnect.mpris', {'playerList': players});
    for (final conn in _pluginTargets('mpris')) {
      unawaited(_sendQuietly(conn, packet));
    }
  }

  void _forwardPhoneMediaState(Map<String, dynamic> body) {
    final packet = Packet.now('kdeconnect.mpris', body);
    for (final conn in _pluginTargets('mpris')) {
      unawaited(_sendQuietly(conn, packet));
    }
  }

  /// Send the phone's media player list and every player's
  /// state to one desktop.
  Future<void> _sendPhoneMediaSnapshot(DeviceConnection conn) async {
    final id = conn.remoteDeviceId;
    if (id == null || !pluginSettings.isEnabled(id, 'mpris')) return;
    final snapshot = await NativeBridge.mediaSnapshot();
    await conn.sendPacket(
      Packet.now('kdeconnect.mpris', {'playerList': snapshot.playerList}),
    );
    for (final state in snapshot.states) {
      await conn.sendPacket(Packet.now('kdeconnect.mpris', state));
    }
  }

  /// The desktop asked for the active notifications (it does on
  /// every connect): resend the shade as silent entries.
  Future<void> _handleNotificationRequest(
    DeviceConnection conn,
    Packet packet,
  ) async {
    if (packet.body['request'] != true) return;
    final id = conn.remoteDeviceId;
    if (id == null || !pluginSettings.isEnabled(id, 'notification')) return;
    for (final body in await NativeBridge.activeNotifications()) {
      await _sendNotificationBody(conn, body);
    }
  }

  /// A notification action button was clicked on the desktop.
  Future<void> _handleNotificationAction(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = packet.body['id'] as String?;
    final action = packet.body['action'] as String?;
    if (id == null || action == null) return;
    final done = await NativeBridge.notificationAction(id: id, action: action);
    _logLine('Notification action "$action" ${done ? 'fired' : 'not found'}');
  }

  /// An inline reply was typed on the desktop.
  Future<void> _handleNotificationReply(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final replyId = packet.body['requestReplyId'] as String?;
    final message = packet.body['message'] as String?;
    if (replyId == null || message == null) return;
    final done = await NativeBridge.notificationReply(
      requestReplyId: replyId,
      message: message,
    );
    _logLine('Notification reply ${done ? 'sent' : 'not found'}');
  }

  /// A kdeconnect.mpris.request from the desktop. Two kinds
  /// share the type: the desktop asking about its own players
  /// is answered by the daemon, never sent here; what arrives
  /// here drives this phone's players (transport actions, seek,
  /// volume) or asks for their state.
  Future<void> _handlePhoneMediaRequest(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = conn.remoteDeviceId;
    if (id == null || !pluginSettings.isEnabled(id, 'mpris')) return;
    final body = packet.body;
    if (body['requestPlayerList'] == true) {
      await _sendPhoneMediaSnapshot(conn);
      return;
    }
    final player = body['player'] as String?;
    if (player == null) return;
    if (body['requestNowPlaying'] == true || body['requestVolume'] == true) {
      final snapshot = await NativeBridge.mediaSnapshot();
      for (final state in snapshot.states) {
        if (state['player'] == player) {
          await conn.sendPacket(Packet.now('kdeconnect.mpris', state));
        }
      }
      return;
    }
    final action = body['action'] as String?;
    if (action != null) {
      await NativeBridge.mediaControl(player: player, action: action);
    } else if (body['setVolume'] is num) {
      await NativeBridge.mediaControl(
        player: player,
        action: 'SetVolume',
        value: (body['setVolume'] as num).toInt(),
      );
    } else if (body['SetPosition'] is num) {
      await NativeBridge.mediaControl(
        player: player,
        action: 'SetPosition',
        value: (body['SetPosition'] as num).toInt(),
      );
    } else if (body['Seek'] is num) {
      await NativeBridge.mediaControl(
        player: player,
        action: 'Seek',
        value: (body['Seek'] as num).toInt(),
      );
    }
    // Album-art pull: the desktop echoes the albumArtUrl this
    // phone published; answer with a transferringAlbumArt
    // packet carrying the image as payload, like the stock app.
    final artUrl = body['albumArtUrl'] as String?;
    if (artUrl != null && artUrl.isNotEmpty) {
      final bytes = await NativeBridge.albumArtBytes(
        player: player,
        albumArtUrl: artUrl,
      );
      if (bytes == null || bytes.isEmpty) {
        _logLine('Album art for $player no longer available');
        return;
      }
      await conn.sendPayloadPacket(
        type: 'kdeconnect.mpris',
        body: {
          'player': player,
          'transferringAlbumArt': true,
          'albumArtUrl': artUrl,
        },
        size: bytes.length,
        bytes: Stream<List<int>>.value(bytes),
      );
    }
  }

  void _logLine(String line) {
    _log.add(line);
    if (_log.length > 100) _log.removeRange(0, _log.length - 100);
  }

  /// Re-announce ourselves and retry auto-connects when the app
  /// comes back to the foreground: whatever the system did to the
  /// network while we were backgrounded, this is the cheap moment
  /// to heal the connection.
  void onResumed() {
    unawaited(() async {
      final status = await NativeBridge.keepAliveStatus();
      if (status != null) {
        _logLine('Keep-alive status: $status');
        if (status.startsWith('running=false')) {
          final report = await NativeBridge.startKeepAlive();
          if (report != null) _logLine('Keep-alive restart: $report');
        }
      }
    }());
    _discovery?.broadcastIdentity();
    final discovery = _discovery;
    if (discovery != null) {
      for (final ip in prefs.manualAddresses) {
        final address = InternetAddress.tryParse(ip);
        if (address != null) unawaited(discovery.probeAddress(address));
      }
    }
    for (final device in _found.values) {
      _maybeAutoConnect(device);
    }
    for (final conn in _connections.values) {
      unawaited(_sendBattery(conn));
    }
  }

  /// Connect to a trusted device that discovery just heard, unless
  /// it is already connected or an attempt is fresh. First pairing
  /// stays a deliberate user action and is never auto-started.
  void _maybeAutoConnect(DiscoveredDevice device) {
    if (batch3.trustedEnabled && !_networkAllowed) return;
    final trust = _trust;
    if (trust == null || !trust.isTrusted(device.deviceId)) return;
    if (_connections[device.deviceId]?.isConnected ?? false) return;
    if (!_autoConnectInFlight.add(device.deviceId)) return;
    final last = _autoConnectLast[device.deviceId];
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 10)) {
      _autoConnectInFlight.remove(device.deviceId);
      return;
    }
    _autoConnectLast[device.deviceId] = DateTime.now();
    final entry = DeviceListEntry(
      deviceId: device.deviceId,
      name: device.name,
      deviceType: device.deviceType,
      address: device.address,
      tcpPort: device.tcpPort,
      online: true,
      trusted: true,
    );
    unawaited(
      connectTo(entry)
          .whenComplete(() => _autoConnectInFlight.remove(device.deviceId)),
    );
  }

  /// Open a connection to a discovered device. With a known
  /// certificate the app opens the channel itself; for a first pairing
  /// it announces itself on discovery and waits for the desktop to
  /// connect back (see connection.dart for why).
  Future<ConnectOutcome> connectTo(DeviceListEntry entry) async {
    if (batch3.trustedEnabled && !await _refreshNetworkGate()) {
      _logLine('Connect refused: current network is not trusted');
      return ConnectOutcome.failed;
    }
    final identity = _identity;
    final trust = _trust;
    final listener = _listener;
    if (identity == null || trust == null || listener == null) {
      return ConnectOutcome.failed;
    }
    final address = entry.address;
    final tcpPort = entry.tcpPort;
    if (address == null || tcpPort == null) return ConnectOutcome.failed;
    final knownCert = trust.storedCert(entry.deviceId);
    if (knownCert == null) {
      // First contact with this desktop. This app cannot open the
      // channel itself: as the TCP opener it would be the TLS server,
      // and a Dart TLS server only accepts a client certificate it
      // already trusts (see connection.dart). The desktop connects
      // back to unpaired devices it hears on discovery, so announce
      // ourselves and wait for its incoming channel.
      final existing = _connections[entry.deviceId];
      if (existing != null && existing.isConnected) {
        return ConnectOutcome.connected;
      }
      _logLine('Waiting for ${entry.name} to connect back for first pairing');
      _discovery?.broadcastIdentity();
      final deadline = DateTime.now().add(const Duration(seconds: 25));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final conn = _connections[entry.deviceId];
        if (conn != null && conn.isConnected) {
          _logLine('Incoming channel from ${entry.name} is open');
          return ConnectOutcome.connected;
        }
      }
      _logLine('${entry.name} did not connect back within 25 seconds');
      notifyListeners();
      return ConnectOutcome.failed;
    }
    try {
      final conn = DeviceConnection(
        identity: identity,
        trust: trust,
        tcpPort: listener.port,
      );
      conn.disabledPlugins = pluginSettings.disabledPluginsFor(entry.deviceId);
      await conn.connectOutgoing(
        address: address,
        tcpPort: tcpPort,
        deviceId: entry.deviceId,
        name: entry.name,
        deviceType: entry.deviceType,
        peerCertDer: knownCert,
      );
      _registerConnection(conn);
      _logLine('Connected (outgoing) to ${entry.name}');
      return ConnectOutcome.connected;
    } catch (e) {
      _logLine('Failed to connect to ${entry.name}: $e');
      notifyListeners();
      return ConnectOutcome.failed;
    }
  }

  /// Rename this device. The new name is stored in device.json
  /// (the identity's own file), swapped into the live identity,
  /// and announced at once; channels that are already open keep
  /// the name they were opened with until they reconnect.
  Future<void> setDeviceName(String name) async {
    final identity = _identity;
    final dir = _appDir;
    final trimmed = name.trim();
    if (identity == null || dir == null || trimmed.isEmpty) return;
    if (trimmed == identity.deviceName) return;
    await File('${dir.path}/device.json').writeAsString(
      jsonEncode({'deviceId': identity.deviceId, 'deviceName': trimmed}),
    );
    final updated = LocalIdentity(
      deviceId: identity.deviceId,
      deviceName: trimmed,
      certPem: identity.certPem,
      keyPem: identity.keyPem,
      certDer: identity.certDer,
      spkiDer: identity.spkiDer,
    );
    _identity = updated;
    final discovery = _discovery;
    if (discovery != null) {
      discovery.identity = updated;
      discovery.broadcastIdentity();
    }
    _logLine('Device name changed to $trimmed');
    notifyListeners();
  }

  /// Store an address added by hand and announce ourselves to
  /// it right away.
  Future<void> addManualAddress(String address) async {
    await prefs.addManualAddress(address);
    probeManualAddress(address);
    notifyListeners();
  }

  Future<void> removeManualAddress(String address) async {
    await prefs.removeManualAddress(address);
    notifyListeners();
  }

  /// Announce ourselves directly to one stored address.
  void probeManualAddress(String address) {
    final discovery = _discovery;
    final parsed = InternetAddress.tryParse(address);
    if (discovery == null || parsed == null) return;
    unawaited(discovery.probeAddress(parsed));
  }

  /// True while this is a fresh install (no paired devices yet)
  /// whose first-run setup gate has not been completed.
  bool get setupGateRequired {
    if (prefs.setupComplete) return false;
    final trust = _trust;
    if (trust == null) return false;
    return trust.devices.isEmpty;
  }

  /// Mark the first-run setup gate as passed.
  Future<void> completeSetup() async {
    await prefs.markSetupComplete();
    notifyListeners();
  }

  /// Write the session log to a file in the received files
  /// folder, where it can be found with a file manager. Returns
  /// the file's path, or null when the folder is not known yet.
  Future<String?> exportLog() async {
    final dir = _receiveDir;
    if (dir == null) return null;
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final stamp =
        '${now.year}${two(now.month)}${two(now.day)}'
        '-${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final file = File('${dir.path}/hyprconnect-log-$stamp.txt');
    final buffer = StringBuffer()
      ..writeln('HyprConnect session log, exported $now')
      ..writeln(
        'Identity: ${_identity?.deviceId ?? '-'} '
        '(${_identity?.deviceName ?? '-'})',
      )
      ..writeln('Status: $_status')
      ..writeln();
    for (final line in _log) {
      buffer.writeln(line);
    }
    await file.writeAsString(buffer.toString());
    // Publish into Download/HyprConnect like received files, so
    // the export is findable with a file manager too.
    final publicPath = await NativeBridge.exportToDownloads(
      file.path,
      file.uri.pathSegments.last,
    );
    if (publicPath != null) {
      try {
        await file.delete();
      } catch (_) {}
      _logLine('Log exported to $publicPath');
      return publicPath;
    }
    _logLine('Log exported to ${file.path}');
    return file.path;
  }

  Future<void> requestPair(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.requestPair();
      _logLine('Requesting pairing with ${conn.remoteName}');
    } catch (e) {
      _logLine('Pairing failed: $e');
    }
    notifyListeners();
  }

  Future<void> rejectPair(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.rejectPair();
      _logLine('Rejecting pairing from ${conn.remoteName}');
    } catch (e) {
      _logLine('Reject pairing failed: $e');
    }
    notifyListeners();
  }

  /// The desktop's audio sinks as last reported, for the
  /// multimedia page's Peranti tab.
  List<SinkState> sinksFor(String deviceId) {
    return List.unmodifiable(_sinks[deviceId] ?? const []);
  }

  /// A kdeconnect.systemvolume packet arrived: either the full
  /// sink list or one sink's volume / mute update.
  void _handleSystemVolume(DeviceConnection conn, Packet packet) {
    final deviceId = conn.remoteDeviceId;
    if (deviceId == null) return;
    final list = SinkState.sinkListOf(packet);
    if (list != null) {
      _sinks[deviceId] = list;
      return;
    }
    final name = packet.body['name'] as String?;
    if (name == null) return;
    final sinks = _sinks[deviceId];
    if (sinks == null) return;
    final index = sinks.indexWhere((sink) => sink.name == name);
    if (index < 0) return;
    final volume = (packet.body['volume'] as num?)?.toInt();
    final muted = packet.body['muted'] as bool?;
    if (volume == null && muted == null) return;
    sinks[index] = sinks[index].copyWith(volume: volume, muted: muted);
  }

  /// Ask a device for its audio sink list (the Peranti tab).
  Future<void> requestSinks(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.requestSinks();
    } catch (e) {
      _logLine('Failed to request audio device list: $e');
    }
    notifyListeners();
  }

  /// Set one sink's volume from a 0..100 percent (the daemon works
  /// in raw PulseAudio units). Setting the volume unmutes.
  Future<void> setSinkVolume(
    String deviceId,
    SinkState sink,
    int percent,
  ) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    final raw = (percent.clamp(0, 100) * sink.maxVolume / 100).round();
    try {
      await conn.sendSinkVolume(sink.name, raw);
    } catch (e) {
      _logLine('Failed to set device volume: $e');
    }
    notifyListeners();
  }

  /// Mute or unmute one sink.
  Future<void> setSinkMuted(String deviceId, SinkState sink, bool muted) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendSinkMuted(sink.name, muted);
    } catch (e) {
      _logLine('Failed to set device mute: $e');
    }
    notifyListeners();
  }

  /// Make one sink the desktop's default output.
  Future<void> selectSink(String deviceId, SinkState sink) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendSinkEnabled(sink.name);
    } catch (e) {
      _logLine('Failed to select audio device: $e');
    }
    notifyListeners();
  }

  /// Mirror the primary desktop player into the local media
  /// session behind the system media controls. Primary means a
  /// playing player on a paired, connected device with the
  /// multimedia plugin on; failing that, the selected player of
  /// the first such device that has reported state. No eligible
  /// player clears the session, so the Control Center tile
  /// disappears on disconnect, plugin off, or player exit.
  void _syncRemoteMediaSession() {
    String? bestDevice;
    MprisPlayerState? best;
    for (final conn in _connections.values) {
      final id = conn.remoteDeviceId;
      if (id == null || !conn.isPaired || !conn.isConnected) continue;
      if (!pluginSettings.isEnabled(id, 'mpris')) continue;
      final states = _playerStates[id];
      if (states == null || states.isEmpty) continue;
      final listed = _playerLists[id];
      MprisPlayerState? candidate;
      for (final state in states.values) {
        if (listed != null &&
            listed.isNotEmpty &&
            !listed.contains(state.player)) {
          continue;
        }
        if (state.isPlaying) {
          candidate = state;
          break;
        }
        candidate ??= state.player == _selectedPlayers[id] ? state : null;
      }
      candidate ??= states.values.firstOrNull;
      if (candidate == null) continue;
      if (best == null || (candidate.isPlaying && !best.isPlaying)) {
        bestDevice = id;
        best = candidate;
      }
      if (best.isPlaying) break;
    }
    _mirroredDeviceId = bestDevice;
    _mirroredPlayer = best?.player;
    if (bestDevice == null || best == null) {
      unawaited(NativeBridge.updateRemoteMediaSession(null));
      return;
    }
    final conn = _connections[bestDevice];
    unawaited(
      NativeBridge.updateRemoteMediaSession({
        'player': best.player,
        'deviceName': conn?.remoteName ?? '',
        'title': best.title,
        'artist': best.artist,
        'album': best.album,
        'isPlaying': best.isPlaying,
        'posMs': best.posMs,
        'lengthMs': best.lengthMs,
        'volume': best.volume,
        'canPlay': best.canPlay,
        'canPause': best.canPause,
        'canGoNext': best.canGoNext,
        'canGoPrevious': best.canGoPrevious,
        'canSeek': best.canSeek,
        'artPath': albumArtPathFor(bestDevice, best.player),
      }),
    );
  }

  /// A transport command from the system media controls,
  /// routed to the mirrored desktop player. SeekTo arrives in
  /// milliseconds, SetVolume in percent; the daemon answers
  /// every command with a fresh state packet, which re-syncs
  /// the session, so nothing is updated optimistically here.
  void _handleRemoteMediaControl(String action, int value) {
    final deviceId = _mirroredDeviceId;
    final player = _mirroredPlayer;
    final conn = deviceId == null ? null : _connections[deviceId];
    if (deviceId == null || player == null || conn == null) return;
    if (!pluginSettings.isEnabled(deviceId, 'mpris')) return;
    unawaited(() async {
      try {
        switch (action) {
          case 'Play' ||
              'Pause' ||
              'PlayPause' ||
              'Next' ||
              'Previous' ||
              'Stop':
            await conn.sendMprisAction(player, action);
          case 'SeekTo':
            await conn.sendMprisSetPosition(player, value * 1000);
          case 'SetVolume':
            await conn.sendMprisVolume(player, value);
        }
      } catch (e) {
        _logLine('System media control failed: $e');
      }
    }());
  }

  /// M3: ask a device for its player list. State packets arrive on
  /// their own afterwards (the daemon pushes them when players
  /// appear, change, or answer an action).
  Future<void> requestMprisPlayers(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.requestMprisPlayerList();
    } catch (e) {
      _logLine('Failed to request player list: $e');
    }
    notifyListeners();
  }

  /// M3: pick which desktop player the multimedia page controls.
  /// The page also asks for a fresh state right away.
  Future<void> selectMprisPlayer(String deviceId, String player) async {
    _selectedPlayers[deviceId] = player;
    _syncRemoteMediaSession();
    final conn = _connections[deviceId];
    if (conn != null) {
      try {
        await conn.requestMprisNowPlaying(player);
      } catch (e) {
        _logLine('Failed to request player status: $e');
      }
    }
    notifyListeners();
  }

  /// M3: send a playback action to the selected player.
  Future<void> sendMprisAction(String deviceId, String action) async {
    final conn = _connections[deviceId];
    final player = _selectedPlayers[deviceId];
    if (conn == null || player == null) return;
    try {
      await conn.sendMprisAction(player, action);
    } catch (e) {
      _logLine('Multimedia control failed: $e');
    }
    notifyListeners();
  }

  /// M3: set the selected player's volume, 0..100.
  Future<void> setMprisVolume(String deviceId, int volume) async {
    final conn = _connections[deviceId];
    final player = _selectedPlayers[deviceId];
    if (conn == null || player == null) return;
    try {
      await conn.sendMprisVolume(player, volume);
    } catch (e) {
      _logLine('Failed to set volume: $e');
    }
    notifyListeners();
  }

  /// M3: seek the selected player relative to now, in seconds
  /// (negative seeks back; the daemon takes microseconds).
  Future<void> seekMpris(String deviceId, int seconds) async {
    final conn = _connections[deviceId];
    final player = _selectedPlayers[deviceId];
    if (conn == null || player == null) return;
    try {
      await conn.sendMprisSeek(player, seconds * 1000000);
    } catch (e) {
      _logLine('Seek failed: $e');
    }
    notifyListeners();
  }

  /// M3: jump the selected player to an absolute position, in seconds.
  Future<void> setMprisPosition(String deviceId, int seconds) async {
    final conn = _connections[deviceId];
    final player = _selectedPlayers[deviceId];
    if (conn == null || player == null) return;
    try {
      await conn.sendMprisSetPosition(player, seconds * 1000000);
    } catch (e) {
      _logLine('Failed to set position: $e');
    }
    notifyListeners();
  }

  /// M3: ask a device for its predefined command list.
  Future<void> requestRunCommands(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.requestRunCommandList();
    } catch (e) {
      _logLine('Failed to request command list: $e');
    }
    notifyListeners();
  }

  /// M3: run one predefined command on a device by its key. Output
  /// streams back as runcommand.output packets.
  Future<void> runCommand(String deviceId, String key) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.runRemoteCommand(key);
    } catch (e) {
      _logLine('Run command failed: $e');
    }
    notifyListeners();
  }

  /// M3: stop every command this phone started on a device.
  Future<void> stopCommands(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.stopRemoteCommands();
    } catch (e) {
      _logLine('Stop commands failed: $e');
    }
    notifyListeners();
  }

  /// M3: ask the desktop to open its command editor.
  Future<void> requestCommandSetup(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.requestRunCommandSetup();
    } catch (e) {
      _logLine('Failed to open command editor: $e');
    }
    notifyListeners();
  }

  /// M4: move the desktop pointer by a relative delta. High-frequency
  /// traffic: successes stay silent, failures are logged.
  Future<void> sendMousepadMove(String deviceId, double dx, double dy) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadMove(dx, dy);
    } catch (e) {
      _logLine('Pointer move failed: $e');
    }
  }

  /// M4: scroll by a relative delta (positive dy scrolls down).
  Future<void> sendMousepadScroll(String deviceId, double dx, double dy) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadScroll(dx, dy);
    } catch (e) {
      _logLine('Scroll failed: $e');
    }
  }

  /// M4: click one mouse button.
  Future<void> sendMousepadClick(String deviceId, MousepadClick click) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadClick(click);
    } catch (e) {
      _logLine('Click failed: $e');
    }
    notifyListeners();
  }

  /// M4: press the left button down (true) or let it up (false).
  Future<void> sendMousepadHold(String deviceId, bool down) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadHold(down);
    } catch (e) {
      _logLine('Click hold failed: $e');
    }
    notifyListeners();
  }

  /// M4: type one printable character, with optional modifiers.
  Future<void> sendMousepadKey(
    String deviceId,
    String char, [
    MousepadModifiers modifiers = const MousepadModifiers(),
  ]) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadKey(char, modifiers);
    } catch (e) {
      _logLine('Typing failed: $e');
    }
    notifyListeners();
  }

  /// M4: type a whole string at once.
  Future<void> sendMousepadType(String deviceId, String text) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadType(text);
    } catch (e) {
      _logLine('Type text failed: $e');
    }
    notifyListeners();
  }

  /// M4: press one special key by its daemon code, with optional
  /// modifiers.
  Future<void> sendMousepadSpecialKey(
    String deviceId,
    int code, [
    MousepadModifiers modifiers = const MousepadModifiers(),
  ]) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendMousepadSpecialKey(code, modifiers);
    } catch (e) {
      _logLine('Special key failed: $e');
    }
    notifyListeners();
  }

  /// M5: move the presenter dot by a relative delta (fractions of
  /// the session monitor). High-frequency traffic: successes stay
  /// silent, failures are logged.
  Future<void> sendPresenterMove(String deviceId, double dx, double dy) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendPresenterMove(dx, dy);
    } catch (e) {
      _logLine('Presenter pointer move failed: $e');
    }
  }

  /// M5: end the presenter session and hide the dot.
  Future<void> stopPresenter(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendPresenterStop();
    } catch (e) {
      _logLine('Presenter stop failed: $e');
    }
    notifyListeners();
  }

  /// M5: ask the desktop for its monitor list (HyprConnect
  /// extension; a stock desktop never answers).
  Future<void> requestPresenterMonitors(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.requestPresenterMonitors();
    } catch (e) {
      _logLine('Failed to request monitor list: $e');
    }
    notifyListeners();
  }

  /// M5: pin the presenter pointer to one monitor (null = automatic).
  /// The stored value updates right away; the daemon confirms it by
  /// answering with the updated monitor list packet.
  Future<void> setPresenterMonitor(String deviceId, String? monitor) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    _presenterMonitors[deviceId] = monitor;
    try {
      await conn.setPresenterMonitor(monitor);
    } catch (e) {
      _logLine('Failed to set presenter monitor: $e');
    }
    notifyListeners();
  }

  /// M5: next slide (stock: mousepad specialKey 9, PageDown).
  Future<void> presenterNext(String deviceId) async {
    await sendMousepadSpecialKey(deviceId, PresenterKeys.next);
  }

  /// M5: previous slide (stock: mousepad specialKey 8, PageUp).
  Future<void> presenterPrevious(String deviceId) async {
    await sendMousepadSpecialKey(deviceId, PresenterKeys.previous);
  }

  /// M5: start fullscreen (stock: mousepad specialKey 25, F5).
  Future<void> presenterFullscreen(String deviceId) async {
    await sendMousepadSpecialKey(deviceId, PresenterKeys.fullscreen);
  }

  /// M5: exit the presentation (stock: mousepad specialKey 14, Esc).
  Future<void> presenterEscape(String deviceId) async {
    await sendMousepadSpecialKey(deviceId, PresenterKeys.escape);
  }

  /// M5: save presenter notes for a device, on this phone only.
  /// Without a notes file (tests) the text is kept in memory.
  Future<void> savePresenterNotes(String deviceId, String text) async {
    _presenterNotes[deviceId] = text;
    final file = _notesFile;
    if (file != null) {
      try {
        await file.writeAsString(jsonEncode(_presenterNotes));
      } catch (e) {
        _logLine('Failed to save presenter notes: $e');
      }
    }
    notifyListeners();
  }

  /// Send clipboard content to a device. Returns false when there is
  /// no connection or the content is empty; over-long content throws
  /// (the daemon would silently drop it).
  Future<bool> sendClipboard(String deviceId, String content) async {
    final conn = _connections[deviceId];
    if (conn == null || content.isEmpty) return false;
    _lastClipboardSent = content;
    try {
      await conn.sendClipboard(content);
      _logLine(
        'Clipboard sent to ${conn.remoteName} '
        '(${content.length} characters)',
      );
      notifyListeners();
      return true;
    } catch (e) {
      _logLine('Clipboard failed: $e');
      notifyListeners();
      rethrow;
    }
  }

  /// Send a file to a device. [bytes] is streamed to the peer's
  /// payload connection; [onProgress] reports bytes sent.
  Future<void> sendFile(
    String deviceId, {
    required String filename,
    required int size,
    required Stream<List<int>> bytes,
    void Function(int sent)? onProgress,
  }) async {
    final conn = _connections[deviceId];
    if (conn == null) throw StateError('not connected');
    try {
      await conn.sendFile(
        filename: filename,
        size: size,
        bytes: bytes,
        onProgress: onProgress,
      );
      _logLine('File sent to ${conn.remoteName}: $filename ($size bytes)');
    } catch (e) {
      _logLine('File failed: $e');
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  /// Current system clipboard text, or null when it holds no text.
  Future<String?> readClipboardText() async {
    final data = await Clipboard.getData('text/plain');
    return data?.text;
  }

  Future<void> sendPing(String deviceId, [String? message]) async {
    final conn = _connections[deviceId];
    if (conn == null) return;
    try {
      await conn.sendPing(message ?? 'Hello from HyprConnect');
      _logLine('Ping sent to ${conn.remoteName}');
    } catch (e) {
      _logLine('Ping failed: $e');
    }
    notifyListeners();
  }

  /// Unpair and drop the connection; the device stays listed.
  Future<void> unpair(String deviceId) async {
    final conn = _connections.remove(deviceId);
    if (conn == null) return;
    _syncRemoteMediaSession();
    try {
      await conn.unpair();
      _logLine('Unpaired from ${conn.remoteName}');
    } catch (e) {
      _logLine('Unpair failed: $e');
    }
    notifyListeners();
  }

  /// Switch a plugin on or off for one device. The tile and the
  /// settings page update at once; the filtered capability list
  /// applies to the next connection to that device.
  Future<void> setPluginEnabled(
    String deviceId,
    String pluginId,
    bool enabled,
  ) async {
    await pluginSettings.setEnabled(deviceId, pluginId, enabled);
    final conn = _connections[deviceId];
    if (conn != null) {
      conn.disabledPlugins = pluginSettings.disabledPluginsFor(deviceId);
    }
    if (pluginId == 'mpris') _syncRemoteMediaSession();
    if (enabled && conn != null && conn.isPaired) {
      // Turning a batch-2 plugin on mid-connection takes
      // effect at once, not only on the next reconnect.
      if (pluginId == 'receivenotifications') {
        unawaited(
          _sendQuietly(
            conn,
            Packet.now('kdeconnect.notification.request', {'request': true}),
          ),
        );
      } else if (pluginId == 'systemvolume') {
        unawaited(_publishPhoneSinks(conn));
      } else if (pluginId == 'connectivityreport') {
        unawaited(_sendConnectivityReport(conn, force: true));
      } else if (pluginId == 'lockdevice') {
        unawaited(_sendLockState(conn));
      }
    }
    notifyListeners();
  }

  // ---- Share sheet ------------------------------------------------

  void _onShareIntent(Map<String, dynamic> share) {
    final files = <({String path, String name, int size})>[];
    final rawFiles = share['files'];
    if (rawFiles is List) {
      for (final entry in rawFiles) {
        if (entry is Map) {
          final path = entry['path'] as String?;
          final name = entry['name'] as String?;
          if (path != null && name != null) {
            files.add((
              path: path,
              name: name,
              size: (entry['size'] as num?)?.toInt() ?? 0,
            ));
          }
        }
      }
    }
    final pending = PendingShare(text: share['text'] as String?, files: files);
    if (pending.isEmpty) return;
    _pendingShare = pending;
    _logLine(
      'Shared into HyprConnect: ${files.length} file(s)'
      '${pending.text != null ? ' plus text' : ''}',
    );
    notifyListeners();
  }

  /// Devices a share can go to right now: paired, connected,
  /// and with the share plugin enabled.
  List<DeviceListEntry> get shareTargets {
    final ids = _pluginTargets('share')
        .map((conn) => conn.remoteDeviceId)
        .whereType<String>()
        .toSet();
    return entries.where((entry) => ids.contains(entry.deviceId)).toList();
  }

  /// Send the pending share to one device: files through the
  /// payload channel, text as a url share when it is a link
  /// and as a text share otherwise, like the stock app.
  /// Returns false when there is nothing to send or the device
  /// is not reachable; the pending share is cleared either way
  /// once sending was attempted.
  Future<bool> sendPendingShare(String deviceId) async {
    final pending = _pendingShare;
    final conn = _connections[deviceId];
    if (pending == null || conn == null || !conn.isPaired) return false;
    _pendingShare = null;
    notifyListeners();
    var ok = true;
    try {
      for (final file in pending.files) {
        final staged = File(file.path);
        final size = file.size > 0 ? file.size : await staged.length();
        await conn.sendFile(
          filename: file.name,
          size: size,
          bytes: staged.openRead(),
        );
        _logLine('Shared file sent to ${conn.remoteName}: ${file.name}');
      }
      final text = pending.text?.trim();
      if (text != null && text.isNotEmpty) {
        final uri = Uri.tryParse(text);
        final isUrl =
            uri != null &&
            (uri.scheme == 'http' || uri.scheme == 'https') &&
            uri.host.isNotEmpty &&
            !text.contains(RegExp(r'\s'));
        if (isUrl) {
          await conn.sendShareUrl(text);
        } else {
          await conn.sendShareText(text);
        }
        _logLine(
          'Shared ${isUrl ? 'link' : 'text'} sent to ${conn.remoteName}',
        );
      }
    } catch (e) {
      ok = false;
      _logLine('Share to ${conn.remoteName} failed: $e');
    } finally {
      await _cleanupShareFiles(pending);
      notifyListeners();
    }
    return ok;
  }

  /// Drop the pending share without sending it.
  Future<void> dismissPendingShare() async {
    final pending = _pendingShare;
    _pendingShare = null;
    notifyListeners();
    if (pending != null) await _cleanupShareFiles(pending);
  }

  Future<void> _cleanupShareFiles(PendingShare pending) async {
    for (final file in pending.files) {
      try {
        await File(file.path).delete();
      } catch (_) {}
    }
  }

  // ---- Notification filter -----------------------------------------

  Future<void> setNotificationFilterMode(NotificationFilterMode mode) async {
    await notificationFilter.setMode(mode);
    notifyListeners();
  }

  Future<void> setNotificationFilterSelected(
    String packageName,
    bool selected,
  ) async {
    await notificationFilter.setSelected(packageName, selected);
    notifyListeners();
  }

  // ---- Batch 3: photo, shared input, trusted networks, Bluetooth ----

  /// The desktop asked for a photo (kdeconnect.photo). Capture
  /// through the system camera, then stream the image to the
  /// payload port the request named; a request without a port
  /// gets the share shape instead (we name a port and the
  /// desktop fetches). Cancelling the camera sends nothing.
  Future<void> _handlePhotoRequest(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    if (!pluginSettings.isEnabled(id, 'photo')) {
      _logLine('Photo request from ${conn.remoteName} dropped (plugin off)');
      return;
    }
    _logLine('Photo requested by ${conn.remoteName}');
    final path = await NativeBridge.capturePhoto();
    if (path == null) {
      _logLine('Photo capture cancelled');
      return;
    }
    final file = File(path);
    final port = (packet.payloadTransferInfo?['port'] as num?)?.toInt();
    try {
      if (port != null) {
        await conn.sendStreamToPayloadPort(
          port: port,
          bytes: file.openRead(),
        );
      } else {
        await conn.sendPayloadPacket(
          type: 'kdeconnect.photo',
          body: {'filename': path.split('/').last},
          size: await file.length(),
          bytes: file.openRead(),
        );
      }
      _logLine('Photo sent to ${conn.remoteName}');
    } catch (e) {
      _logLine('Photo send failed: $e');
    }
  }

  /// Take a photo now and send it to one desktop, unasked (the
  /// device-page photo tile).
  Future<bool> sendPhoto(String deviceId) async {
    final conn = _connections[deviceId];
    if (conn == null || !conn.isPaired) return false;
    final path = await NativeBridge.capturePhoto();
    if (path == null) return false;
    final file = File(path);
    try {
      await conn.sendPayloadPacket(
        type: 'kdeconnect.photo',
        body: {'filename': path.split('/').last},
        size: await file.length(),
        bytes: file.openRead(),
      );
      _logLine('Photo sent to ${conn.remoteName}');
      notifyListeners();
      return true;
    } catch (e) {
      _logLine('Photo send failed: $e');
      return false;
    }
  }

  /// Desktop keyboard/mouse input for this phone
  /// (kdeconnect.mousepad.request in the desktop-to-phone
  /// direction). Applied by the accessibility receiver; without
  /// that grant the packets are dropped and logged once in a
  /// while, never queued.
  DateTime? _lastInputDropLog;
  Future<void> _handleRemoteInput(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    if (!pluginSettings.isEnabled(id, 'shareinputdevices')) return;
    final applied = await NativeBridge.remoteInput(packet.body);
    if (!applied) {
      final now = DateTime.now();
      if (_lastInputDropLog == null ||
          now.difference(_lastInputDropLog!) > const Duration(seconds: 30)) {
        _lastInputDropLog = now;
        _logLine(
          'Remote input from ${conn.remoteName} not applied '
          '(accessibility receiver off?)',
        );
      }
    }
  }

  /// The desktop wants to start or stop sharing its input
  /// devices. Answer with whether this phone can accept input
  /// right now (accessibility receiver enabled), in the stock
  /// kdeconnect.shareinputdevices shape.
  Future<void> _handleShareInputRequest(
    DeviceConnection conn,
    Packet packet,
  ) async {
    final id = conn.remoteDeviceId;
    if (id == null || !conn.isPaired) return;
    final status = await NativeBridge.accessibilityStatus();
    final enabled = status['enabled'] == true;
    _logLine(
      'Share input ${packet.body['request'] == true ? 'started' : 'stopped'} '
      'by ${conn.remoteName}; receiver ${enabled ? 'ready' : 'not enabled'}',
    );
    await _sendQuietly(
      conn,
      Packet.now('kdeconnect.shareinputdevices', {'state': enabled}),
    );
    await _sendQuietly(
      conn,
      Packet.now('kdeconnect.mousepad.keyboardstate', {'state': enabled}),
    );
  }

  /// Re-read the SSID and apply the trusted-networks gate:
  /// advertising stops and live connections close on an
  /// untrusted network, both resume on a trusted one. Returns
  /// whether the network is allowed.
  Future<bool> _refreshNetworkGate() async {
    if (!batch3.trustedEnabled) {
      _networkAllowed = true;
      _discovery?.advertising = true;
      return true;
    }
    final info = await NativeBridge.currentSsid();
    _currentSsid = info['ssid'] as String?;
    final allowed = batch3.networkAllowed(_currentSsid);
    if (allowed != _networkAllowed) {
      _logLine(
        allowed
            ? 'Trusted network "${_currentSsid ?? ''}": connecting allowed'
            : 'Untrusted network "${_currentSsid ?? 'unknown'}": '
                  'not advertising or connecting',
      );
    }
    _networkAllowed = allowed;
    _discovery?.advertising = allowed;
    if (!allowed && _connections.isNotEmpty) {
      for (final conn in _connections.values.toList()) {
        unawaited(conn.close());
      }
      _connections.clear();
      _syncRemoteMediaSession();
    }
    if (allowed) {
      _discovery?.broadcastIdentity();
      for (final device in _found.values) {
        _maybeAutoConnect(device);
      }
    }
    notifyListeners();
    return allowed;
  }

  Future<void> setTrustedNetworksEnabled(bool enabled) async {
    await batch3.setTrustedEnabled(enabled);
    await _refreshNetworkGate();
    notifyListeners();
  }

  Future<void> addTrustedSsid(String ssid) async {
    await batch3.addTrustedSsid(ssid);
    await _refreshNetworkGate();
    notifyListeners();
  }

  Future<void> removeTrustedSsid(String ssid) async {
    await batch3.removeTrustedSsid(ssid);
    await _refreshNetworkGate();
    notifyListeners();
  }

  String _identityLine() {
    final identity = _identity;
    final listener = _listener;
    if (identity == null || listener == null) return '';
    return Packet.identity(
      deviceId: identity.deviceId,
      deviceName: identity.deviceName,
      tcpPort: listener.port,
    ).toLine();
  }

  Future<void> _startBluetooth() async {
    final state = await NativeBridge.bluetoothStart(_identityLine());
    _logLine('Bluetooth backend: ${state ?? 'unavailable'}');
    notifyListeners();
  }

  Future<void> setBluetoothEnabled(bool enabled) async {
    await batch3.setBluetoothEnabled(enabled);
    if (enabled) {
      await _startBluetooth();
    } else {
      await NativeBridge.bluetoothStop();
      _logLine('Bluetooth backend: off');
    }
    notifyListeners();
  }

  Future<String?> bluetoothConnectBonded() async {
    final state = await NativeBridge.bluetoothConnectBonded(_identityLine());
    _logLine('Bluetooth connect bonded: ${state ?? 'unavailable'}');
    notifyListeners();
    return state;
  }

  @override
  void dispose() {
    _batteryTimer?.cancel();
    _networkGateTimer?.cancel();
    unawaited(NativeBridge.updateRemoteMediaSession(null));
    for (final conn in _connections.values) {
      unawaited(conn.close());
    }
    unawaited(_discovery?.stop());
    unawaited(_listener?.stop());
    super.dispose();
  }
}
