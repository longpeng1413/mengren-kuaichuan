import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/discovery/discovered_device.dart';
import 'package:lan_transfer/src/discovery/peer_address_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

DiscoveredDevice _offline() => DiscoveredDevice.offline(
  deviceId: 'phone-1',
  displayName: '手机',
  platform: 'android',
  lastSeen: DateTime(2026, 12, 1, 17, 38),
);

DiscoveredDevice _online() => DiscoveredDevice(
  deviceId: 'phone-1',
  displayName: '手机',
  platform: 'android',
  address: InternetAddress('192.168.0.104'),
  transferPort: 53318,
  lastSeen: DateTime(2026, 12, 1, 17, 40),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('remembers the last LAN address of a peer', () async {
    final store = KnownPeerAddressStore();
    expect(await store.load(), isEmpty);

    final seenAt = DateTime.utc(2026, 12, 1, 17, 38);
    await store.save({
      'phone-1': PeerAddress(
        address: '192.168.0.104',
        port: 53318,
        lastSeen: seenAt,
      ),
    });

    final reloaded = await KnownPeerAddressStore().load();
    expect(reloaded['phone-1']?.address, '192.168.0.104');
    expect(reloaded['phone-1']?.port, 53318);
    expect(reloaded['phone-1']?.lastSeen.toUtc(), seenAt);
  });

  test('a send uses the remembered address while discovery has no peer', () {
    // The phone dropped the PC from its device list 6 seconds before the user
    // picked a picture; the address it used a moment ago still works.
    final remembered = PeerAddress(
      address: '192.168.0.103',
      port: 53318,
      lastSeen: DateTime(2026, 12, 1, 17, 38, 25),
    );
    final device = fallbackDeviceForSend(
      requested: _offline(),
      online: null,
      remembered: remembered,
    );

    expect(device, isNotNull);
    expect(device!.address.address, '192.168.0.103');
    expect(device.transferPort, 53318);
    expect(device.connectionMode, DeviceConnectionMode.direct);
    expect(device.isOffline, isFalse);
  });

  test('a discovered peer wins over the remembered address', () {
    final device = fallbackDeviceForSend(
      requested: _offline(),
      online: _online(),
      remembered: PeerAddress(
        address: '192.168.0.103',
        port: 53318,
        lastSeen: DateTime(2026, 12, 1, 17, 38, 25),
      ),
    );
    expect(device!.address.address, '192.168.0.104');
  });

  test('without any address the send still queues', () {
    expect(
      fallbackDeviceForSend(
        requested: _offline(),
        online: null,
        remembered: null,
      ),
      isNull,
    );
  });
}
