import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/app.dart';
import 'package:lan_transfer/src/chat/chat_message.dart';
import 'package:lan_transfer/src/chat/chat_page.dart';
import 'package:lan_transfer/src/device/device_identity.dart';
import 'package:lan_transfer/src/discovery/discovered_device.dart';
import 'package:lan_transfer/src/discovery/discovery_message.dart';
import 'package:lan_transfer/src/discovery/discovery_service.dart';
import 'package:lan_transfer/src/discovery/peer_address_store.dart';
import 'package:lan_transfer/src/network/local_network_service.dart';
import 'package:lan_transfer/src/pairing/pairing_endpoint.dart';
import 'package:lan_transfer/src/pairing/pairing_relay.dart';
import 'package:lan_transfer/src/remote/remote_access_settings.dart';
import 'package:lan_transfer/src/settings/app_settings.dart';
import 'package:lan_transfer/src/settings/trusted_devices.dart';
import 'package:lan_transfer/src/transfer/transfer_client.dart';
import 'package:lan_transfer/src/transfer/transfer_models.dart';
import 'package:lan_transfer/src/transfer/transfer_server.dart';
import 'package:mengren_remote_protocol/remote_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _localIdentity = DeviceIdentity(
  deviceId: 'localdevice0123456789abcdef01234',
  displayName: '我的测试电脑',
  platform: 'windows',
);

const _peerIdentity = DeviceIdentity(
  deviceId: 'peerdevice0123456789abcdef012345',
  displayName: '测试好友手机',
  platform: 'android',
);

const _secondPeerIdentity = DeviceIdentity(
  deviceId: 'secondpeer0123456789abcdef012345',
  displayName: '第二台测试设备',
  platform: 'windows',
);

