import 'dart:async';
import 'dart:io';

import '../device/device_identity.dart';
import '../network/local_network_service.dart';
import 'discovered_device.dart';
import 'discovery_message.dart';

class DiscoveryService {
  DiscoveryService(
    this._identity, {
    LocalNetworkService networkService = const LocalNetworkService(),
    this._onLog,
    Future<RawDatagramSocket> Function()? bindSocket,
    this.offlineAfter = defaultOfflineAfter,
    this.cleanupInterval = const Duration(seconds: 1),
    this.localTransferPort = transferPort,
    this.verifyPeerBeforeOffline,
    // ignore: prefer_initializing_formals
  }) : _networkService = networkService,
       _socketBinder = bindSocket ?? _bindDiscoverySocket,
       _activeTransferPort = localTransferPort;

  static const discoveryPort = 53317;
  static const transferPort = 53318;
  static const defaultOfflineAfter = Duration(seconds: 15);
  static const _announceEvery = Duration(seconds: 2);
  static const _directReplyCooldown = Duration(seconds: 1);
  static const _maxDatagramsPerRead = 32;
  static const _maxEmptyReads = 8;

  DeviceIdentity _identity;
  final LocalNetworkService _networkService;
  final void Function(String message)? _onLog;
  final Future<RawDatagramSocket> Function() _socketBinder;
  final Duration offlineAfter;
  final Duration cleanupInterval;
  final int localTransferPort;
  final Future<DiscoveredDevice?> Function(DiscoveredDevice device)?
  verifyPeerBeforeOffline;
  int _activeTransferPort;
  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _socketSubscription;
  Timer? _announceTimer;
  Timer? _cleanupTimer;
  Timer? _bindRetryTimer;
  Timer? _readResumeTimer;
  Future<void>? _binding;
  int _socketGeneration = 0;
  int _emptyReads = 0;
  bool _disposed = false;
  bool _paused = false;
  bool _announcing = false;
  bool _restartingSocket = false;
  String? _lastNetworkSignature;

  final Map<String, DiscoveredDevice> _devices = {};
  final Map<String, DateTime> _lastDirectReplyAt = {};
  final Set<String> _verifyingOfflineIds = {};

  /// Addresses of peers seen recently. Broadcast delivery on Wi-Fi is lossy
  /// (a peer can vanish from the list for minutes), so the periodic
  /// announcement is also sent to these addresses directly; a phone answers
  /// with its own unicast announcement, which keeps both lists fresh.
  final Set<String> _knownPeerAddresses = {};
  final StreamController<List<DiscoveredDevice>> _devicesController =
      StreamController<List<DiscoveredDevice>>.broadcast();

  Stream<List<DiscoveredDevice>> get devices => _devicesController.stream;

  Future<void> start() async {
    if (_disposed) return;
    _paused = false;
    await _bindSocket();
    _startTimers();
    unawaited(announce());
  }

  /// Releases Android UDP work while the app is in the background. Android
  /// drops the multicast lock at that point, so continuing to broadcast can
  /// otherwise cause an endless socket-restart loop.
  Future<void> pause() async {
    if (_disposed || _paused) return;
    _paused = true;
    _announceTimer?.cancel();
    _announceTimer = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _bindRetryTimer?.cancel();
    _bindRetryTimer = null;
    await _closeSocket();
  }

  Future<void> resume() => start();

  bool get _isActive => !_disposed && !_paused;

  void _startTimers() {
    if (!_isActive) return;
    _announceTimer ??= Timer.periodic(
      _announceEvery,
      (_) => unawaited(announce()),
    );
    _cleanupTimer ??= Timer.periodic(
      cleanupInterval,
      (_) => _removeOfflineDevices(),
    );
  }

  void updateIdentity(DeviceIdentity identity) {
    _identity = identity;
    if (_isActive) unawaited(announce());
  }

  void updateTransferPort(int port) {
    if (port < 1 || port > 65535 || _activeTransferPort == port) return;
    _activeTransferPort = port;
    if (_isActive) unawaited(announce());
  }

  void updateKnownPeerAddresses(Iterable<String> addresses) {
    _knownPeerAddresses
      ..clear()
      ..addAll(addresses.where(isUsableLanIpv4));
  }

