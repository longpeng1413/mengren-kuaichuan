import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/network/local_network_service.dart';
import 'package:lan_transfer/src/pairing/pairing_page.dart';
import 'package:qr_flutter/qr_flutter.dart';

void main() {
  group('local network addresses', () {
    test('accepts local-network IPv4 ranges only', () {
      expect(isUsableLanIpv4('192.168.43.1'), isTrue);
      expect(isUsableLanIpv4('10.42.0.1'), isTrue);
      expect(isUsableLanIpv4('172.20.10.2'), isTrue);
      expect(isUsableLanIpv4('169.254.8.9'), isTrue);
      expect(isUsableLanIpv4('100.96.1.2'), isTrue);
      expect(isUsableLanIpv4('8.8.8.8'), isFalse);
      expect(isUsableLanIpv4('192.168.1.999'), isFalse);
    });

    test('calculates directed broadcasts from the actual prefix', () {
      expect(calculateIpv4Broadcast('192.168.43.1', 24), '192.168.43.255');
      expect(calculateIpv4Broadcast('192.168.0.65', 23), '192.168.1.255');
      expect(calculateIpv4Broadcast('172.20.10.2', 28), '172.20.10.15');
      expect(calculateIpv4Broadcast('10.42.7.12', 16), '10.42.255.255');
      expect(calculateIpv4Broadcast('10.42.7.12', 32), isNull);
    });

    test('rejects cellular interfaces and prioritizes hotspot interfaces', () {
      expect(isLikelyLanInterface('rmnet_data0'), isFalse);
      expect(isLikelyLanInterface('ccmni0'), isFalse);
      expect(isLikelyLanInterface('wlan0'), isTrue);
      expect(isLikelyLanInterface('ap0'), isTrue);
      expect(isLikelyHotspotInterface('ap0'), isTrue);

      final sorted = sortAndDeduplicateNetworkAddresses(const [
        LocalNetworkAddress(
          interfaceName: 'Ethernet',
          address: '192.168.1.30',
          prefixLength: 24,
        ),
        LocalNetworkAddress(
          interfaceName: 'ap0',
          address: '192.168.43.1',
          prefixLength: 24,
        ),
        LocalNetworkAddress(
          interfaceName: 'duplicate',
          address: '192.168.43.1',
          prefixLength: 24,
        ),
      ]);

      expect(sorted.map((item) => item.address), [
        '192.168.43.1',
        '192.168.1.30',
      ]);
    });

    test('Windows prefers a physical LAN over an external switch or APIPA', () {
      final sorted = sortAndDeduplicateNetworkAddresses(const [
        LocalNetworkAddress(
          interfaceName: 'vEthernet (External)',
          address: '192.168.0.5',
          prefixLength: 24,
        ),
        LocalNetworkAddress(
          interfaceName: 'Ethernet 2',
          address: '169.254.1.5',
          prefixLength: 16,
        ),
        LocalNetworkAddress(
          interfaceName: '以太网',
          address: '192.168.0.109',
          prefixLength: 24,
        ),
        LocalNetworkAddress(
          interfaceName: 'Ethernet',
          address: '10.0.0.1',
          prefixLength: 24,
        ),
      ], isWindows: true);
      expect(sorted.map((item) => item.address), [
        '192.168.0.109',
        '10.0.0.1',
        '192.168.0.5',
        '169.254.1.5',
      ]);
    });

    testWidgets('Windows pairing page uses the physical LAN address', (
      tester,
    ) async {
      const networkChannel = MethodChannel(
        'com.personal.lantransfer.lan_transfer/files',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(networkChannel, (call) async {
        expect(call.method, 'networkInterfaces');
        return [
          {
            'name': 'vEthernet (Default Switch)',
            'address': '172.31.64.1',
            'prefixLength': 20,
          },
          {'name': 'SSTAP 1', 'address': '10.198.75.60', 'prefixLength': 24},
          {'name': 'Meta', 'address': '172.20.1.1', 'prefixLength': 24},
          {'name': '以太网', 'address': '192.168.0.109', 'prefixLength': 24},
        ];
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(networkChannel, null),
      );
      final addresses = await const LocalNetworkService().listAddresses();
      expect(addresses.map((item) => item.address), ['192.168.0.109']);
      expect(discoveryBroadcastTargets(addresses).map((item) => item.address), [
        '255.255.255.255',
        '192.168.0.255',
      ]);

      await tester.pumpWidget(
        MaterialApp(
          home: PairingPage(
            pairingCode: '123456',
            port: 53318,
            onConnect: (_) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsOneWidget);
      expect(find.textContaining('192.168.0.109:53318'), findsOneWidget);
      expect(find.byType(DropdownButton<String>), findsNothing);
    }, skip: !Platform.isWindows);

    test('announces to global and every directed broadcast once', () {
      final targets = discoveryBroadcastTargets(const [
        LocalNetworkAddress(
          interfaceName: 'ap0',
          address: '192.168.43.1',
          prefixLength: 24,
          broadcastAddress: '192.168.43.255',
        ),
        LocalNetworkAddress(
          interfaceName: 'wlan0',
          address: '192.168.43.20',
          prefixLength: 24,
          broadcastAddress: '192.168.43.255',
        ),
        LocalNetworkAddress(
          interfaceName: 'Ethernet',
          address: '10.1.2.3',
          prefixLength: 24,
        ),
      ]);

      expect(targets.map((target) => target.address), [
        '255.255.255.255',
        '192.168.43.255',
        '10.1.2.255',
      ]);
    });
  });
}