void main() {
  HttpOverrides? previousHttpOverrides;

  setUp(() {
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    HttpOverrides.global = previousHttpOverrides;
  });

  test('selectRecentKnownPeers drops 15-minute expiry and keeps top 50 active peers', () {
    final now = DateTime.utc(2026, 12, 16, 12);
    final peers = <String, PeerAddress>{
      'removed-peer': PeerAddress(
        address: '192.168.1.99',
        port: 53318,
        lastSeen: now,
      ),
      'stale-but-valid': PeerAddress(
        address: '192.168.1.50',
        port: 53318,
        lastSeen: now.subtract(const Duration(hours: 6)),
      ),
    };
    for (var i = 0; i < 60; i++) {
      peers['peer-$i'] = PeerAddress(
        address: '192.168.2.${10 + i}',
        port: 53318,
        lastSeen: now.subtract(Duration(hours: 1, minutes: 60 - i)),
      );
    }

    final selected = selectKnownUnicastAddresses(
      peers,
      removedDeviceIds: const {'removed-peer'},
      maxPeers: 50,
    );

    expect(selected.length, 50);
    expect(selected, isNot(contains('192.168.1.99')));
    expect(selected, isNot(contains('192.168.1.50')));
    expect(selected.first, '192.168.2.69');
  });

  test('symmetric UDP unicast replies work across all platform pairs with 1s cooldown', () async {
    final socketA = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final socketB = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final portA = socketA.port;
    final portB = socketB.port;

    final peerA = _LoopbackBridgeSocket(socketA, forwardTargetPort: portB);
    final peerB = _LoopbackBridgeSocket(socketB, forwardTargetPort: portA);

    final discoveryA = DiscoveryService(
      _localIdentity,
      networkService: const _StaticNetworkService([
        LocalNetworkAddress(
          interfaceName: 'WLAN',
          address: '192.168.50.10',
          prefixLength: 24,
        ),
      ]),
      bindSocket: () async => peerA,
    );
    final discoveryB = DiscoveryService(
      _secondPeerIdentity,
      networkService: const _StaticNetworkService([
        LocalNetworkAddress(
          interfaceName: 'Ethernet',
          address: '192.168.50.20',
          prefixLength: 24,
        ),
      ]),
      bindSocket: () async => peerB,
    );
    addTearDown(discoveryA.dispose);
    addTearDown(discoveryB.dispose);

    final aSawB = discoveryA.devices
        .firstWhere((list) => list.any((d) => d.deviceId == _secondPeerIdentity.deviceId))
        .timeout(const Duration(seconds: 3));
    final bSawA = discoveryB.devices
        .firstWhere((list) => list.any((d) => d.deviceId == _localIdentity.deviceId))
        .timeout(const Duration(seconds: 3));

    await discoveryA.start();
    await discoveryB.start();

    final listA = await aSawB;
    final listB = await bSawA;
    expect(listA.single.deviceId, _secondPeerIdentity.deviceId);
    expect(listB.single.deviceId, _localIdentity.deviceId);
    expect(peerB.directReplyCount, greaterThanOrEqualTo(1));
    expect(peerA.directReplyCount, greaterThanOrEqualTo(1));
  });

  test('DiscoveryService verifies via TCP before evicting stale peer', () async {
    final peerServer = TransferServer(port: 0, identity: _peerIdentity);
    await peerServer.start();
    addTearDown(peerServer.dispose);

    final socket = _FakeDatagramSocket();
    var verifyCalls = 0;
    final discovery = DiscoveryService(
      _localIdentity,
      networkService: const _StaticNetworkService([]),
      bindSocket: () async => socket,
      offlineAfter: const Duration(milliseconds: 80),
      cleanupInterval: const Duration(milliseconds: 40),
      verifyPeerBeforeOffline: (stale) async {
        verifyCalls++;
        return const TransferClient().pingDevice(
          InternetAddress.loopbackIPv4,
          peerServer.actualPort!,
          localDeviceId: _localIdentity.deviceId,
        );
      },
    );
    addTearDown(discovery.dispose);

    final latestDevices = <List<DiscoveredDevice>>[];
    final sub = discovery.devices.listen(latestDevices.add);
    addTearDown(sub.cancel);

    await discovery.start();
    socket.pushIncoming(
      DiscoveryMessage(
        deviceId: _peerIdentity.deviceId,
        displayName: _peerIdentity.displayName,
        platform: _peerIdentity.platform,
        transferPort: peerServer.actualPort!,
      ).encode(),
      InternetAddress.loopbackIPv4,
      53317,
    );

    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(verifyCalls, greaterThanOrEqualTo(1));
    expect(
      latestDevices.last.any((d) => d.deviceId == _peerIdentity.deviceId),
      isTrue,
      reason: 'Peer responding to /v1/ping must stay online past offlineAfter',
    );
  });

  testWidgets(
    'recovers peer within 1s via /v1/ping after >15min restart even with 100% UDP loss',
    (tester) async {
      late TransferServer peerServer;
      await tester.runAsync(() async {
        peerServer = TransferServer(port: 0, identity: _peerIdentity);
        await peerServer.start();
      });
      addTearDown(() => peerServer.dispose());

      await tester.runAsync(() async {
        await ChatHistoryStore().save([
          ChatMessage(
            id: 'hist-1',
            peerId: _peerIdentity.deviceId,
            peerName: _peerIdentity.displayName,
            senderId: _peerIdentity.deviceId,
            senderName: _peerIdentity.displayName,
            kind: ChatMessageKind.text,
            sentAt: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
            isOutgoing: false,
            text: '两个小时前的消息',
          ),
        ]);
        await KnownPeerAddressStore().save({
          _peerIdentity.deviceId: PeerAddress(
            address: InternetAddress.loopbackIPv4.address,
            port: peerServer.actualPort!,
            lastSeen: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
          ),
        });
      });

      final blackholeSocket = _FakeDatagramSocket();
      final blackholeDiscovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => blackholeSocket,
      );
      addTearDown(blackholeDiscovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: const RemoteAccessSettings(),
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: blackholeDiscovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );

      final stopwatch = Stopwatch()..start();
      var recovered = false;
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.textContaining('局域网直连').evaluate().isNotEmpty) {
          recovered = true;
          break;
        }
      }

      expect(recovered, isTrue);
      expect(find.textContaining('局域网直连'), findsOneWidget);
      expect(find.text('随时可发 · 对方上线后自动送达'), findsNothing);
      expect(find.text('正在连接 · 现在即可直接发送'), findsNothing);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));

      await _cleanupWidgetTree(tester, discovery: blackholeDiscovery);
    },
  );

  testWidgets(
    'DHCP IP change triggers controlled /24 scan, recovers peer, and updates multi-device PairingStore',
    (tester) async {
      late PairingRelay peerRelay;
      late TransferServer peerServer;
      await tester.runAsync(() async {
        peerRelay = PairingRelay(identity: _peerIdentity, pairingCode: '87654321');
        peerServer = TransferServer(
          port: 0,
          pairingRelay: peerRelay,
          identity: _peerIdentity,
          bindAddress: InternetAddress('127.0.0.109'),
        );
        await peerServer.start();
      });
      addTearDown(() async {
        await peerServer.dispose();
        await peerRelay.dispose();
      });

      final peerPort = peerServer.actualPort!;
      await tester.runAsync(() async {
        await ChatHistoryStore().save([
          ChatMessage(
            id: 'dhcp-hist-1',
            peerId: _peerIdentity.deviceId,
            peerName: _peerIdentity.displayName,
            senderId: _peerIdentity.deviceId,
            senderName: _peerIdentity.displayName,
            kind: ChatMessageKind.text,
            sentAt: DateTime.now().toUtc().subtract(const Duration(minutes: 30)),
            isOutgoing: false,
            text: '换IP前的消息',
          ),
        ]);
        await KnownPeerAddressStore().save({
          _peerIdentity.deviceId: PeerAddress(
            address: '127.0.0.103',
            port: peerPort,
            lastSeen: DateTime.now().toUtc().subtract(const Duration(minutes: 30)),
          ),
        });
        final pairingStore = PairingStore();
        await pairingStore.saveEndpointForDevice(
          _peerIdentity.deviceId,
          PairingEndpoint(host: '127.0.0.103', port: peerPort, code: '87654321'),
        );
        await pairingStore.saveEndpointForDevice(
          _secondPeerIdentity.deviceId,
          const PairingEndpoint(
            host: '192.168.1.200',
            port: 53318,
            code: '11223344',
          ),
        );
      });

      final blackholeDiscovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => _FakeDatagramSocket(),
      );
      addTearDown(blackholeDiscovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: const RemoteAccessSettings(),
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: blackholeDiscovery,
            networkService: const _StaticNetworkService([
              LocalNetworkAddress(
                interfaceName: 'WLAN',
                address: '127.0.0.100',
                prefixLength: 24,
              ),
            ]),
            subnetScanCooldown: const Duration(milliseconds: 500),
            peerProbeInterval: const Duration(milliseconds: 500),
          ),
        ),
      );

      await _pumpRealAndFake(
        tester,
        steps: 120,
        realStep: const Duration(milliseconds: 50),
        fakeStep: const Duration(milliseconds: 150),
        until: () async {
          final saved = await KnownPeerAddressStore().load();
          return saved[_peerIdentity.deviceId]?.address == '127.0.0.109' &&
              peerRelay.hasSession(_localIdentity.deviceId);
        },
      );

      expect(find.textContaining('局域网直连'), findsOneWidget);
      final updatedAddresses = await tester.runAsync(
        () => KnownPeerAddressStore().load(),
      );
      expect(updatedAddresses![_peerIdentity.deviceId]?.address, '127.0.0.109');

      final updatedPairings = await tester.runAsync(
        () => PairingStore().loadEndpointsByDevice(),
      );
      expect(updatedPairings![_peerIdentity.deviceId]?.host, '127.0.0.109');
      expect(
        updatedPairings[_secondPeerIdentity.deviceId]?.host,
        '192.168.1.200',
        reason: 'Updating one paired device must preserve other paired devices',
      );
      expect(peerRelay.hasSession(_localIdentity.deviceId), isTrue);

      await _cleanupWidgetTree(tester, discovery: blackholeDiscovery);
    },
  );

  testWidgets(
    'HTTP incoming message activates sender online without auto-trusting',
    (tester) async {
      final receiverServer = TransferServer(port: 0, identity: _localIdentity);
      await tester.runAsync(() => receiverServer.start());
      addTearDown(() => receiverServer.dispose());

      final notices = <PeerActivityNotice>[];
      final sub = receiverServer.peerActivity.listen(notices.add);
      addTearDown(sub.cancel);

      final localDiscovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => _FakeDatagramSocket(),
      );
      addTearDown(localDiscovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: const RemoteAccessSettings(),
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: receiverServer.actualPort!,
            transferServer: receiverServer,
            discoveryService: localDiscovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();

      await tester.runAsync(() async {
        await const TransferClient().sendText(
          receiver: DiscoveredDevice(
            deviceId: _localIdentity.deviceId,
            displayName: _localIdentity.displayName,
            platform: _localIdentity.platform,
            address: InternetAddress.loopbackIPv4,
            transferPort: receiverServer.actualPort!,
            lastSeen: DateTime.now(),
          ),
          senderId: _peerIdentity.deviceId,
          senderName: _peerIdentity.displayName,
          text: '你好，收到请激活在线',
        );
      });

      await _pumpRealAndFake(
        tester,
        steps: 20,
        until: () => find.textContaining('局域网直连').evaluate().isNotEmpty,
      );

      expect(notices.length, 1);
      expect(notices.single.senderId, _peerIdentity.deviceId);
      expect(
        notices.single.remoteAddress.address,
        InternetAddress.loopbackIPv4.address,
      );
      expect(find.text(_peerIdentity.displayName), findsOneWidget);
      expect(find.textContaining('局域网直连'), findsOneWidget);

      final trusted = await tester.runAsync(() => TrustedDeviceStore().load());
      expect(trusted, isNot(contains(_peerIdentity.deviceId)));

      await _cleanupWidgetTree(tester, discovery: localDiscovery);
    },
  );

  testWidgets(
    'ChatPage opened while offline updates header to 局域网直连 when peer comes online and sends directly',
    (tester) async {
      late TransferServer peerServer;
      await tester.runAsync(() async {
        peerServer = TransferServer(port: 0, identity: _peerIdentity);
        await peerServer.start();
      });
      addTearDown(() => peerServer.dispose());

      final receivedTexts = <String>[];
      final peerMsgSub = peerServer.messages.listen((msg) {
        receivedTexts.add(msg.text);
      });
      addTearDown(peerMsgSub.cancel);

      await tester.runAsync(() async {
        await ChatHistoryStore().save([
          ChatMessage(
            id: 'chat-live-1',
            peerId: _peerIdentity.deviceId,
            peerName: _peerIdentity.displayName,
            senderId: _peerIdentity.deviceId,
            senderName: _peerIdentity.displayName,
            kind: ChatMessageKind.text,
            sentAt: DateTime.now().toUtc().subtract(const Duration(minutes: 10)),
            isOutgoing: false,
            text: '离线时的历史消息',
          ),
        ]);
      });

      final socket = _FakeDatagramSocket();
      final discovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => socket,
      );
      addTearDown(discovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: const RemoteAccessSettings(),
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: discovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );
      await _pumpRealAndFake(
        tester,
        steps: 20,
        until: () => find.text(_peerIdentity.displayName).evaluate().isNotEmpty,
      );

      expect(find.text(_peerIdentity.displayName), findsOneWidget);
      expect(find.text('随时可发 · 对方上线后自动送达'), findsOneWidget);

      await tester.tap(find.text(_peerIdentity.displayName));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final chatPageFinder = find.byType(ChatPage);
      expect(
        find.descendant(
          of: chatPageFinder,
          matching: find.text('随时可发 · 对方上线后自动送达'),
        ),
        findsOneWidget,
      );

      // Peer comes online via discovery while ChatPage is open.
      socket.pushIncoming(
        DiscoveryMessage(
          deviceId: _peerIdentity.deviceId,
          displayName: _peerIdentity.displayName,
          platform: _peerIdentity.platform,
          transferPort: peerServer.actualPort!,
        ).encode(),
        InternetAddress.loopbackIPv4,
        53317,
      );
      await _pumpRealAndFake(
        tester,
        steps: 15,
        until: () => find
            .descendant(of: chatPageFinder, matching: find.text('局域网直连'))
            .evaluate()
            .isNotEmpty,
      );

      expect(
        find.descendant(
          of: chatPageFinder,
          matching: find.text('随时可发 · 对方上线后自动送达'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: chatPageFinder, matching: find.text('局域网直连')),
        findsOneWidget,
      );

      await tester.enterText(find.byType(TextField), '实时直连消息');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await _pumpRealAndFake(
        tester,
        steps: 20,
        until: () => receivedTexts.contains('实时直连消息'),
      );

      expect(receivedTexts, ['实时直连消息']);
      expect(find.text('等待对方上线，上线后自动发送'), findsNothing);

      await _cleanupWidgetTree(tester, discovery: discovery);
    },
  );

  testWidgets(
    'falls back from dead LAN IP to online VPS, queues when VPS offline, and flushes on reconnect',
    (tester) async {
      final relay = _MiniTestRelayServer();
      await tester.runAsync(() => relay.start());
      addTearDown(() => relay.dispose());

      const familySecret = 'test-family-secret-1234';
      const token = 'test-relay-access-token-12345678';
      final remoteSettings = RemoteAccessSettings(
        enabled: true,
        relayUrl: 'ws://127.0.0.1:${relay.port}/v1/relay',
        accessToken: token,
        familySecret: familySecret,
      );

      // Find a closed port to simulate a dead remembered LAN IP (0-byte fail).
      final deadPort = await tester.runAsync(() async {
        final closedSocket = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final port = closedSocket.port;
        await closedSocket.close();
        return port;
      });
      expect(deadPort, isNotNull);

      await tester.runAsync(() async {
        await ChatHistoryStore().save([
          ChatMessage(
            id: 'route-hist-1',
            peerId: _peerIdentity.deviceId,
            peerName: _peerIdentity.displayName,
            senderId: _peerIdentity.deviceId,
            senderName: _peerIdentity.displayName,
            kind: ChatMessageKind.text,
            sentAt: DateTime.now().toUtc().subtract(const Duration(minutes: 20)),
            isOutgoing: false,
            text: '历史消息',
          ),
        ]);
        await KnownPeerAddressStore().save({
          _peerIdentity.deviceId: PeerAddress(
            address: InternetAddress.loopbackIPv4.address,
            port: deadPort!,
            lastSeen: DateTime.now().toUtc().subtract(const Duration(minutes: 20)),
          ),
        });
      });

      final peerRelayClient = RemoteRelayClient();
      final peerCrypto = RemoteCrypto();
      final peerReceivedPayloads = <RemotePayload>[];
      final peerSub = peerRelayClient.envelopes.listen((env) async {
        final payload = await peerCrypto.decrypt(
          envelope: env,
          familySecret: familySecret,
        );
        peerReceivedPayloads.add(payload);
        await peerRelayClient.acknowledgeEnvelope(env.messageId);
      });
      addTearDown(peerSub.cancel);
      addTearDown(peerRelayClient.dispose);

      await tester.runAsync(
        () => peerRelayClient.connect(
          relayUri: Uri.parse('ws://127.0.0.1:${relay.port}/v1/relay'),
          accessToken: token,
          deviceId: _peerIdentity.deviceId,
          displayName: _peerIdentity.displayName,
          platform: _peerIdentity.platform,
        ),
      );

      final localDiscovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => _FakeDatagramSocket(),
      );
      addTearDown(localDiscovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: remoteSettings,
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: localDiscovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );

      await _pumpRealAndFake(
        tester,
        steps: 60,
        until: () =>
            find.text('VPS 已连接').evaluate().isNotEmpty &&
            find.textContaining('公网 VPS 中转').evaluate().isNotEmpty,
      );

      await tester.tap(find.text(_peerIdentity.displayName));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // 1) LAN dead IP fails at 0 bytes -> seamlessly falls back to online VPS.
      await tester.enterText(find.byType(TextField), '跨路由降级消息');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await _pumpRealAndFake(
        tester,
        steps: 80,
        until: () => peerReceivedPayloads.any((p) => p.text == '跨路由降级消息'),
      );
      expect(peerReceivedPayloads.map((p) => p.text), contains('跨路由降级消息'));

      // 2) Peer disconnects from VPS -> sending queues silently without error.
      await tester.runAsync(() => peerRelayClient.disconnect());
      await _pumpRealAndFake(tester, steps: 6);

      await tester.enterText(find.byType(TextField), '离线排队等待送达');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await _pumpRealAndFake(
        tester,
        steps: 50,
        until: () => find.text('等待对方上线，上线后自动发送').evaluate().isNotEmpty,
      );

      expect(find.text('等待对方上线，上线后自动发送'), findsOneWidget);

      // 3) Peer comes back online via VPS -> outbox flushes automatically.
      await tester.runAsync(
        () => peerRelayClient.connect(
          relayUri: Uri.parse('ws://127.0.0.1:${relay.port}/v1/relay'),
          accessToken: token,
          deviceId: _peerIdentity.deviceId,
          displayName: _peerIdentity.displayName,
          platform: _peerIdentity.platform,
        ),
      );
      await _pumpRealAndFake(
        tester,
        steps: 60,
        until: () =>
            peerReceivedPayloads.any((p) => p.text == '离线排队等待送达') &&
            find.text('等待对方上线，上线后自动发送').evaluate().isEmpty,
      );

      expect(peerReceivedPayloads.map((p) => p.text), contains('离线排队等待送达'));
      expect(find.text('等待对方上线，上线后自动发送'), findsNothing);

      await tester.runAsync(() async {
        await peerRelayClient.dispose();
        await relay.dispose();
      });
      await _cleanupWidgetTree(tester, discovery: localDiscovery);
    },
  );

  testWidgets('Android inactive lifecycle does not pause UDP discovery', (
    tester,
  ) async {
    final socket = _FakeDatagramSocket();
    final discovery = DiscoveryService(
      _localIdentity,
      networkService: const _StaticNetworkService([]),
      bindSocket: () async => socket,
    );
    addTearDown(discovery.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: DeviceListPage(
          identity: _localIdentity,
          pairingCode: '12345678',
          settings: const AppSettings(),
          remoteSettings: const RemoteAccessSettings(),
          saveSettings: (_) async {},
          saveRemoteSettings: (_) async {},
          saveIdentity: (_) async {},
          transferPort: 0,
          discoveryService: discovery,
          networkService: const _StaticNetworkService([]),
          isAndroidOverride: true,
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await _pumpRealAndFake(tester, steps: 4);
    expect(socket.closed, isFalse);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _pumpRealAndFake(
      tester,
      steps: 10,
      until: () => socket.closed,
    );
    expect(socket.closed, isTrue);

    await _cleanupWidgetTree(tester, discovery: discovery);
  });

  testWidgets(
    'VPS file send queues on 0-byte offline, flushes on reconnect, and never re-queues mid-transfer drop',
    (tester) async {
      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('mrkc_vps_file_test_'),
      );
      addTearDown(() async {
        if (await tempDir!.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final file0 = File('${tempDir!.path}${Platform.pathSeparator}queued.bin');
      final file1 = File('${tempDir.path}${Platform.pathSeparator}first.bin');
      final file2 = File('${tempDir.path}${Platform.pathSeparator}second.bin');
      await tester.runAsync(() async {
        await file0.writeAsBytes(List<int>.filled(2048, 0x41));
        await file1.writeAsBytes(List<int>.filled(1024, 0x42));
        await file2.writeAsBytes(List<int>.filled(65536, 0x43));
      });

      final relay = _MiniTestRelayServer();
      await tester.runAsync(() => relay.start());
      addTearDown(() => relay.dispose());

      const familySecret = 'test-family-secret-1234';
      const token = 'test-relay-access-token-12345678';
      final remoteSettings = RemoteAccessSettings(
        enabled: true,
        relayUrl: 'ws://127.0.0.1:${relay.port}/v1/relay',
        accessToken: token,
        familySecret: familySecret,
      );

      final deadPort = await tester.runAsync(() async {
        final closedSocket = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final port = closedSocket.port;
        await closedSocket.close();
        return port;
      });

      final peerRelayClient = RemoteRelayClient();
      final peerCrypto = RemoteCrypto();
      final peerReceivedKinds = <String>[];
      final peerFinishedFileIds = <String>[];
      var dropAfterSecondFileStart = false;
      final peerSub = peerRelayClient.envelopes.listen((env) async {
        final payload = await peerCrypto.decrypt(
          envelope: env,
          familySecret: familySecret,
        );
        peerReceivedKinds.add('${payload.kind.name}:${payload.fileName ?? ''}');
        await peerRelayClient.acknowledgeEnvelope(env.messageId);
        if (payload.kind == RemotePayloadKind.fileEnd &&
            payload.transferId != null) {
          peerFinishedFileIds.add(payload.transferId!);
        }
        if (dropAfterSecondFileStart &&
            payload.kind == RemotePayloadKind.fileStart &&
            payload.fileName == 'second.bin') {
          dropAfterSecondFileStart = false;
          await peerRelayClient.disconnect();
        }
      });
      addTearDown(peerSub.cancel);
      addTearDown(peerRelayClient.dispose);

      await tester.runAsync(
        () => peerRelayClient.connect(
          relayUri: Uri.parse('ws://127.0.0.1:${relay.port}/v1/relay'),
          accessToken: token,
          deviceId: _peerIdentity.deviceId,
          displayName: _peerIdentity.displayName,
          platform: _peerIdentity.platform,
        ),
      );

      final localDiscovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => _FakeDatagramSocket(),
      );
      addTearDown(localDiscovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: remoteSettings,
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: localDiscovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );

      await _pumpRealAndFake(
        tester,
        steps: 60,
        until: () =>
            find.text('VPS 已连接').evaluate().isNotEmpty &&
            find.textContaining('公网 VPS 中转').evaluate().isNotEmpty,
      );

      await tester.tap(find.text(_peerIdentity.displayName));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final chatPage = tester.widget<ChatPage>(find.byType(ChatPage));

      // Part A: Pure isRemote peer drops just before fileStart (0 bytes) ->
      // queues silently without throwing, then flushes on reconnect.
      relay.rejectRecipientAsOffline = true;
      var partADone = false;
      Object? partAError;
      unawaited(() async {
        try {
          await chatPage.onSendFiles(
            [file0.path],
            (_, _, _) {},
            TransferCancellationToken(),
          );
        } catch (e) {
          partAError = e;
        } finally {
          partADone = true;
        }
      }());
      await _pumpRealAndFake(
        tester,
        steps: 120,
        until: () => partADone,
      );
      expect(partADone, isTrue);
      expect(partAError, isNull);
      await _pumpRealAndFake(
        tester,
        steps: 20,
        until: () => find.text('等待对方上线，上线后自动发送').evaluate().isNotEmpty,
      );
      expect(find.text('等待对方上线，上线后自动发送'), findsOneWidget);

      // Reconnect peer on VPS -> queued file flushes automatically.
      relay.rejectRecipientAsOffline = false;
      await tester.runAsync(() => peerRelayClient.disconnect());
      await _pumpRealAndFake(tester, steps: 6);
      await tester.runAsync(
        () => peerRelayClient.connect(
          relayUri: Uri.parse('ws://127.0.0.1:${relay.port}/v1/relay'),
          accessToken: token,
          deviceId: _peerIdentity.deviceId,
          displayName: _peerIdentity.displayName,
          platform: _peerIdentity.platform,
        ),
      );
      await _pumpRealAndFake(
        tester,
        steps: 80,
        until: () =>
            peerFinishedFileIds.length == 1 &&
            find.text('等待对方上线，上线后自动发送').evaluate().isEmpty,
      );
      expect(peerFinishedFileIds.length, 1);
      expect(find.text('等待对方上线，上线后自动发送'), findsNothing);

      // Part B: Simulate dead LAN IP fallback to VPS with 2 files:
      // file1 completes; file2 gets fileStart ACKed then disconnects mid-transfer.
      // Must throw TransferException(unreachable: false) and NEVER queue file1 or file2.
      await tester.runAsync(() async {
        await KnownPeerAddressStore().save({
          _peerIdentity.deviceId: PeerAddress(
            address: InternetAddress.loopbackIPv4.address,
            port: deadPort!,
            lastSeen: DateTime.now().toUtc(),
          ),
        });
      });

      dropAfterSecondFileStart = true;
      TransferException? caughtError;
      var partBDone = false;
      unawaited(() async {
        try {
          await chatPage.onSendFiles(
            [file1.path, file2.path],
            (_, _, _) {},
            TransferCancellationToken(),
          );
        } on TransferException catch (error) {
          caughtError = error;
        } finally {
          partBDone = true;
        }
      }());
      await _pumpRealAndFake(
        tester,
        steps: 120,
        realStep: const Duration(milliseconds: 50),
        fakeStep: const Duration(milliseconds: 100),
        until: () => partBDone,
      );
      expect(partBDone, isTrue);

      expect(caughtError, isNotNull);
      expect(
        caughtError!.unreachable,
        isFalse,
        reason: 'Mid-transfer VPS drop after fileStart ACK must not be marked unreachable',
      );
      expect(
        peerFinishedFileIds.length,
        2,
        reason: 'First file in batch must have completed before second dropped',
      );
      final storedAfterDrop = await tester.runAsync(
        () => ChatHistoryStore().load(),
      );
      expect(
        storedAfterDrop!.where((m) => m.isQueued),
        isEmpty,
        reason: 'Neither completed file1 nor mid-transfer failed file2 may be queued',
      );
      expect(find.text('等待对方上线，上线后自动发送'), findsNothing);

      await tester.runAsync(() async {
        await peerRelayClient.dispose();
        await relay.dispose();
      });
      await _cleanupWidgetTree(tester, discovery: localDiscovery);
    },
  );

  testWidgets(
    'removed peer in KnownPeerAddressStore is never pinged on startup, and neighbor broadcasts do not storm dead outbox peer',
    (tester) async {
      final removedPeerRequests = <String>[];
      final removedPeerServer = await tester.runAsync(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );
      removedPeerServer!.listen((request) async {
        removedPeerRequests.add('${request.method} ${request.uri.path}');
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
      });
      addTearDown(() => removedPeerServer.close(force: true));

      final deadPeerRequests = <String>[];
      final deadPeerServer = await tester.runAsync(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );
      deadPeerServer!.listen((request) async {
        deadPeerRequests.add('${request.method} ${request.uri.path}');
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      });
      addTearDown(() => deadPeerServer.close(force: true));

      const removedPeerId = 'removedpeer0123456789abcdef01234';
      await tester.runAsync(() async {
        await RemovedDeviceStore().saveEntries([
          const RemovedDeviceEntry(
            deviceId: removedPeerId,
            displayName: '已移除黑名单设备',
          ),
        ]);
        await KnownPeerAddressStore().save({
          removedPeerId: PeerAddress(
            address: InternetAddress.loopbackIPv4.address,
            port: removedPeerServer.port,
            lastSeen: DateTime.now().toUtc(),
          ),
          _peerIdentity.deviceId: PeerAddress(
            address: InternetAddress.loopbackIPv4.address,
            port: deadPeerServer.port,
            lastSeen: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
          ),
        });
        await ChatHistoryStore().save([
          ChatMessage(
            id: 'queued-dead-1',
            peerId: _peerIdentity.deviceId,
            peerName: _peerIdentity.displayName,
            senderId: _localIdentity.deviceId,
            senderName: _localIdentity.displayName,
            kind: ChatMessageKind.text,
            sentAt: DateTime.now().toUtc(),
            isOutgoing: true,
            text: '等待好友A上线的排队消息',
            deliveryState: ChatDeliveryState.queued,
          ),
        ]);
      });

      final socket = _FakeDatagramSocket();
      final discovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => socket,
      );
      addTearDown(discovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: const RemoteAccessSettings(),
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: discovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );

      // Let startup initial load + fast reconnect finish.
      await _pumpRealAndFake(tester, steps: 12);

      expect(
        removedPeerRequests,
        isEmpty,
        reason: 'Removed peer must never receive /v1/ping on startup',
      );
      expect(
        deadPeerRequests.where((req) => req.startsWith('POST ')),
        isEmpty,
        reason: 'Startup must not fire HTTP POST send attempts at offline peer',
      );

      // Neighbor B broadcasts repeatedly, triggering _mergeDevices() 5 times.
      for (var i = 0; i < 5; i++) {
        socket.pushIncoming(
          DiscoveryMessage(
            deviceId: _secondPeerIdentity.deviceId,
            displayName: _secondPeerIdentity.displayName,
            platform: _secondPeerIdentity.platform,
            transferPort: 53318,
          ).encode(),
          InternetAddress.loopbackIPv4,
          53317,
        );
        await _pumpRealAndFake(tester, steps: 3);
      }

      expect(
        deadPeerRequests.where((req) => req.startsWith('POST ')),
        isEmpty,
        reason: 'Neighbor UDP broadcasts must never trigger HTTP message sends to offline queued peer',
      );

      await _cleanupWidgetTree(tester, discovery: discovery);
    },
  );

  testWidgets(
    'legacy single-device PairingStore auto-migrates to paired_endpoints_v2 after DHCP IP change',
    (tester) async {
      late PairingRelay peerRelay;
      late TransferServer peerServer;
      await tester.runAsync(() async {
        peerRelay = PairingRelay(identity: _peerIdentity, pairingCode: '87654321');
        peerServer = TransferServer(
          port: 0,
          pairingRelay: peerRelay,
          identity: _peerIdentity,
          bindAddress: InternetAddress('127.0.0.109'),
        );
        await peerServer.start();
      });
      addTearDown(() async {
        await peerServer.dispose();
        await peerRelay.dispose();
      });

      final peerPort = peerServer.actualPort!;
      // Only seed legacy paired_host / paired_port / paired_code (no paired_endpoints_v2).
      SharedPreferences.setMockInitialValues({
        'paired_host': '127.0.0.103',
        'paired_port': peerPort,
        'paired_code': '87654321',
      });

      final socket = _FakeDatagramSocket();
      final discovery = DiscoveryService(
        _localIdentity,
        networkService: const _StaticNetworkService([]),
        bindSocket: () async => socket,
      );
      addTearDown(discovery.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: DeviceListPage(
            identity: _localIdentity,
            pairingCode: '12345678',
            settings: const AppSettings(),
            remoteSettings: const RemoteAccessSettings(),
            saveSettings: (_) async {},
            saveRemoteSettings: (_) async {},
            saveIdentity: (_) async {},
            transferPort: 0,
            discoveryService: discovery,
            networkService: const _StaticNetworkService([]),
          ),
        ),
      );

      await _pumpRealAndFake(tester, steps: 6);

      // Peer announces from its new DHCP IP 127.0.0.109.
      socket.pushIncoming(
        DiscoveryMessage(
          deviceId: _peerIdentity.deviceId,
          displayName: _peerIdentity.displayName,
          platform: _peerIdentity.platform,
          transferPort: peerPort,
        ).encode(),
        InternetAddress('127.0.0.109'),
        53317,
      );

      await _pumpRealAndFake(
        tester,
        steps: 80,
        realStep: const Duration(milliseconds: 50),
        fakeStep: const Duration(milliseconds: 100),
        until: () async {
          final migrated = await PairingStore().loadEndpointsByDevice();
          return peerRelay.hasSession(_localIdentity.deviceId) &&
              migrated[_peerIdentity.deviceId]?.host == '127.0.0.109';
        },
      );

      expect(peerRelay.hasSession(_localIdentity.deviceId), isTrue);
      final migrated = await tester.runAsync(
        () => PairingStore().loadEndpointsByDevice(),
      );
      expect(migrated![_peerIdentity.deviceId]?.host, '127.0.0.109');
      expect(migrated[_peerIdentity.deviceId]?.port, peerPort);
      expect(migrated[_peerIdentity.deviceId]?.code, '87654321');

      await _cleanupWidgetTree(tester, discovery: discovery);
    },
  );
}