  /// Injects or refreshes a peer that was verified over TCP/HTTP so UDP
  /// discovery and direct HTTP probing share one authoritative online list.
  void reportVerifiedPeer(DiscoveredDevice device) {
    if (_disposed || device.deviceId == _identity.deviceId) return;
    if (device.transferPort < 1 || device.transferPort > 65535) return;
    final now = DateTime.now();
    _devices[device.deviceId] = DiscoveredDevice(
      deviceId: device.deviceId,
      displayName: device.displayName,
      platform: device.platform,
      address: device.address,
      transferPort: device.transferPort,
      lastSeen: now,
      connectionMode: DeviceConnectionMode.direct,
    );
    if (isUsableLanIpv4(device.address.address)) {
      _knownPeerAddresses.add(device.address.address);
    }
    _emitDevices();
  }

  void forgetPeer(String deviceId) {
    _verifyingOfflineIds.remove(deviceId);
    _lastDirectReplyAt.remove(deviceId);
    if (_devices.remove(deviceId) != null) {
      _emitDevices();
    }
  }

  Future<void> _bindSocket() {
    if (_socket != null ||
        !_isActive ||
        _restartingSocket ||
        _bindRetryTimer?.isActive == true) {
      return Future.value();
    }
    // Timer retries and announce() can overlap after sleep/network changes.
    // Publish only one socket/subscription; never orphan a previous listener.
    return _binding ??= _openSocket().whenComplete(() => _binding = null);
  }

  Future<void> _openSocket() async {
    final generation = _socketGeneration;
    try {
      final socket = await _socketBinder();
      if (!_isActive || generation != _socketGeneration) {
        socket.close();
        return;
      }
      socket.broadcastEnabled = true;
      socket.writeEventsEnabled = false;
      _emptyReads = 0;
      _socket = socket;
      _socketSubscription = socket.listen(
        (event) => _handleSocketEvent(socket, event),
        onError: (_) => unawaited(_restartSocket(socket)),
        onDone: () => unawaited(_restartSocket(socket)),
        cancelOnError: false,
      );
      _onLog?.call('discovery_socket_started port=$discoveryPort');
    } on SocketException catch (error) {
      _onLog?.call('discovery_socket_bind_failed error=${error.message}');
      if (generation == _socketGeneration) {
        _scheduleBindRetry(const Duration(seconds: 2));
      }
    }
  }

  void _handleSocketEvent(RawDatagramSocket socket, RawSocketEvent event) {
    if (event != RawSocketEvent.read ||
        !_isActive ||
        !identical(socket, _socket) ||
        !socket.readEventsEnabled) {
      return;
    }

    // The VM reissues UDP readiness via microtasks while it believes data is
    // available. Windows can report readiness but receive() return null after
    // a network change. Disable it BEFORE draining and resume via a Timer, not
    // a Future/microtask: otherwise this starves Flutter and the tray forever.
    socket.readEventsEnabled = false;
    _readResumeTimer?.cancel();
    var received = 0;
    var changed = false;
    try {
      for (; received < _maxDatagramsPerRead; received++) {
        final datagram = socket.receive();
        if (datagram == null) break;
        final message = DiscoveryMessage.tryDecode(datagram.data);
        if (message == null || message.deviceId == _identity.deviceId) continue;

        final now = DateTime.now();
        final existing = _devices[message.deviceId];
        if (existing == null) {
          _onLog?.call(
            'discovery_peer_seen peer=${message.deviceId.substring(0, 8)} '
            'address=${datagram.address.address}',
          );
        }
        _devices[message.deviceId] = existing == null
            ? DiscoveredDevice(
                deviceId: message.deviceId,
                displayName: message.displayName,
                platform: message.platform,
                address: datagram.address,
                transferPort: message.transferPort,
                lastSeen: now,
              )
            : existing.seenAgain(
                displayName: message.displayName,
                platform: message.platform,
                address: datagram.address,
                transferPort: message.transferPort,
                at: now,
              );
        if (shouldSendDirectDiscoveryReply(
          localPlatform: _identity.platform,
          peerPlatform: message.platform,
        )) {
          _replyDirectlyTo(
            message.deviceId,
            datagram.address,
            datagram.port,
            now,
          );
        }
        changed = true;
      }
    } on SocketException catch (error) {
      _onLog?.call('discovery_read_failed error=${error.message}');
      unawaited(_restartSocket(socket));
      return;
    }
    if (changed) _emitDevices();
    _emptyReads = received == 0 ? _emptyReads + 1 : 0;
    if (_emptyReads >= _maxEmptyReads) {
      _onLog?.call('discovery_read_stalled action=restart_socket');
      unawaited(_restartSocket(socket));
      return;
    }
    final delay = received == 0
        ? Duration(milliseconds: 20 * (1 << (_emptyReads - 1)))
        : Duration.zero;
    _readResumeTimer = Timer(delay, () {
      _readResumeTimer = null;
      if (_isActive && identical(socket, _socket)) {
        socket.readEventsEnabled = true;
      }
    });
  }

