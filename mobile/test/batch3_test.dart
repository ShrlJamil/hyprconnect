import 'package:flutter_test/flutter_test.dart';
import 'package:hyprconnect_mobile/src/settings/batch3_prefs.dart';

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
        ssidAllowed(
          enabled: true,
          trustedSsids: const ['Home'],
          currentSsid: null,
        ),
        isFalse,
      );
      expect(
        ssidAllowed(enabled: true, trustedSsids: const [], currentSsid: 'Home'),
        isFalse,
      );
    });
  });
}