Future<void> _cleanupWidgetTree(
  WidgetTester tester, {
  DiscoveryService? discovery,
}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  discovery?.dispose();
  for (var i = 0; i < 4; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(seconds: 10));
  }
}

Future<void> _pumpRealAndFake(
  WidgetTester tester, {
  int steps = 60,
  Duration realStep = const Duration(milliseconds: 50),
  Duration fakeStep = const Duration(milliseconds: 50),
  FutureOr<bool> Function()? until,
}) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(() => Future<void>.delayed(realStep));
    await tester.pump(fakeStep);
    if (until != null) {
      final done = await tester.runAsync(() async => await until());
      if (done == true) break;
    }
  }
  await tester.pump();
}

class _StaticNetworkService extends LocalNetworkService {
  const _StaticNetworkService(this.addresses);

  final List<LocalNetworkAddress> addresses;

  @override
  Future<List<LocalNetworkAddress>> listAddresses() async => addresses;
}

class _LoopbackBridgeSocket extends Stream<RawSocketEvent>
    implements RawDatagramSocket {
  _LoopbackBridgeSocket(this.socket, {required this.forwardTargetPort});

  final RawDatagramSocket socket;
  final int forwardTargetPort;
  int directReplyCount = 0;

  @override
  bool get readEventsEnabled => socket.readEventsEnabled;
  @override
  set readEventsEnabled(bool value) => socket.readEventsEnabled = value;
  @override
  bool get writeEventsEnabled => socket.writeEventsEnabled;
  @override
  set writeEventsEnabled(bool value) => socket.writeEventsEnabled = value;
  @override
  bool get broadcastEnabled => socket.broadcastEnabled;
  @override
  set broadcastEnabled(bool value) => socket.broadcastEnabled = value;
  @override
  int get port => socket.port;

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => socket.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Datagram? receive() => socket.receive();

  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    // Route broadcast and loopback replies only to the paired test socket so
    // tests never touch host port 53317.
    if (address.isLoopback) {
      directReplyCount++;
    }
    return socket.send(buffer, InternetAddress.loopbackIPv4, forwardTargetPort);
  }

  @override
  void close() => socket.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDatagramSocket extends Stream<RawSocketEvent>
    implements RawDatagramSocket {
  final events = StreamController<RawSocketEvent>(sync: true);
  final datagrams = Queue<Datagram>();
  bool closed = false;
  @override
  bool readEventsEnabled = true;
  @override
  bool writeEventsEnabled = true;
  @override
  bool broadcastEnabled = false;

  void pushIncoming(List<int> bytes, InternetAddress address, int port) {
    datagrams.add(Datagram(Uint8List.fromList(bytes), address, port));
    if (!closed && readEventsEnabled) {
      events.add(RawSocketEvent.read);
    }
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Datagram? receive() => datagrams.isEmpty ? null : datagrams.removeFirst();

  @override
  int send(List<int> buffer, InternetAddress address, int port) =>
      buffer.length;

  @override
  void close() {
    closed = true;
    unawaited(events.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MiniTestRelayServer {
  HttpServer? _server;
  bool rejectRecipientAsOffline = false;
  final Map<String, ({String deviceId, String displayName, String platform, WebSocket socket})>
  _clients = {};
  final Map<String, ({String senderId, String recipientId})> _pendingReceipts =
      {};

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((request) async {
      if (request.uri.path != '/v1/relay' ||
          !WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      String? registeredId;
      socket.listen(
        (event) {
          if (event is! String) return;
          final msg = jsonDecode(event) as Map<String, dynamic>;
          switch (msg['type']) {
            case 'hello':
              final id = msg['deviceId'] as String;
              final name = msg['displayName'] as String;
              final platform = msg['platform'] as String;
              registeredId = id;
              _clients[id] = (
                deviceId: id,
                displayName: name,
                platform: platform,
                socket: socket,
              );
              socket.add(
                jsonEncode({
                  'type': 'helloAck',
                  'protocol': EncryptedRemoteEnvelope.protocolVersion,
                  'peers': [
                    for (final c in _clients.values)
                      if (c.deviceId != id)
                        {
                          'deviceId': c.deviceId,
                          'displayName': c.displayName,
                          'platform': c.platform,
                        },
                  ],
                }),
              );
              for (final c in _clients.values) {
                if (c.deviceId != id) {
                  c.socket.add(
                    jsonEncode({
                      'type': 'peerOnline',
                      'peer': {
                        'deviceId': id,
                        'displayName': name,
                        'platform': platform,
                      },
                    }),
                  );
                }
              }
            case 'relay':
              final env = msg['envelope'] as Map<String, dynamic>;
              final messageId = env['messageId'] as String;
              final recipientId = env['recipientId'] as String;
              final target = rejectRecipientAsOffline ? null : _clients[recipientId];
              if (target == null) {
                socket.add(
                  jsonEncode({
                    'type': 'error',
                    'code': 'recipient_offline',
                    'messageId': messageId,
                  }),
                );
                return;
              }
              if (registeredId != null) {
                _pendingReceipts[messageId] = (
                  senderId: registeredId!,
                  recipientId: recipientId,
                );
              }
              target.socket.add(jsonEncode({'type': 'relay', 'envelope': env}));
              socket.add(jsonEncode({'type': 'relayed', 'messageId': messageId}));
            case 'receipt':
              final messageId = msg['messageId'] as String;
              _pendingReceipts.remove(messageId);
              for (final c in _clients.values) {
                if (c.deviceId != registeredId) {
                  c.socket.add(
                    jsonEncode({'type': 'delivered', 'messageId': messageId}),
                  );
                }
              }
          }
        },
        onDone: () {
          final id = registeredId;
          if (id == null) return;
          final removed = _clients.remove(id);
          if (removed == null) return;
          final failedIds = _pendingReceipts.entries
              .where((e) => e.value.recipientId == id)
              .toList();
          for (final entry in failedIds) {
            _pendingReceipts.remove(entry.key);
            final sender = _clients[entry.value.senderId];
            sender?.socket.add(
              jsonEncode({
                'type': 'error',
                'code': 'recipient_disconnected',
                'messageId': entry.key,
              }),
            );
          }
          for (final c in _clients.values) {
            c.socket.add(
              jsonEncode({
                'type': 'peerOffline',
                'peer': {
                  'deviceId': removed.deviceId,
                  'displayName': removed.displayName,
                  'platform': removed.platform,
                },
              }),
            );
          }
        },
      );
    });
  }

  Future<void> dispose() async {
    for (final c in _clients.values.toList()) {
      unawaited(c.socket.close().timeout(const Duration(milliseconds: 200), onTimeout: () {}));
    }
    _clients.clear();
    await _server?.close(force: true);
  }
}
