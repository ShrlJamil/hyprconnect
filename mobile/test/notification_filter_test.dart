import 'package:flutter_test/flutter_test.dart';
import 'package:hyprconnect_mobile/src/settings/notification_filter.dart';

void main() {
  test('all mode mirrors everything', () {
    final filter = NotificationFilter.inMemory();
    expect(filter.allows('com.example.app'), isTrue);
    expect(filter.allows(''), isTrue);
  });

  test('block mode drops only selected apps', () async {
    final filter = NotificationFilter.inMemory();
    await filter.setMode(NotificationFilterMode.blockSelected);
    await filter.setSelected('com.example.noisy', true);
    expect(filter.allows('com.example.noisy'), isFalse);
    expect(filter.allows('com.example.quiet'), isTrue);
  });

  test('allow mode mirrors only selected apps', () async {
    final filter = NotificationFilter.inMemory();
    await filter.setMode(NotificationFilterMode.allowSelected);
    await filter.setSelected('com.example.chat', true);
    expect(filter.allows('com.example.chat'), isTrue);
    expect(filter.allows('com.example.other'), isFalse);
    // Unattributed notifications still pass.
    expect(filter.allows(''), isTrue);
  });
}