  void _replyDirectlyTo(
    String deviceId,
    InternetAddress address,
    int sourcePort,
    DateTime now,
  ) {
    if ((!isUsableLanIpv4(address.address) && !address.isLoopback) ||
        !shouldReplyToDiscoveryAnnouncement(
          lastReplyAt: _lastDirectReplyAt[deviceId],
          now: now,
          cooldown: _directReplyCooldown,
        )) {
      return;
    }

    final socket = _socket;
    if (socket == null) return;

    final targetPort =
        address.isLoopback && sourcePort > 0 && sourcePort != discoveryPort
        ? sourcePort
        : discoveryPort;

    // Record the attempt before sending. If the route is temporarily broken,
    // this prevents a burst of incoming announcements from causing a reply
    // loop or repeatedly hitting the same socket error.
    _lastDirectReplyAt[deviceId] = now;
    try {
      if (socket.send(_announcementBytes(), address, targetPort) <= 0) {
        _onLog?.call(
          'discovery_direct_reply_failed target=${address.address} '
          'reason=no_bytes_sent',
        );
      }
    } on SocketException catch (error) {
      _onLog?.call(
        'discovery_direct_reply_failed target=${address.address} '
        'error=${error.message}',
      );
    }
  }

  Future<void> announce() async {
    if (_announcing || !_isActive) return;
    final socket = _socket;
    if (socket == null) {
      unawaited(_bindSocket());
      return;
    }

    _announcing = true;
    try {
      final addresses = await _networkService.listAddresses();
      if (!_isActive || !identical(socket, _socket)) return;
      final targets = discoveryBroadcastTargets(addresses);
      final signature = addresses
          .map(
            (item) =>
                '${item.interfaceName}:${item.address}/${item.prefixLength}:${item.resolvedBroadcastAddress}',
          )
          .join(',');
      if (signature != _lastNetworkSignature) {
        _lastNetworkSignature = signature;
        _onLog?.call(
          'discovery_network_changed interfaces=${addresses.length} '
          'targets=${targets.map((target) => target.address).join(',')}',
        );
      }

      final bytes = _announcementBytes();
      var sentAny = false;
      for (final target in targets) {
        try {
          sentAny = socket.send(bytes, target, discoveryPort) > 0 || sentAny;
        } on SocketException catch (error) {
          _onLog?.call(
            'discovery_target_failed target=${target.address} '
            'error=${error.message}',
          );
        }
      }
      final directTargets = discoveryUnicastTargets(
        peerAddresses: [
          ..._devices.values.map((device) => device.address.address),
          ..._knownPeerAddresses,
        ],
        localAddresses: addresses.map((address) => address.address),
      );
      for (final target in directTargets) {
        try {
          sentAny = socket.send(bytes, target, discoveryPort) > 0 || sentAny;
        } on SocketException catch (error) {
          _onLog?.call(
            'discovery_unicast_failed target=${target.address} '
            'error=${error.message}',
          );
        }
      }
      if (!sentAny) {
        // A broadcast can be rejected while a phone switches networks or is
        // backgrounded. That does not mean the bound UDP socket is broken;
        // repeatedly tearing it down here previously created one restart per
        // second and could leave Android unresponsive when it returned.
        _onLog?.call('discovery_announce_skipped reason=no_broadcast_target');
      }
    } on SocketException catch (error) {
      _onLog?.call('discovery_announce_failed error=${error.message}');
    } catch (error) {
      _onLog?.call('discovery_network_scan_failed error=$error');
    } finally {
      _announcing = false;
    }
  }

  void _removeOfflineDevices() {
    if (!_isActive) return;
    final cutoff = DateTime.now().subtract(offlineAfter);
    if (verifyPeerBeforeOffline == null) {
      final before = _devices.length;
      _devices.removeWhere((_, device) => device.lastSeen.isBefore(cutoff));
      _lastDirectReplyAt.removeWhere(
        (deviceId, _) => !_devices.containsKey(deviceId),
      );
      if (_devices.length != before) _emitDevices();
      return;
    }

    final stale = _devices.values
        .where(
          (device) =>
              device.lastSeen.isBefore(cutoff) &&
              !_verifyingOfflineIds.contains(device.deviceId),
        )
        .toList(growable: false);
    for (final device in stale) {
      _verifyingOfflineIds.add(device.deviceId);
      final socket = _socket;
      if (socket != null && isUsableLanIpv4(device.address.address)) {
        try {
          socket.send(_announcementBytes(), device.address, discoveryPort);
        } on SocketException {
          // Best-effort unicast nudge before TCP /v1/ping verification.
        }
      }
      unawaited(_verifyAndEvictIfOffline(device));
    }
  }

