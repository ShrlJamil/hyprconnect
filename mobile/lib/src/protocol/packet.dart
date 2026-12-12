//! Wire packets: newline-delimited JSON objects, KDE Connect style.
//! Mirrors the daemon's src/packet.rs (same field names, same framing).

import 'dart:convert';

/// Packet types this app advertises, mirrored from the daemon's
/// capability lists (phone perspective: what the phone receives vs sends).
class Capabilities {
  /// Types the phone accepts.
  static const List<String> incoming = [
    'kdeconnect.ping',
    'kdeconnect.clipboard',
    'kdeconnect.clipboard.connect',
    'kdeconnect.share.request',
    'kdeconnect.notification.request',
    'kdeconnect.notification.reply',
    'kdeconnect.notification.action',
    'kdeconnect.mpris.request',
    'kdeconnect.systemvolume',
    'kdeconnect.sftp.request',
    'kdeconnect.battery.request',
    'kdeconnect.findmyphone.request',
    'kdeconnect.runcommand',
    'kdeconnect.mousepad.request',
    'kdeconnect.presenter',
    // Batch 2: desktop notifications for this phone, requests
    // for this phone's volume sinks, and lock requests/state.
    'kdeconnect.notification',
    'kdeconnect.systemvolume.request',
    'kdeconnect.lock',
    'kdeconnect.lock.request',
    // Batch 3: the desktop asks for a photo, asks this phone to
    // accept its keyboard and mouse (the input itself rides
    // kdeconnect.mousepad.request, already listed), and reports
    // its shared-input and keyboard state.
    'kdeconnect.photo',
    'kdeconnect.shareinputdevices',
    'kdeconnect.shareinputdevices.request',
    'kdeconnect.mousepad.keyboardstate',
  ];

  /// Types the phone sends.
  static const List<String> outgoing = [
    'kdeconnect.ping',
    'kdeconnect.clipboard',
    'kdeconnect.clipboard.connect',
    'kdeconnect.share.request',
    'kdeconnect.notification',
    'kdeconnect.mpris',
    'kdeconnect.mpris.request',
    'kdeconnect.systemvolume.request',
    'kdeconnect.sftp',
    'kdeconnect.presenter',
    'kdeconnect.mousepad.request',
    'kdeconnect.runcommand.request',
    'kdeconnect.runcommand.output',
    'kdeconnect.battery',
    // Batch 2: this phone's sinks, desktop notifications
    // request, ring/lock requests for the desktop, lock state,
    // and the cellular connectivity report.
    'kdeconnect.systemvolume',
    'kdeconnect.notification.request',
    'kdeconnect.findthisdevice.request',
    'kdeconnect.lock',
    'kdeconnect.lock.request',
    'kdeconnect.connectivity_report',
    // Batch 3: a photo for the desktop, this phone's
    // shared-input acceptance and keyboard state, and a request
    // for the desktop to share its input devices.
    'kdeconnect.photo',
    'kdeconnect.shareinputdevices',
    'kdeconnect.shareinputdevices.request',
    'kdeconnect.mousepad.keyboardstate',
  ];
}

