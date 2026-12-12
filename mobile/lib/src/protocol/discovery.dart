//! UDP discovery on port 1716: listen for identity broadcasts and
//! broadcast our own identity every 3 seconds, like the daemon's
//! discovery_task / announce_task (src/main.rs).
//!
//! Announces go out on every network interface, not just the
//! platform default: when this phone IS the hotspot, the default
//! network is cellular, so a plain 255.255.255.255 send never
//! reaches the hotspot subnet where the laptop sits. KDE Connect
//! enumerates interfaces for the same reason.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'identity.dart';
import 'packet.dart';

const int discoveryPort = 1716;

class DiscoveredDevice {
  final String deviceId;
  final String name;
  final String deviceType;
  final InternetAddress address;
  final int tcpPort;
  DateTime lastSeen;

  DiscoveredDevice({
    required this.deviceId,
    required this.name,
    required this.deviceType,
    required this.address,
    required this.tcpPort,
    DateTime? lastSeen,
  }) : lastSeen = lastSeen ?? DateTime.now();
}

class Discovery {
  /// The identity we announce. Not final: renaming this device
  /// swaps in an updated identity so the next broadcast carries
  /// the new name without restarting discovery.
  LocalIdentity identity;
  final int tcpPort;

  RawDatagramSocket? _socket;

  /// One sending socket per local IPv4 interface address, bound to
  /// that address so its packets leave through that interface even
  /// when it is not the default network (hotspot mode above).
  final Map<String, RawDatagramSocket> _ifaceSockets = {};
  bool _refreshingIfaces = false;

  /// Trusted networks gate: while false, identity broadcasts
  /// stop, so paired desktops neither see nor reach this phone
  /// on an untrusted network. Listening continues, so returning
  /// to a trusted network is noticed at once.
  bool advertising = true;

  Timer? _timer;
  final _controller = StreamController<DiscoveredDevice>.broadcast();

  Discovery({required this.identity, required this.tcpPort});

  Stream<DiscoveredDevice> get devices => _controller.stream;

  Future<void> start() async {
    _socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      discoveryPort,
      reuseAddress: true,
    );
    _socket!.broadcastEnabled = true;
    _socket!.listen(_onEvent);
    await _refreshInterfaceSockets();
    broadcastIdentity();
    _timer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => broadcastIdentity(),
    );
  }

  /// Keep the per-interface sockets in sync with the addresses the
  /// phone currently has; interfaces appear and disappear as Wi-Fi
  /// and hotspot modes change.
  Future<void> _refreshInterfaceSockets() async {
    if (_refreshingIfaces) return;
    _refreshingIfaces = true;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final wanted = <String, InternetAddress>{};
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          wanted[addr.address] = addr;
        }
      }
      for (final stale
          in _ifaceSockets.keys.where((a) => !wanted.containsKey(a)).toList()) {
        _ifaceSockets.remove(stale)?.close();
      }
      for (final entry in wanted.entries) {
        if (_ifaceSockets.containsKey(entry.key)) continue;
        try {
          final s = await RawDatagramSocket.bind(entry.value, 0);
          s.broadcastEnabled = true;
          _ifaceSockets[entry.key] = s;
        } catch (_) {
          // An interface that refuses a bound socket is skipped;
          // the remaining interfaces still announce.
        }
      }
    } catch (_) {
      // Enumeration failing must never take discovery down.
    } finally {
      _refreshingIfaces = false;
    }
  }

  /// The /24 broadcast address for an interface address. Hotspot
  /// and home LAN subnets here are /24; the limited broadcast sent
  /// alongside covers anything wider.
  InternetAddress _subnetBroadcast(InternetAddress address) {
    final parts = address.address.split('.');
    if (parts.length == 4) {
      return InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255');
    }
    return InternetAddress('255.255.255.255');
  }

  List<int> _identityData() {
    final packet = Packet.identity(
      deviceId: identity.deviceId,
      deviceName: identity.deviceName,
      tcpPort: tcpPort,
    );
    return utf8.encode(jsonEncode(packet.toJson()));
  }

  void broadcastIdentity() {
    if (!advertising) return;
    unawaited(_refreshInterfaceSockets());
    final data = _identityData();
    final socket = _socket;
    if (socket != null) {
      socket.send(data, InternetAddress('255.255.255.255'), discoveryPort);
    }
    for (final entry in _ifaceSockets.entries) {
      entry.value.send(data, InternetAddress('255.255.255.255'), discoveryPort);
      entry.value.send(
        data,
        _subnetBroadcast(entry.value.address),
        discoveryPort,
      );
    }
  }

  /// Announce ourselves straight to one address instead of the
  /// broadcast address: the "add device by IP" path, for desktops
  /// the broadcast cannot reach. A desktop that hears it connects
  /// back when it wants a channel (the daemon does exactly that
  /// for unpaired devices), so a few repeats are enough.
  Future<void> probeAddress(InternetAddress address) async {
    final data = _identityData();
    final sockets = <RawDatagramSocket>[
      ?_socket,
      // Send via the interface on the target's subnet too, so the
      // probe still leaves the right interface when the target is
      // only reachable through a non-default network (hotspot).
      for (final entry in _ifaceSockets.entries)
        if (_subnetBroadcast(entry.value.address).address ==
            _subnetBroadcast(address).address)
          entry.value,
    ];
    for (var i = 0; i < 3; i++) {
      for (final s in sockets) {
        s.send(data, address, discoveryPort);
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }

  void _onEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _socket;
    if (socket == null) return;
    Datagram? datagram;
    while ((datagram = socket.receive()) != null) {
      _onDatagram(datagram!);
    }
  }

  void _onDatagram(Datagram datagram) {
    try {
      final json = jsonDecode(utf8.decode(datagram.data));
      if (json is! Map<String, dynamic>) return;
      final packet = Packet.fromJson(json);
      if (packet.type != 'kdeconnect.identity') return;
      final deviceId = packet.body['deviceId'] as String?;
      if (deviceId == null || !LocalIdentity.validDeviceId(deviceId)) return;
      if (deviceId == identity.deviceId) return;
      final tcpPort = (packet.body['tcpPort'] as num?)?.toInt();
      if (tcpPort == null) return;
      _controller.add(
        DiscoveredDevice(
          deviceId: deviceId,
          name: packet.body['deviceName'] as String? ?? '',
          deviceType: packet.body['deviceType'] as String? ?? '',
          address: datagram.address,
          tcpPort: tcpPort,
        ),
      );
    } catch (_) {
      // A malformed broadcast is ignored, like the daemon does.
    }
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _socket?.close();
    _socket = null;
    for (final s in _ifaceSockets.values) {
      s.close();
    }
    _ifaceSockets.clear();
  }
}
