import 'package:flutter_test/flutter_test.dart';
import 'package:hyprconnect_mobile/src/protocol/packet.dart';
import 'package:hyprconnect_mobile/src/settings/batch3_prefs.dart';
import 'package:hyprconnect_mobile/src/settings/plugin_settings.dart';

void main() {
  group('trusted networks gate', () {
    test('off allows every network, even unknown', () {
      expect(
        ssidAllowed(enabled: false, trustedSsids: const [], currentSsid: null),
        isTrue,
      );
      expect(
        ssidAllowed(
          enabled: false,
          trustedSsids: const ['Home'],
          currentSsid: 'Cafe',
        ),
        isTrue,
      );
    });

    test('on allows only listed SSIDs', () {
      expect(
        ssidAllowed(
          enabled: true,
          trustedSsids: const ['Home', 'AndroidWifi'],
          currentSsid: 'AndroidWifi',
        ),
        isTrue,
      );
      expect(
        ssidAllowed(
          enabled: true,
          trustedSsids: const ['Home'],
          currentSsid: 'Cafe',
        ),
        isFalse,
      );
      expect(
        ssidAllowed(enabled: true, trustedSsids: const ['Home'], currentSsid: null),
        isFalse,
      );
      expect(
        ssidAllowed(enabled: true, trustedSsids: const [], currentSsid: 'Home'),
        isFalse,
      );
    });
  });

  group('batch 3 capabilities', () {
    test('photo and share-input packets are advertised both ways', () {
      for (final type in [
        'kdeconnect.photo',
        'kdeconnect.shareinputdevices',
        'kdeconnect.shareinputdevices.request',
        'kdeconnect.mousepad.keyboardstate',
      ]) {
        expect(Capabilities.incoming, contains(type), reason: type);
        expect(Capabilities.outgoing, contains(type), reason: type);
      }
    });

    test('packet types map to their plugins for gating', () {
      expect(pluginForPacketType('kdeconnect.photo'), 'photo');
      expect(
        pluginForPacketType('kdeconnect.shareinputdevices.request'),
        'shareinputdevices',
      );
      expect(
        pluginForPacketType('kdeconnect.mousepad.keyboardstate'),
        'shareinputdevices',
      );
    });

    test('catalog and tiles carry the new plugins', () {
      expect(pluginById('photo'), isNotNull);
      expect(pluginById('shareinputdevices'), isNotNull);
      final tileIds = deviceTiles.map((t) => t.pluginId).toList();
      expect(tileIds, contains('photo'));
      expect(tileIds, contains('shareinputdevices'));
    });

    test('disabling photo drops it from the identity capabilities', () {
      final identity = Packet.identity(
        deviceId: 'testdevice',
        deviceName: 'Test',
        tcpPort: 1716,
        disabledPlugins: const {'photo'},
      );
      final incoming = identity.body['incomingCapabilities'] as List;
      final outgoing = identity.body['outgoingCapabilities'] as List;
      expect(incoming, isNot(contains('kdeconnect.photo')));
      expect(outgoing, isNot(contains('kdeconnect.photo')));
      expect(incoming, contains('kdeconnect.shareinputdevices'));
    });
  });
}