/// Which user-facing plugin a packet type belongs to, mirroring
/// the daemon's plugin_for_packet_dir (src/packet.rs) from the
/// phone's perspective. Null means core traffic that is never
/// gated: identity, pairing, ping, and the runcommand packets
/// (the daemon maps those to no plugin either). Direction
/// matters for the notification packets: phone -> desktop is
/// the notification plugin, desktop -> phone is
/// receivenotifications, and a notification.request means
/// "send me yours" in whichever direction it travels.
String? pluginForPacketType(String type, {bool incoming = true}) {
  return switch (type) {
    'kdeconnect.clipboard' || 'kdeconnect.clipboard.connect' => 'clipboard',
    'kdeconnect.share.request' => 'share',
    'kdeconnect.notification' =>
      incoming ? 'receivenotifications' : 'notification',
    'kdeconnect.notification.request' =>
      incoming ? 'notification' : 'receivenotifications',
    'kdeconnect.notification.action' ||
    'kdeconnect.notification.reply' => 'notification',
    'kdeconnect.mpris' || 'kdeconnect.mpris.request' => 'mpris',
    'kdeconnect.systemvolume' ||
    'kdeconnect.systemvolume.request' => 'systemvolume',
    'kdeconnect.sftp' || 'kdeconnect.sftp.request' => 'sftp',
    'kdeconnect.presenter' => 'presenter',
    'kdeconnect.mousepad.request' => 'remoteinput',
    'kdeconnect.battery' || 'kdeconnect.battery.request' => 'battery',
    'kdeconnect.findmyphone.request' => 'findmyphone',
    'kdeconnect.findthisdevice.request' ||
    'kdeconnect.findthisdevice' => 'findthisdevice',
    'kdeconnect.lock' || 'kdeconnect.lock.request' => 'lockdevice',
    'kdeconnect.connectivity_report' => 'connectivityreport',
    'kdeconnect.photo' => 'photo',
    'kdeconnect.shareinputdevices' ||
    'kdeconnect.shareinputdevices.request' ||
    'kdeconnect.mousepad.keyboardstate' => 'shareinputdevices',
    _ => null,
  };
}

class Packet {
  final int id;
  final String type;
  final Map<String, dynamic> body;
  final int? payloadSize;
  final Map<String, dynamic>? payloadTransferInfo;

  const Packet({
    required this.id,
    required this.type,
    required this.body,
    this.payloadSize,
    this.payloadTransferInfo,
  });

  factory Packet.now(String type, [Map<String, dynamic> body = const {}]) {
    return Packet(
      id: DateTime.now().millisecondsSinceEpoch,
      type: type,
      body: body,
    );
  }

  factory Packet.fromJson(Map<String, dynamic> json) {
    return Packet(
      id: (json['id'] as num?)?.toInt() ?? 0,
      type: json['type'] as String? ?? '',
      body: (json['body'] as Map?)?.cast<String, dynamic>() ?? {},
      payloadSize: (json['payloadSize'] as num?)?.toInt(),
      payloadTransferInfo: (json['payloadTransferInfo'] as Map?)
          ?.cast<String, dynamic>(),
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{'id': id, 'type': type, 'body': body};
    if (payloadSize != null) map['payloadSize'] = payloadSize;
    if (payloadTransferInfo != null) {
      map['payloadTransferInfo'] = payloadTransferInfo;
    }
    return map;
  }

  /// One newline-terminated line, the wire framing.
  String toLine() => '${jsonEncode(toJson())}\n';

  static Packet identity({
    required String deviceId,
    required String deviceName,
    required int tcpPort,
    Set<String> disabledPlugins = const {},
  }) {
    // A disabled plugin drops its packet types from the advertised
    // capabilities, exactly like the daemon's capabilities() filter.
    // With no disabled plugins the lists are unchanged.
    bool kept(String type, bool incoming) {
      final plugin = pluginForPacketType(type, incoming: incoming);
      return plugin == null || !disabledPlugins.contains(plugin);
    }

    return Packet.now('kdeconnect.identity', {
      'deviceId': deviceId,
      'deviceName': deviceName,
      'deviceType': 'phone',
      'incomingCapabilities': Capabilities.incoming
          .where((t) => kept(t, true))
          .toList(),
      'outgoingCapabilities': Capabilities.outgoing
          .where((t) => kept(t, false))
          .toList(),
      'protocolVersion': 7,
      'tcpPort': tcpPort,
    });
  }

  static Packet pair(bool pair) {
    return Packet.now('kdeconnect.pair', {'pair': pair});
  }

  static Packet ping([String? message]) {
    return Packet.now(
      'kdeconnect.ping',
      message == null ? {} : {'message': message},
    );
  }
}