  Future<void> _verifyAndEvictIfOffline(DiscoveredDevice stale) async {
    DiscoveredDevice? verified;
    try {
      verified = await verifyPeerBeforeOffline?.call(stale);
    } catch (_) {
      verified = null;
    } finally {
      _verifyingOfflineIds.remove(stale.deviceId);
    }
    if (!_isActive) return;
    final current = _devices[stale.deviceId];
    if (current == null || current.lastSeen.isAfter(stale.lastSeen)) {
      return;
    }
    if (verified != null && verified.deviceId == stale.deviceId) {
      reportVerifiedPeer(verified);
      return;
    }
    _devices.remove(stale.deviceId);
    _lastDirectReplyAt.remove(stale.deviceId);
    _emitDevices();
  }

  List<int> _announcementBytes() => DiscoveryMessage(
    deviceId: _identity.deviceId,
    displayName: _identity.displayName,
    platform: _identity.platform,
    transferPort: _activeTransferPort,
  ).encode();

  void _emitDevices() {
    final snapshot = _devices.values.toList()
      ..sort(
        (left, right) => left.displayName.toLowerCase().compareTo(
          right.displayName.toLowerCase(),
        ),
      );
    _devicesController.add(List.unmodifiable(snapshot));
  }

  Future<void> _restartSocket(RawDatagramSocket source) async {
    if (!_isActive || _restartingSocket || !identical(source, _socket)) return;
    _restartingSocket = true;
    try {
      _onLog?.call('discovery_socket_restart scheduled_delay_ms=2000');
      await _closeSocket();
      _scheduleBindRetry(const Duration(seconds: 2));
    } finally {
      _restartingSocket = false;
    }
  }

  Future<void> _closeSocket() async {
    _socketGeneration++;
    _readResumeTimer?.cancel();
    _readResumeTimer = null;
    final subscription = _socketSubscription;
    _socketSubscription = null;
    final socket = _socket;
    _socket = null;
    // Stop the native read microtask loop before waiting for cancellation.
    if (socket != null) {
      socket.readEventsEnabled = false;
      socket.writeEventsEnabled = false;
      socket.close();
    }
    await subscription?.cancel();
  }

  void _scheduleBindRetry(Duration delay) {
    if (!_isActive || _bindRetryTimer?.isActive == true) return;
    _bindRetryTimer = Timer(delay, () {
      _bindRetryTimer = null;
      unawaited(_bindSocket());
    });
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _announceTimer?.cancel();
    _cleanupTimer?.cancel();
    _bindRetryTimer?.cancel();
    await _closeSocket();
    await _devicesController.close();
  }
}

Future<RawDatagramSocket> _bindDiscoverySocket() => RawDatagramSocket.bind(
  InternetAddress.anyIPv4,
  DiscoveryService.discoveryPort,
  reuseAddress: true,
);

bool shouldReplyToDiscoveryAnnouncement({
  required DateTime? lastReplyAt,
  required DateTime now,
  required Duration cooldown,
}) {
  if (lastReplyAt == null || now.isBefore(lastReplyAt)) return true;
  return now.difference(lastReplyAt) >= cooldown;
}

const _supportedDiscoveryPlatforms = {'android', 'windows'};

bool shouldSendDirectDiscoveryReply({
  required String localPlatform,
  required String peerPlatform,
}) =>
    _supportedDiscoveryPlatforms.contains(localPlatform) &&
    _supportedDiscoveryPlatforms.contains(peerPlatform);

List<InternetAddress> discoveryUnicastTargets({
  required Iterable<String> peerAddresses,
  required Iterable<String> localAddresses,
}) {
  final local = localAddresses.toSet();
  final targets =
      peerAddresses
          .where(
            (address) => isUsableLanIpv4(address) && !local.contains(address),
          )
          .toSet()
          .toList()
        ..sort(compareIpv4Addresses);
  return targets.map(InternetAddress.new).toList(growable: false);
}
