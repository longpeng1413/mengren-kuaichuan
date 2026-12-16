import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mengren_remote_protocol/remote_protocol.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'chat/chat_message.dart';
import 'chat/chat_page.dart';
import 'chat/chat_read_store.dart';
import 'chat/chat_quote.dart';
import 'chat/clipboard_files.dart';
import 'chat/offline_outbox.dart';
import 'app_version.dart';
import 'background/background_receive.dart';
import 'desktop/desktop_tray_service.dart';
import 'device/device_identity.dart';
import 'diagnostics/diagnostic_log_service.dart';
import 'discovery/discovered_device.dart';
import 'discovery/device_merge.dart';
import 'discovery/discovery_service.dart';
import 'discovery/peer_address_store.dart';
import 'network/local_network_service.dart';
import 'pairing/pairing_endpoint.dart';
import 'pairing/pairing_page.dart';
import 'pairing/pairing_relay.dart';
import 'remote/remote_access_settings.dart';
import 'settings/app_settings.dart';
import 'settings/settings_page.dart';
import 'settings/trusted_devices.dart';
import 'image_view/desktop_viewer_host.dart';
import 'storage/received_file_service.dart';
import 'transfer/transfer_client.dart';
import 'transfer/transfer_models.dart';
import 'transfer/transfer_server.dart';
import 'ui/app_theme.dart';
import 'ui/device_home_view.dart';
import 'update/app_update_service.dart';
import 'update/update_flow.dart';
import 'voice/speech_service.dart';
import 'voice/voice_level.dart';
import 'voice/voice_store.dart';

part 'app_remote_transfer.dart';

typedef SaveIdentity = Future<void> Function(DeviceIdentity identity);

class LanTransferApp extends StatefulWidget {
  const LanTransferApp({
    required this.initialIdentity,
    required this.pairingCode,
    required this.initialSettings,
    required this.initialRemoteSettings,
    required this.saveSettings,
    required this.saveRemoteSettings,
    required this.saveIdentity,
    super.key,
  });

  final DeviceIdentity initialIdentity;
  final String pairingCode;
  final AppSettings initialSettings;
  final RemoteAccessSettings initialRemoteSettings;
  final Future<void> Function(AppSettings settings) saveSettings;
  final Future<void> Function(RemoteAccessSettings settings) saveRemoteSettings;
  final SaveIdentity saveIdentity;

  @override
  State<LanTransferApp> createState() => _LanTransferAppState();
}

class _LanTransferAppState extends State<LanTransferApp> {
  late DeviceIdentity _identity;
  late AppSettings _settings;
  late RemoteAccessSettings _remoteSettings;

  @override
  void initState() {
    super.initState();
    _identity = widget.initialIdentity;
    _settings = widget.initialSettings;
    _remoteSettings = widget.initialRemoteSettings;
  }

  Future<void> _saveSettings(AppSettings settings) async {
    SpeechModel.instance.applySettings(settings);
    await widget.saveSettings(settings);
    if (mounted) setState(() => _settings = settings);
  }

  Future<void> _saveIdentity(DeviceIdentity identity) async {
    await widget.saveIdentity(identity);
    if (mounted) setState(() => _identity = identity);
  }

  Future<void> _saveRemoteSettings(RemoteAccessSettings settings) async {
    await widget.saveRemoteSettings(settings);
    if (mounted) setState(() => _remoteSettings = settings);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: appVersionLabel,
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(_settings.themeColor.seedColor, Brightness.light),
      darkTheme: buildAppTheme(_settings.themeColor.seedColor, Brightness.dark),
      themeMode: _settings.themeMode.materialMode,
      home: DeviceListPage(
        identity: _identity,
        pairingCode: widget.pairingCode,
        settings: _settings,
        remoteSettings: _remoteSettings,
        saveSettings: _saveSettings,
        saveRemoteSettings: _saveRemoteSettings,
        saveIdentity: _saveIdentity,
      ),
    );
  }
}

class DeviceListPage extends StatefulWidget {
  const DeviceListPage({
    required this.identity,
    required this.pairingCode,
    required this.settings,
    required this.remoteSettings,
    required this.saveSettings,
    required this.saveRemoteSettings,
    required this.saveIdentity,
    this.transferPort = DiscoveryService.transferPort,
    this.transferServer,
    this.discoveryService,
    this.networkService = const LocalNetworkService(),
    this.remoteRelayClient,
    this.subnetScanCooldown = const Duration(seconds: 20),
    this.peerProbeInterval = const Duration(seconds: 20),
    this.isAndroidOverride,
    super.key,
  });

  final DeviceIdentity identity;
  final String pairingCode;
  final AppSettings settings;
  final RemoteAccessSettings remoteSettings;
  final SaveAppSettings saveSettings;
  final Future<void> Function(RemoteAccessSettings settings) saveRemoteSettings;
  final SaveIdentity saveIdentity;
  final int transferPort;
  final TransferServer? transferServer;
  final DiscoveryService? discoveryService;
  final LocalNetworkService networkService;
  final RemoteRelayClient? remoteRelayClient;
  final Duration subnetScanCooldown;
  final Duration peerProbeInterval;
  final bool? isAndroidOverride;

  @override
  State<DeviceListPage> createState() => _DeviceListPageState();
}

class _DeviceListPageState extends State<DeviceListPage>
    with WidgetsBindingObserver {
  late final DiscoveryService _discovery;
  late final PairingRelay _pairingRelay;
  late final TransferServer _transferServer;
  final TransferClient _transferClient = const TransferClient();
  final PairingStore _pairingStore = PairingStore();
  final RemovedDeviceStore _removedDeviceStore = RemovedDeviceStore();
  final ReceivedFileService _receivedFileService = ReceivedFileService();
  final DiagnosticLogService _diagnostics = DiagnosticLogService.instance;
  late final RemoteRelayClient _remoteRelay;
  final RemoteCryptoWorker _remoteCrypto = RemoteCryptoWorker();
  StreamSubscription<List<DiscoveredDevice>>? _devicesSubscription;
  StreamSubscription<List<DiscoveredDevice>>? _pairedDevicesSubscription;
  StreamSubscription<void>? _incomingSubscription;
  StreamSubscription<void>? _pairedIncomingSubscription;
  StreamSubscription<CompletedTransfer>? _completedSubscription;
  StreamSubscription<CompletedTransfer>? _pairedCompletedSubscription;
  StreamSubscription<IncomingTextMessage>? _messageSubscription;
  StreamSubscription<IncomingTextMessage>? _pairedMessageSubscription;
  StreamSubscription<TransferProgressUpdate>? _progressSubscription;
  StreamSubscription<TransferProgressUpdate>? _pairedProgressSubscription;
  StreamSubscription<PeerActivityNotice>? _peerActivitySubscription;
  StreamSubscription<String>? _restoreRequestSubscription;
  StreamSubscription<List<RemotePeer>>? _remotePeersSubscription;
  StreamSubscription<void>? _remoteEnvelopeSubscription;
  StreamSubscription<RemoteRelayStatus>? _remoteStatusSubscription;
  StreamSubscription<RemoteRelayException>? _remoteErrorSubscription;
  Timer? _reconnectTimer;
  Timer? _remoteReconnectTimer;
  Timer? _peerProbeTimer;
  Timer? _updateCheckTimer;
  Timer? _updatePeriodicTimer;
  final List<Timer> _pulseTimers = [];
  bool _probingKnownPeers = false;
  bool _scanningSubnet = false;
  bool _pendingPairingReconnect = false;
  DateTime? _lastSubnetScanAt;
  bool _androidInForeground = true;
  Future<void> _lifecycleTransition = Future.value();
  final ChatHistoryStore _chatStore = ChatHistoryStore();
  final ChatReadStore _chatReadStore = ChatReadStore();
  final Map<String, DateTime> _chatLastRead = {};
  final KnownPeerAddressStore _peerAddressStore = KnownPeerAddressStore();
  final Map<String, PeerAddress> _peerAddresses = {};
  DateTime? _peerAddressSavedAt;
  final Map<String, List<ChatMessage>> _chatHistory = {};
  final Map<String, ValueNotifier<List<ChatMessage>>> _chatNotifiers = {};
  final Map<String, ValueNotifier<DiscoveredDevice>> _liveDeviceNotifiers = {};
  final Map<String, ValueNotifier<bool>> _reconnectingNotifiers = {};
  final Set<String> _reconnectingPeerIds = {};
  late final VoidCallback _desktopActivatedCallback = triggerFastReconnect;
  final Map<String, ValueNotifier<TransferProgressUpdate?>>
  _incomingProgressNotifiers = {};
  final List<String> _pendingSharedFiles = [];
  final Set<String> _sharedCachePaths = {};
  final Set<String> _removedDeviceIds = {};
  final TrustedDeviceStore _trustedStore = TrustedDeviceStore();
  final Set<String> _trustedDeviceIds = {};
  final KnownDevicePlatformStore _platformStore = KnownDevicePlatformStore();
  final Map<String, String> _knownPlatforms = {};
  final Set<String> _flushingPeers = {};
  List<DiscoveredDevice> _onlineDevices = const [];
  Timer? _outboxTimer;
  int _outboxSequence = 0;
  final Map<String, String> _removedDeviceNames = {};
  PairingEndpoint? _savedPairing;
  final Map<String, PairingEndpoint> _savedPairingsByDevice = {};
  final Set<String> _triedLegacyPairingTargets = {};
  List<DiscoveredDevice> _localDevices = const [];
  List<DiscoveredDevice> _pairedDevices = const [];
  List<DiscoveredDevice> _remoteDevices = const [];
  List<DiscoveredDevice> _devices = const [];
  String? _statusError;
  String? _remoteError;
  RemoteRelayStatus _remoteStatus = RemoteRelayStatus.disconnected;
  final Map<String, _RemoteIncomingFile> _remoteIncomingFiles = {};
  final Map<String, Timer> _remoteIncomingTimeouts = {};
  final Map<String, TransferCancellationToken> _remoteOutgoingCancellations =
      {};
  final Set<String> _cancelledRemoteIncomingTransfers = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _discovery =
        widget.discoveryService ??
        DiscoveryService(
          widget.identity,
          networkService: widget.networkService,
          localTransferPort: widget.transferPort,
          onLog: (message) => unawaited(_diagnostics.log(message)),
          verifyPeerBeforeOffline: _verifyPeerBeforeOffline,
        );
    _pairingRelay = PairingRelay(
      identity: widget.identity,
      pairingCode: widget.pairingCode,
    );
    _transferServer =
        widget.transferServer ??
        TransferServer(
          port: widget.transferPort,
          pairingRelay: _pairingRelay,
          identity: widget.identity,
        );
    _remoteRelay = widget.remoteRelayClient ?? RemoteRelayClient();
    if (Platform.isWindows) {
      DesktopImageViewerHost.instance.onSend = _sendFromViewer;
      DesktopTrayService.instance.onWindowActivated = _desktopActivatedCallback;
    }
    _devicesSubscription = _discovery.devices.listen((devices) {
      if (!mounted) return;
      if (_localDevices.length != devices.length) {
        unawaited(
          _diagnostics.log('local_devices_changed count=${devices.length}'),
        );
      }
      setState(() {
        _localDevices = devices;
        _mergeDevices();
      });
    });
    _pairedDevicesSubscription = _pairingRelay.devices.listen((devices) {
      if (!mounted) return;
      final previousIds = _pairedDevices
          .map((device) => device.deviceId)
          .toSet();
      final currentIds = devices.map((device) => device.deviceId).toSet();
      if (!previousIds.containsAll(currentIds) ||
          !currentIds.containsAll(previousIds)) {
        unawaited(
          _diagnostics.log('paired_devices_changed count=${devices.length}'),
        );
      }
      setState(() {
        _pairedDevices = devices;
        _mergeDevices();
      });
    });
    _discovery.start().catchError((Object error) {
      if (mounted) {
        setState(() => _statusError = '无法启动局域网发现：$error');
      }
    });
    _incomingSubscription = _transferServer.incoming
        .asyncMap(_handleIncomingTransfer)
        .listen((_) {});
    _pairedIncomingSubscription = _pairingRelay.incoming
        .asyncMap(_handleIncomingTransfer)
        .listen((_) {});
    _completedSubscription = _transferServer.completed.listen(
      _showCompletedTransfer,
    );
    _pairedCompletedSubscription = _pairingRelay.completed.listen(
      _showCompletedTransfer,
    );
    _messageSubscription = _transferServer.messages.listen(_receiveTextMessage);
    _pairedMessageSubscription = _pairingRelay.messages.listen(
      _receiveTextMessage,
    );
    _progressSubscription = _transferServer.incomingProgress.listen(
      _receiveProgress,
    );
    _pairedProgressSubscription = _pairingRelay.incomingProgress.listen(
      _receiveProgress,
    );
    _peerActivitySubscription = _transferServer.peerActivity.listen(
      _handlePeerActivity,
    );
    // The other device paired with this one using its pairing code.
    _restoreRequestSubscription = _pairingRelay.restoreRequests.listen(
      (deviceId) => unawaited(() async {
        await _restoreRemovedDevice(deviceId, reason: 'manual_pairing');
        await _trustDevice(deviceId, reason: 'paired_by_peer');
      }()),
    );
    _remotePeersSubscription = _remoteRelay.peerUpdates.listen((peers) {
      if (!mounted) return;
      setState(() {
        _remoteDevices = peers
            .map(
              (peer) => DiscoveredDevice(
                deviceId: peer.deviceId,
                displayName: peer.displayName,
                platform: peer.platform,
                address: InternetAddress.loopbackIPv4,
                transferPort: 0,
                lastSeen: DateTime.now(),
                connectionMode: DeviceConnectionMode.remote,
              ),
            )
            .toList();
        _mergeDevices();
      });
    });
    _remoteEnvelopeSubscription = _remoteRelay.envelopes
        .asyncMap((envelope) => _handleRemoteEnvelope(envelope))
        .listen((_) {});
    _remoteStatusSubscription = _remoteRelay.statuses.listen((status) {
      if (mounted) setState(() => _remoteStatus = status);
      if (status == RemoteRelayStatus.disconnected) {
        unawaited(_handleRemoteDisconnect());
      }
    });
    _remoteErrorSubscription = _remoteRelay.errors.listen((error) {
      if (error.code == 'unknown_receipt') {
        unawaited(_diagnostics.log('remote_late_receipt_ignored'));
        return;
      }
      unawaited(_diagnostics.log('remote_relay_error code=${error.code}'));
      if (mounted) setState(() => _remoteError = _remoteErrorText(error.code));
    });
    _receivedFileService.setSharedFilesListener(_receiveSharedFiles);
    unawaited(_receivedFileService.takeSharedFiles().then(_receiveSharedFiles));
    unawaited(_loadInitialState());
    unawaited(_startTransferServer());
    unawaited(_applyBackgroundReceive());
    // A peer can stay listed for a few seconds after it became unreachable;
    // retry queued items periodically, not only when the list changes.
    _outboxTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _scheduleOutboxFlush(allowRememberedProbe: true),
    );
    _peerProbeTimer = Timer.periodic(
      widget.peerProbeInterval,
      (_) => unawaited(_probeKnownPeers()),
    );
    unawaited(_configureRemoteRelay());
    _startRemoteReconnectTimer();
    _scheduleUpdateChecks();
    _showPreviousUpdateOutcome();
  }

  void _scheduleUpdateChecks() {
    if (!AppUpdateService.isSupportedPlatform) return;
    _updateCheckTimer = Timer(
      const Duration(seconds: 8),
      () => unawaited(_autoCheckForUpdate()),
    );
    // Windows often stays in the tray for days; shouldAutoCheck still limits
    // real network checks to once per 24 hours.
    _updatePeriodicTimer = Timer.periodic(
      const Duration(hours: 6),
      (_) => unawaited(_autoCheckForUpdate()),
    );
  }

  Future<void> _autoCheckForUpdate() async {
    if (!mounted || !widget.settings.autoCheckUpdates) return;
    if (!_shouldRunNetworkWork) return;
    final updater = AppUpdateService.instance;
    try {
      if (updater.isBusy || !await updater.shouldAutoCheck()) return;
      final result = await updater.check();
      if (!mounted || result is! UpdateFound) return;
      if (await updater.skippedVersion() == result.update.version) return;
      if (!mounted) return;
      await UpdateFlow.offer(context, result.update, automatic: true);
    } catch (_) {
      // Automatic checks stay silent; the reason is in the diagnostics log.
    }
  }

  void _showPreviousUpdateOutcome() {
    final outcome = AppUpdateService.instance.takePreviousOutcome();
    if (outcome == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: Duration(seconds: outcome.succeeded ? 4 : 12),
          content: Text(
            outcome.succeeded
                ? '已更新到 v${outcome.version}'
                : '自动更新到 v${outcome.version} 没有完成，已保留原来的版本。'
                      '可以在设置里重试，或去发布页手动下载。',
          ),
        ),
      );
    });
  }

  bool get _isAndroid => widget.isAndroidOverride ?? Platform.isAndroid;

  bool get _shouldRunNetworkWork =>
      !_isAndroid || _androidInForeground || _keepsReceivingInBackground;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_isAndroid) return;
    _lifecycleTransition = _lifecycleTransition.then(
      (_) => _applyAndroidLifecycleState(state),
      onError: (error, stackTrace) => _applyAndroidLifecycleState(state),
    );
  }

  Future<void> _applyAndroidLifecycleState(AppLifecycleState state) async {
    if (!mounted) return;
    switch (state) {
      case AppLifecycleState.resumed:
        await _resumeAndroidNetworkWork();
      case AppLifecycleState.inactive:
        return;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        await _pauseAndroidNetworkWork(state);
    }
  }

  Future<void> _pauseAndroidNetworkWork(AppLifecycleState state) async {
    if (!_androidInForeground) return;
    _androidInForeground = false;
    final keepRunning = _keepsReceivingInBackground;
    unawaited(
      _diagnostics.log(
        'app_lifecycle_paused state=${state.name} keep_receiving=$keepRunning',
      ),
    );
    // With background receiving on, the foreground service keeps the process
    // alive, so discovery and reconnects simply carry on.
    if (keepRunning) return;
    _cancelPulseTimers();
    _stopReconnectTimers();
    await _discovery.pause();
  }

  Future<void> _resumeAndroidNetworkWork() async {
    if (_androidInForeground) return;
    _androidInForeground = true;
    unawaited(_diagnostics.log('app_lifecycle_resumed'));
    await _discovery.resume();
    if (!mounted || !_shouldRunNetworkWork) return;
    triggerFastReconnect();
    await _restorePairing();
    if (!mounted || !_shouldRunNetworkWork) return;
    await _connectRemoteRelay();
    if (!mounted || !_shouldRunNetworkWork) return;
    _startRemoteReconnectTimer();
  }

  void _startPairingReconnectTimer() {
    if (!_shouldRunNetworkWork || _reconnectTimer != null) return;
    _reconnectTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_tryReconnect()),
    );
  }

  void _startRemoteReconnectTimer() {
    if (!_shouldRunNetworkWork || _remoteReconnectTimer != null) return;
    _remoteReconnectTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(_connectRemoteRelay()),
    );
  }

  void _stopReconnectTimers() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _remoteReconnectTimer?.cancel();
    _remoteReconnectTimer = null;
  }

  Future<void> _loadInitialState() async {
    final removedFuture = _removedDeviceStore.loadEntries();
    final peerAddressesFuture = _peerAddressStore.load();
    final chatReadFuture = _chatReadStore.load();
    final chatHistoryFuture = _chatStore.load();
    final trustedFuture = _trustedStore.load();
    final platformsFuture = _platformStore.load();

    final removed = await removedFuture;
    final peerAddresses = await peerAddressesFuture;
    final chatLastRead = await chatReadFuture;
    final storedMessages = await chatHistoryFuture;
    final trustedIds = await trustedFuture;
    final platforms = await platformsFuture;

    if (!mounted) return;

    _removedDeviceIds
      ..clear()
      ..addAll(removed.map((entry) => entry.deviceId));
    _removedDeviceNames
      ..clear()
      ..addEntries(
        removed.map((entry) => MapEntry(entry.deviceId, entry.displayName)),
      );
    _peerAddresses.addAll(peerAddresses);
    _chatLastRead.addAll(chatLastRead);
    for (final message in storedMessages) {
      final conversation = _chatHistory.putIfAbsent(message.peerId, () => []);
      if (!conversation.any((existing) => existing.id == message.id)) {
        conversation.add(message);
      }
    }
    for (final entry in _chatHistory.entries) {
      entry.value.sort((left, right) => left.sentAt.compareTo(right.sentAt));
      _chatNotifiers[entry.key]?.value = List.unmodifiable(entry.value);
    }
    _trustedDeviceIds.addAll(trustedIds);
    final trustedBefore = _trustedDeviceIds.length;
    for (final entry in _chatHistory.entries) {
      if (entry.value.any((message) => message.isOutgoing)) {
        _trustedDeviceIds.add(entry.key);
      }
    }
    if (_trustedDeviceIds.length != trustedBefore) {
      await _trustedStore.save(_trustedDeviceIds);
    }
    _knownPlatforms.addAll(platforms);

    if (!mounted) return;
    setState(_mergeDevices);
    triggerFastReconnect();
  }

  void _receiveSharedFiles(List<String> paths) {
    if (!mounted || paths.isEmpty) return;
    unawaited(_diagnostics.log('shared_files_ready count=${paths.length}'));
    setState(() {
      for (final filePath in paths) {
        if (!_pendingSharedFiles.contains(filePath)) {
          _pendingSharedFiles.add(filePath);
          _sharedCachePaths.add(filePath);
        }
      }
    });
  }

  Future<void> _trustDevice(String deviceId, {required String reason}) async {
    if (!_trustedDeviceIds.add(deviceId)) return;
    await _trustedStore.save(_trustedDeviceIds);
    unawaited(
      _diagnostics.log(
        'device_trusted peer=${deviceId.substring(0, 8)} reason=$reason',
      ),
    );
  }

  ValueNotifier<List<ChatMessage>> _messagesFor(String peerId) {
    return _chatNotifiers.putIfAbsent(
      peerId,
      () => ValueNotifier<List<ChatMessage>>(
        List.unmodifiable(_chatHistory[peerId] ?? const []),
      ),
    );
  }

  /// Messages that arrived after the conversation was last opened. The chat
  /// opens at the newest one anyway; the count only labels where they start.
  int _unreadCountFor(String peerId) {
    final lastRead = _chatLastRead[peerId];
    if (lastRead == null) return 0;
    final messages = _chatHistory[peerId];
    if (messages == null) return 0;
    var unread = 0;
    for (final message in messages) {
      if (!message.isOutgoing && message.sentAt.isAfter(lastRead)) unread++;
    }
    return unread;
  }

  Future<void> _markConversationRead(String peerId) async {
    final messages = _chatHistory[peerId];
    if (messages == null || messages.isEmpty) return;
    var newest = messages.first.sentAt;
    for (final message in messages) {
      if (message.sentAt.isAfter(newest)) newest = message.sentAt;
    }
    // One millisecond past it: equal timestamps count as already seen.
    _chatLastRead[peerId] = newest.add(const Duration(milliseconds: 1));
    await _chatReadStore.save(_chatLastRead);
  }

  ValueNotifier<TransferProgressUpdate?> _incomingProgressFor(String peerId) {
    return _incomingProgressNotifiers.putIfAbsent(
      peerId,
      () => ValueNotifier<TransferProgressUpdate?>(null),
    );
  }

  void _receiveProgress(TransferProgressUpdate progress) {
    if (progress.cancelled) {
      _incomingProgressFor(progress.peerId).value = null;
      return;
    }
    _incomingProgressFor(progress.peerId).value = progress;
  }

  void _receiveTextMessage(IncomingTextMessage message) {
    _appendChat(
      ChatMessage(
        id: message.messageId,
        peerId: message.senderId,
        peerName: message.senderName,
        senderId: message.senderId,
        senderName: message.senderName,
        kind: ChatMessageKind.text,
        sentAt: message.sentAt,
        isOutgoing: false,
        text: message.text,
      ),
    );
  }

  void _appendChat(ChatMessage message) {
    final conversation = _chatHistory.putIfAbsent(message.peerId, () => []);
    if (conversation.any((existing) => existing.id == message.id)) return;
    conversation.add(message);
    conversation.sort((left, right) => left.sentAt.compareTo(right.sentAt));
    _messagesFor(message.peerId).value = List.unmodifiable(conversation);
    unawaited(_chatStore.save(_chatHistory.values.expand((items) => items)));
    if (!message.isOutgoing) _notifyIfInBackground(message);
  }

  /// Only when the foreground service really started: it holds the multicast
  /// lock that makes background discovery safe (see DiscoveryService.pause).
  bool get _keepsReceivingInBackground =>
      _isAndroid &&
      widget.settings.androidBackgroundReceive &&
      _backgroundServiceRunning;

  bool _backgroundServiceRunning = false;

  Future<void> _applyBackgroundReceive({bool askPermission = false}) async {
    if (!_isAndroid) return;
    if (widget.settings.androidBackgroundReceive) {
      _backgroundServiceRunning = await BackgroundReceive.start(
        askPermission: askPermission,
      );
      await BackgroundReceive.logStatus();
    } else {
      _backgroundServiceRunning = false;
      await BackgroundReceive.stop();
    }
  }

  /// While the app is in the background (background receiving on), a system
  /// notification is the only sign that something arrived.
  void _notifyIfInBackground(ChatMessage message) {
    if (!_keepsReceivingInBackground || _androidInForeground) return;
    final isText = message.kind == ChatMessageKind.text;
    final preview = isText
        ? (message.text ?? '').trim()
        : (message.fileName ?? '一个文件');
    unawaited(
      BackgroundReceive.notify(
        '收到 ${message.peerName} 的${isText ? '消息' : '文件'}',
        preview.length > 80 ? '${preview.substring(0, 80)}…' : preview,
      ),
    );
  }

  void _cancelPulseTimers() {
    for (final timer in _pulseTimers) {
      timer.cancel();
    }
    _pulseTimers.clear();
  }

  void triggerFastReconnect() {
    if (!mounted || !_shouldRunNetworkWork) return;
    _cancelPulseTimers();
    unawaited(_discovery.announce());
    unawaited(
      _probeKnownPeers(allowSubnetScan: true, showReconnecting: true),
    );
    for (final delay in const [
      Duration(milliseconds: 400),
      Duration(milliseconds: 1200),
    ]) {
      _pulseTimers.add(
        Timer(delay, () {
          if (!mounted || !_shouldRunNetworkWork) return;
          unawaited(_discovery.announce());
        }),
      );
    }
  }

  Future<DiscoveredDevice?> _verifyPeerBeforeOffline(
    DiscoveredDevice stale,
  ) async {
    if (stale.transferPort < 1 || stale.transferPort > 65535) return null;
    final verified = await _transferClient.pingDevice(
      stale.address,
      stale.transferPort,
      localDeviceId: widget.identity.deviceId,
    );
    if (verified == null || verified.deviceId != stale.deviceId) return null;
    return verified;
  }

  Future<void> _probeKnownPeers({
    bool allowSubnetScan = false,
    bool showReconnecting = false,
  }) async {
    if (_probingKnownPeers || !mounted || !_shouldRunNetworkWork) return;
    final candidates = selectRecentKnownPeers(
      _peerAddresses,
      removedDeviceIds: _removedDeviceIds,
      maxPeers: 50,
      allowLoopback: true,
    ).where((entry) => _directDeviceFor(entry.key) == null).toList();
    if (candidates.isEmpty) return;

    final probingIds = showReconnecting
        ? {
            for (final entry in candidates)
              if (_onlineDeviceFor(entry.key) == null) entry.key,
          }
        : const <String>{};
    if (probingIds.isNotEmpty) {
      _setPeersReconnecting(probingIds, true);
    }

    _probingKnownPeers = true;
    try {
      await Future.wait(
        candidates.map((entry) async {
          final parsed = InternetAddress.tryParse(entry.value.address);
          if (parsed == null) return;
          final verified = await _transferClient.pingDevice(
            parsed,
            entry.value.port,
            localDeviceId: widget.identity.deviceId,
          );
          if (!mounted ||
              verified == null ||
              _removedDeviceIds.contains(verified.deviceId)) {
            return;
          }
          _discovery.reportVerifiedPeer(verified);
          unawaited(_followPairedPeerAddress(verified));
        }),
      );
      if (!mounted || !allowSubnetScan || !_shouldRunNetworkWork) return;
      final missing = candidates
          .where((entry) => _directDeviceFor(entry.key) == null)
          .toList();
      if (missing.isNotEmpty) {
        unawaited(_scanSubnetForMissingPeers(missing));
      }
    } finally {
      _probingKnownPeers = false;
      if (probingIds.isNotEmpty) {
        _setPeersReconnecting(probingIds, false);
      }
    }
  }

  void _setPeersReconnecting(Iterable<String> peerIds, bool reconnecting) {
    var changed = false;
    for (final peerId in peerIds) {
      final didChange = reconnecting
          ? _reconnectingPeerIds.add(peerId)
          : _reconnectingPeerIds.remove(peerId);
      if (didChange) {
        changed = true;
        _reconnectingNotifiers[peerId]?.value = reconnecting;
      }
    }
    if (changed && mounted) {
      setState(() {});
    }
  }

  ValueNotifier<bool> _reconnectingNotifierFor(String deviceId) {
    final active = _reconnectingPeerIds.contains(deviceId);
    final existing = _reconnectingNotifiers[deviceId];
    if (existing != null) {
      existing.value = active;
      return existing;
    }
    return _reconnectingNotifiers[deviceId] = ValueNotifier<bool>(active);
  }

  Future<void> _scanSubnetForMissingPeers(
    List<MapEntry<String, PeerAddress>> missing,
  ) async {
    if (_scanningSubnet || !mounted || !_shouldRunNetworkWork) return;
    final now = DateTime.now();
    if (_lastSubnetScanAt != null &&
        now.difference(_lastSubnetScanAt!) < widget.subnetScanCooldown) {
      return;
    }
    _scanningSubnet = true;
    _lastSubnetScanAt = now;
    try {
      final interfaces = await widget.networkService.listAddresses();
      if (!mounted || !_shouldRunNetworkWork) return;
      final targets = buildSubnetProbeTargets(
        interfaces: interfaces,
        excludeAddresses: missing.map((entry) => entry.value.address).toSet(),
        preferredHintAddress: missing.first.value.address,
      );
      if (targets.isEmpty) return;
      final ports = <int>{
        DiscoveryService.transferPort,
        for (final entry in missing) entry.value.port,
      };
      await scanSubnetForPeers(
        targets: targets,
        ports: ports,
        client: _transferClient,
        localDeviceId: widget.identity.deviceId,
        maxConcurrency: 24,
        timeout: const Duration(milliseconds: 350),
        shouldStop: () => !mounted || !_shouldRunNetworkWork,
        onFound: (verified) {
          if (!mounted || _removedDeviceIds.contains(verified.deviceId)) return;
          _discovery.reportVerifiedPeer(verified);
          unawaited(_followPairedPeerAddress(verified));
        },
      );
    } finally {
      _scanningSubnet = false;
    }
  }

  void _activateDirectPeer(DiscoveredDevice device) {
    if (!mounted || _removedDeviceIds.contains(device.deviceId)) return;
    if (device.transferPort < 1 || device.transferPort > 65535) return;
    if (!isDirectTransferIpv4(device.address.address)) return;
    _discovery.reportVerifiedPeer(device);
  }

  void _handlePeerActivity(PeerActivityNotice notice) {
    if (!mounted || _removedDeviceIds.contains(notice.senderId)) return;
    if (!isDirectTransferIpv4(notice.remoteAddress.address)) return;
    final port =
        _peerAddresses[notice.senderId]?.port ??
        (widget.transferPort >= 1 && widget.transferPort <= 65535
            ? widget.transferPort
            : DiscoveryService.transferPort);
    final platform = _knownPlatforms[notice.senderId] ?? 'unknown';
    if (port >= 1 && port <= 65535) {
      _discovery.reportVerifiedPeer(
        DiscoveredDevice(
          deviceId: notice.senderId,
          displayName: notice.senderName,
          platform: platform,
          address: notice.remoteAddress,
          transferPort: port,
          lastSeen: DateTime.now(),
          connectionMode: DeviceConnectionMode.direct,
        ),
      );
      unawaited(() async {
        final verified = await _transferClient.pingDevice(
          notice.remoteAddress,
          port,
          localDeviceId: widget.identity.deviceId,
        );
        if (!mounted ||
            verified == null ||
            _removedDeviceIds.contains(verified.deviceId)) {
          return;
        }
        _discovery.reportVerifiedPeer(verified);
      }());
    }
  }

  /// Keeps the last LAN address of every peer so a send does not depend on the
  /// next discovery broadcast, and so both sides can keep refreshing each other
  /// with unicast announcements instead of lossy broadcasts.
  void _rememberPeerAddresses() {
    var changed = false;
    for (final device in _onlineDevices) {
      if (device.connectionMode != DeviceConnectionMode.direct) continue;
      if (device.transferPort < 1 || device.transferPort > 65535) continue;
      final address = device.address.address;
      if (!isDirectTransferIpv4(address)) continue;
      final previous = _peerAddresses[device.deviceId];
      _peerAddresses[device.deviceId] = PeerAddress(
        address: address,
        port: device.transferPort,
        lastSeen: DateTime.now(),
      );
      if (previous == null ||
          previous.address != address ||
          previous.port != device.transferPort) {
        changed = true;
      }
    }
    _discovery.updateKnownPeerAddresses(
      selectKnownUnicastAddresses(
        _peerAddresses,
        removedDeviceIds: _removedDeviceIds,
        maxPeers: 50,
      ),
    );
    if (!changed) return;
    final now = DateTime.now();
    if (_peerAddressSavedAt != null &&
        now.difference(_peerAddressSavedAt!) < const Duration(seconds: 30)) {
      return;
    }
    _peerAddressSavedAt = now;
    unawaited(_peerAddressStore.save(_peerAddresses));
  }

  /// The device to try for a send: freshly discovered, or the address the peer
  /// used a moment ago.
  DiscoveredDevice? _reachableDeviceFor(DiscoveredDevice requested) =>
      fallbackDeviceForSend(
        requested: requested,
        online: _onlineDeviceFor(requested.deviceId),
        remembered: _peerAddresses[requested.deviceId],
      );

  DiscoveredDevice? _rememberedDeviceFor(String peerId) {
    final remembered = _peerAddresses[peerId];
    if (remembered == null) return null;
    final messages = _chatHistory[peerId];
    if (messages == null || messages.isEmpty) return null;
    final last = messages.last;
    return fallbackDeviceForSend(
      requested: DiscoveredDevice.offline(
        deviceId: peerId,
        displayName: last.peerName,
        platform: _knownPlatforms[peerId] ?? 'unknown',
        lastSeen: last.sentAt,
      ),
      online: null,
      remembered: remembered,
    );
  }

  void _mergeDevices() {
    _onlineDevices = mergeDiscoveredDevices(
      localDevices: _localDevices,
      pairedDevices: _pairedDevices,
      remoteDevices: _remoteDevices,
    ).where((device) => !_removedDeviceIds.contains(device.deviceId)).toList();
    _rememberPlatforms(_onlineDevices);
    _rememberPeerAddresses();
    for (final device in _localDevices) {
      if (!_removedDeviceIds.contains(device.deviceId)) {
        unawaited(_followPairedPeerAddress(device));
      }
    }
    _devices = withOfflineKnownDevices(
      online: _onlineDevices,
      history: _chatHistory,
      platforms: _knownPlatforms,
      removed: _removedDeviceIds,
    );
    for (final online in _onlineDevices) {
      if (_reconnectingPeerIds.remove(online.deviceId)) {
        _reconnectingNotifiers[online.deviceId]?.value = false;
      }
    }
    for (final entry in _liveDeviceNotifiers.entries) {
      final latest = _devices.where((d) => d.deviceId == entry.key).firstOrNull;
      if (latest != null) {
        entry.value.value = latest;
      } else if (!entry.value.value.isOffline) {
        entry.value.value = DiscoveredDevice.offline(
          deviceId: entry.key,
          displayName: entry.value.value.displayName,
          platform: entry.value.value.platform,
          lastSeen: entry.value.value.lastSeen,
        );
      }
    }
    _scheduleOutboxFlush();
  }

  ValueNotifier<DiscoveredDevice> _liveDeviceNotifierFor(
    DiscoveredDevice initial,
  ) {
    final existing = _liveDeviceNotifiers[initial.deviceId];
    if (existing != null) {
      existing.value = initial;
      return existing;
    }
    return _liveDeviceNotifiers[initial.deviceId] =
        ValueNotifier<DiscoveredDevice>(initial);
  }

  DiscoveredDevice _currentDeviceFor(
    String deviceId, {
    required DiscoveredDevice fallback,
  }) =>
      _devices.where((d) => d.deviceId == deviceId).firstOrNull ?? fallback;

  DiscoveredDevice? _onlineRemoteDeviceFor(String deviceId) {
    if (_remoteRelay.status != RemoteRelayStatus.connected) return null;
    for (final device in _remoteDevices) {
      if (device.deviceId == deviceId) return device;
    }
    return null;
  }

  DiscoveredDevice? _onlineDeviceFor(String deviceId) {
    for (final device in _onlineDevices) {
      if (device.deviceId == deviceId) return device;
    }
    return null;
  }

  void _rememberPlatforms(List<DiscoveredDevice> devices) {
    var changed = false;
    for (final device in devices) {
      if (_knownPlatforms[device.deviceId] != device.platform) {
        _knownPlatforms[device.deviceId] = device.platform;
        changed = true;
      }
    }
    if (changed) unawaited(_platformStore.save(_knownPlatforms));
  }

  Map<String, int> get _queuedCounts => {
    for (final entry in _chatHistory.entries)
      if (entry.value.any((message) => message.isQueued))
        entry.key: entry.value.where((message) => message.isQueued).length,
  };

  // ------------------------------------------------------------ offline outbox

  /// Sends queued items to every peer that is online again; also expires
  /// items older than [outboxMaxAge]. Runs on device changes and every 30 s.
  void _scheduleOutboxFlush({bool allowRememberedProbe = false}) {
    final now = DateTime.now();
    for (final entry in _chatHistory.entries) {
      for (final message
          in entry.value.where((item) => isOutboxExpired(item, now)).toList()) {
        _updateChatMessage(
          message.withDelivery(
            ChatDeliveryState.failed,
            note: '对方 7 天没有上线，已取消发送',
          ),
        );
      }
      if (!entry.value.any((message) => message.isQueued)) continue;
      if (_onlineDeviceFor(entry.key) != null) {
        unawaited(_flushOutbox(entry.key));
        continue;
      }
      if (allowRememberedProbe && _rememberedDeviceFor(entry.key) != null) {
        unawaited(_probeAndFlushOutbox(entry.key));
      }
    }
  }

  Future<void> _probeAndFlushOutbox(String peerId) async {
    if (!mounted || !_shouldRunNetworkWork) return;
    if (_flushingPeers.contains(peerId)) return;
    if (_removedDeviceIds.contains(peerId)) return;
    final remembered = _rememberedDeviceFor(peerId);
    if (remembered == null) return;
    if (remembered.transferPort < 1 || remembered.transferPort > 65535) return;
    final verified = await _transferClient.pingDevice(
      remembered.address,
      remembered.transferPort,
      localDeviceId: widget.identity.deviceId,
    );
    if (!mounted ||
        verified == null ||
        verified.deviceId != peerId ||
        _removedDeviceIds.contains(verified.deviceId)) {
      return;
    }
    _discovery.reportVerifiedPeer(verified);
    unawaited(_followPairedPeerAddress(verified));
    await _flushOutbox(peerId);
  }

  Future<void> _flushOutbox(String peerId) async {
    if (!_flushingPeers.add(peerId)) return;
    try {
      while (mounted) {
        final device = _onlineDeviceFor(peerId) ?? _rememberedDeviceFor(peerId);
        if (device == null) return;
        final queued =
            (_chatHistory[peerId] ?? const <ChatMessage>[])
                .where((message) => message.isQueued)
                .toList()
              ..sort((left, right) => left.sentAt.compareTo(right.sentAt));
        if (queued.isEmpty) return;
        final next = queued.first;
        try {
          if (next.kind == ChatMessageKind.text) {
            await _sendTextNow(device, next.text ?? '');
          } else {
            final filePath = next.filePath;
            if (filePath == null || !await File(filePath).exists()) {
              _updateChatMessage(
                next.withDelivery(
                  ChatDeliveryState.failed,
                  note: '文件已不存在，没有发送',
                ),
              );
              continue;
            }
            await _sendSelectedFiles(
              device,
              [
                (
                  name: next.fileName ?? path.basename(filePath),
                  path: filePath,
                ),
              ],
              (_, _, _) {},
              queueWhenUnreachable: false,
            );
          }
          // The normal send path recorded the delivered copy.
          _removeChatMessage(peerId, next.id);
          await _diagnostics.log(
            'outbox_delivered peer=${peerId.substring(0, 8)} '
            'kind=${next.kind.name}',
          );
        } on TransferException catch (error) {
          if (error.unreachable) {
            await _diagnostics.log(
              'outbox_still_unreachable peer=${peerId.substring(0, 8)}',
            );
            return;
          }
          _updateChatMessage(
            next.withDelivery(ChatDeliveryState.failed, note: error.message),
          );
        } catch (error) {
          _updateChatMessage(
            next.withDelivery(ChatDeliveryState.failed, note: '$error'),
          );
        }
      }
    } finally {
      _flushingPeers.remove(peerId);
      if (mounted) setState(() {});
    }
  }

  int get _queuedTotal => _chatHistory.values
      .expand((messages) => messages)
      .where((message) => message.isQueued)
      .length;

  Future<void> _queueOutgoing(
    DiscoveredDevice device, {
    String? text,
    String? filePath,
    String? fileName,
  }) async {
    if (_queuedTotal >= outboxLimit) {
      throw const TransferException('排队等待发送的内容已经有 $outboxLimit 条，请等对方上线后再发');
    }
    int? fileSize;
    if (filePath != null) {
      final file = File(filePath);
      if (!await file.exists()) {
        throw TransferException('文件不存在或无法读取：$filePath');
      }
      fileSize = await file.length();
    }
    _outboxSequence++;
    _appendChat(
      ChatMessage(
        id: 'queued-${DateTime.now().microsecondsSinceEpoch}-$_outboxSequence',
        peerId: device.deviceId,
        peerName: device.displayName,
        senderId: widget.identity.deviceId,
        senderName: widget.identity.displayName,
        kind: text != null ? ChatMessageKind.text : ChatMessageKind.file,
        sentAt: DateTime.now(),
        isOutgoing: true,
        text: text,
        fileName: fileName,
        filePath: filePath,
        displayLocation: filePath,
        fileSize: fileSize,
        deliveryState: ChatDeliveryState.queued,
      ),
    );
    unawaited(
      _diagnostics.log(
        'outbox_queued peer=${device.deviceId.substring(0, 8)} '
        'kind=${text != null ? 'text' : 'file'}',
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _queueFiles(
    DiscoveredDevice device,
    Iterable<({String name, String path})> files,
  ) async {
    for (final file in files) {
      await _queueOutgoing(device, filePath: file.path, fileName: file.name);
    }
  }

  void _updateChatMessage(ChatMessage updated) {
    final conversation = _chatHistory[updated.peerId];
    if (conversation == null) return;
    final index = conversation.indexWhere(
      (message) => message.id == updated.id,
    );
    if (index < 0) return;
    conversation[index] = updated;
    _messagesFor(updated.peerId).value = List.unmodifiable(conversation);
    unawaited(_chatStore.save(_chatHistory.values.expand((items) => items)));
  }

  void _removeChatMessage(String peerId, String messageId) {
    final conversation = _chatHistory[peerId];
    if (conversation == null) return;
    conversation.removeWhere((message) => message.id == messageId);
    _messagesFor(peerId).value = List.unmodifiable(conversation);
    unawaited(_chatStore.save(_chatHistory.values.expand((items) => items)));
    if (mounted) setState(() {});
  }

  Future<void> _restoreRemovedDevice(
    String deviceId, {
    required String reason,
  }) async {
    if (!_removedDeviceIds.remove(deviceId)) return;
    _removedDeviceNames.remove(deviceId);
    await _saveRemovedDevices();
    await _diagnostics.log(
      'removed_device_restored reason=$reason peer=${deviceId.substring(0, 8)}',
    );
    if (mounted) setState(_mergeDevices);
  }

  Future<void> _restoreAllRemovedDevices() async {
    if (_removedDeviceIds.isEmpty) return;
    final count = _removedDeviceIds.length;
    _removedDeviceIds.clear();
    _removedDeviceNames.clear();
    await _saveRemovedDevices();
    await _diagnostics.log('removed_devices_restored_all count=$count');
    if (mounted) setState(_mergeDevices);
  }

  Future<void> _saveRemovedDevices() => _removedDeviceStore.saveEntries(
    _removedDeviceIds.map(
      (deviceId) => RemovedDeviceEntry(
        deviceId: deviceId,
        displayName: _removedDeviceNames[deviceId] ?? '',
      ),
    ),
  );

  List<RemovedDeviceEntry> _removedDeviceEntries() {
    final entries = _removedDeviceIds
        .map(
          (deviceId) => RemovedDeviceEntry(
            deviceId: deviceId,
            displayName: _removedDeviceNames[deviceId] ?? '',
          ),
        )
        .toList();
    entries.sort((left, right) => left.label.compareTo(right.label));
    return entries;
  }

  Future<void> _configureRemoteRelay() async {
    if (!_shouldRunNetworkWork) return;
    await _remoteRelay.disconnect();
    if (!mounted) return;
    setState(() {
      _remoteDevices = const [];
      _remoteError = null;
      _mergeDevices();
    });
    await _connectRemoteRelay();
  }

  Future<void> _connectRemoteRelay() async {
    final settings = widget.remoteSettings;
    if (!_shouldRunNetworkWork ||
        !settings.enabled ||
        !settings.isConfigured ||
        _remoteRelay.status != RemoteRelayStatus.disconnected) {
      return;
    }
    final relayUri = settings.relayUri;
    if (relayUri == null) return;
    try {
      unawaited(
        _diagnostics.log('remote_relay_connecting host=${relayUri.host}'),
      );
      await _remoteRelay.connect(
        relayUri: relayUri,
        accessToken: settings.accessToken,
        deviceId: widget.identity.deviceId,
        displayName: widget.identity.displayName,
        platform: widget.identity.platform,
      );
      unawaited(
        _diagnostics.log('remote_relay_connected host=${relayUri.host}'),
      );
      if (mounted) setState(() => _remoteError = null);
    } catch (error, stackTrace) {
      unawaited(
        _diagnostics.log(
          'remote_relay_connect_failed',
          error: error,
          stackTrace: stackTrace,
        ),
      );
      if (mounted) setState(() => _remoteError = '公网 VPS 暂时无法连接，正在自动重试');
    }
  }

  void _setRemoteErrorState(String? message) =>
      setState(() => _remoteError = message);

  void _showCompletedTransfer(CompletedTransfer transfer) {
    unawaited(_finalizeCompletedTransfer(transfer));
  }

  /// Files the app owns (pasted pictures, forwarded copies, voice
  /// messages): deleting the message or clearing the chat removes them.
  bool _isAppCacheFile(String filePath) =>
      OutgoingCache.instance.contains(filePath) ||
      VoiceStore.instance.contains(filePath);

  /// Voice messages are kept in the app's voice folder (like WeChat), not
  /// in the download folder, so they can be played and transcribed.
  Future<void> _finalizeVoiceMessage(CompletedTransfer transfer) async {
    final stored = await VoiceStore.instance.adoptReceived(transfer.file);
    // Senders before v1.11.2 sent quiet recordings as they were.
    var gain = 0.0;
    try {
      gain = await normalizeVoiceFile(stored);
    } catch (_) {}
    unawaited(
      _diagnostics.log(
        'voice_received bytes=${transfer.fileSize} '
        'gain_db=${gain.toStringAsFixed(1)}',
      ),
    );
    if (!mounted) return;
    _incomingProgressFor(transfer.senderId).value = null;
    _appendChat(
      ChatMessage(
        id: transfer.transferId,
        peerId: transfer.senderId,
        peerName: transfer.senderName,
        senderId: transfer.senderId,
        senderName: transfer.senderName,
        kind: ChatMessageKind.file,
        sentAt: DateTime.now(),
        isOutgoing: false,
        fileName: path.basename(transfer.file.path),
        filePath: stored.path,
        displayLocation: '语音消息',
        fileSize: transfer.fileSize,
        isCache: true,
      ),
    );
  }

  Future<void> _setTranscript(ChatMessage message, String? text) async {
    final current = _chatHistory[message.peerId]
        ?.where((item) => item.id == message.id)
        .firstOrNull;
    if (current == null) return;
    _updateChatMessage(current.withTranscript(text));
  }

  Future<void> _finalizeCompletedTransfer(CompletedTransfer transfer) async {
    if (isVoiceFileName(transfer.file.path)) {
      await _finalizeVoiceMessage(transfer);
      return;
    }
    await _diagnostics.log('receive_finalize_start bytes=${transfer.fileSize}');
    final stored = await _receivedFileService.finalizeReceivedFile(
      transfer.file,
      widget.settings,
    );
    if (!mounted) return;
    unawaited(
      _diagnostics.log('receive_finalize_complete cache=${stored.isCache}'),
    );
    _incomingProgressFor(transfer.senderId).value = null;
    _appendChat(
      ChatMessage(
        id: transfer.transferId,
        peerId: transfer.senderId,
        peerName: transfer.senderName,
        senderId: transfer.senderId,
        senderName: transfer.senderName,
        kind: ChatMessageKind.file,
        sentAt: DateTime.now(),
        isOutgoing: false,
        fileName: path.basename(transfer.file.path),
        filePath: stored.filePath,
        contentUri: stored.contentUri,
        displayLocation: stored.displayLocation,
        fileSize: transfer.fileSize,
        isCache: stored.isCache,
      ),
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已收到 ${path.basename(transfer.file.path)}\n保存位置：${stored.displayLocation}\n可在对话中点击打开',
        ),
      ),
    );
  }

  Future<void> _startTransferServer() async {
    try {
      await _transferServer.start();
      final actualPort = _transferServer.actualPort;
      if (actualPort != null) {
        _discovery.updateTransferPort(actualPort);
      }
      unawaited(
        _diagnostics.log('transfer_server_started port=$actualPort'),
      );
      await _restorePairing();
    } catch (error) {
      unawaited(_diagnostics.log('transfer_server_failed', error: error));
      if (mounted) {
        setState(() => _statusError = '无法启动文件接收服务：$error');
      }
    }
  }

  Future<void> _restorePairing() async {
    final loadedByDevice = await _pairingStore.loadEndpointsByDevice();
    for (final entry in loadedByDevice.entries) {
      _savedPairingsByDevice.putIfAbsent(entry.key, () => entry.value);
    }
    _savedPairing = await _pairingStore.loadEndpoint();
    if (!mounted || !_shouldRunNetworkWork) return;
    for (final device in _localDevices) {
      if (!_removedDeviceIds.contains(device.deviceId)) {
        unawaited(_followPairedPeerAddress(device));
      }
    }
    await _tryReconnect();
    if (!mounted || !_shouldRunNetworkWork) return;
    _startPairingReconnectTimer();
  }

  Future<void> _followPairedPeerAddress(DiscoveredDevice device) async {
    if (device.connectionMode != DeviceConnectionMode.direct) return;
    if (device.transferPort < 1 || device.transferPort > 65535) return;
    if (_removedDeviceIds.contains(device.deviceId)) return;
    final current = _savedPairingsByDevice[device.deviceId];
    if (current == null) {
      final legacy = _savedPairing;
      if (_savedPairingsByDevice.isEmpty &&
          legacy != null &&
          _pairedDevices.isEmpty &&
          device.address.address != legacy.host) {
        if (!mounted || !_shouldRunNetworkWork) return;
        if (_pairingRelay.isConnecting) {
          _pendingPairingReconnect = true;
          return;
        }
        final attemptKey =
            '${device.deviceId}@${device.address.address}:${device.transferPort}';
        if (!_triedLegacyPairingTargets.add(attemptKey)) return;
        final candidateEndpoint = legacy.copyWith(
          host: device.address.address,
          port: device.transferPort,
        );
        try {
          final connected = await _pairingRelay.connect(
            candidateEndpoint,
            connectTimeout: const Duration(milliseconds: 1200),
          );
          if (!mounted) return;
          if (connected.deviceId == device.deviceId) {
            await _pairingStore.saveEndpointForDevice(
              connected.deviceId,
              candidateEndpoint,
            );
            _savedPairingsByDevice[connected.deviceId] = candidateEndpoint;
            _savedPairing = candidateEndpoint;
            unawaited(
              _diagnostics.log(
                'pairing_legacy_migrated peer=${connected.deviceId.substring(0, 8)} '
                'host=${candidateEndpoint.host} port=${candidateEndpoint.port}',
              ),
            );
          }
        } catch (_) {
          // Handshake rejects mismatched codes without touching saved pairing.
        }
      }
      return;
    }
    final host = device.address.address;
    if (current.host == host && current.port == device.transferPort) return;
    final updated = await _pairingStore.updateHostForDevice(
      device.deviceId,
      host,
      newPort: device.transferPort,
    );
    if (updated == null) return;
    _savedPairingsByDevice[device.deviceId] = updated;
    if (_savedPairing?.code == updated.code) {
      _savedPairing = updated;
    }
    unawaited(
      _diagnostics.log(
        'pairing_endpoint_followed peer=${device.deviceId.substring(0, 8)} '
        'host=${updated.host} port=${updated.port}',
      ),
    );
    if (mounted && _shouldRunNetworkWork) {
      if (_pairingRelay.isConnecting) {
        _pendingPairingReconnect = true;
      } else {
        unawaited(_tryReconnect());
      }
    }
  }

  Future<void> _tryReconnect() async {
    if (!_shouldRunNetworkWork) return;
    if (_pairingRelay.isConnecting) {
      _pendingPairingReconnect = true;
      return;
    }
    do {
      _pendingPairingReconnect = false;
      final onlineCandidates = <PairingEndpoint>[];
      final offlineCandidates = <PairingEndpoint>[];
      for (final entry in _savedPairingsByDevice.entries) {
        if (_removedDeviceIds.contains(entry.key)) continue;
        if (_pairingRelay.hasSession(entry.key)) continue;
        if (_directDeviceFor(entry.key) != null) {
          onlineCandidates.add(entry.value);
        } else {
          offlineCandidates.add(entry.value);
        }
      }
      final fallback = _savedPairing;
      final isLegacyFallback =
          onlineCandidates.isEmpty &&
          offlineCandidates.isEmpty &&
          fallback != null &&
          _pairedDevices.isEmpty;
      if (isLegacyFallback) {
        offlineCandidates.add(fallback);
      }
      for (final endpoint in onlineCandidates) {
        if (!mounted || !_shouldRunNetworkWork) return;
        try {
          final device = await _pairingRelay.connect(
            endpoint,
            connectTimeout: const Duration(milliseconds: 1500),
          );
          unawaited(
            _diagnostics.log(
              'pairing_reconnected peer=${device.deviceId.substring(0, 8)}',
            ),
          );
        } catch (_) {
          // Keep retrying quietly while the saved peer is offline.
        }
      }
      for (final endpoint in offlineCandidates) {
        if (_pendingPairingReconnect || !mounted || !_shouldRunNetworkWork) {
          break;
        }
        try {
          final device = await _pairingRelay.connect(
            endpoint,
            connectTimeout: const Duration(milliseconds: 1200),
          );
          if (isLegacyFallback && endpoint == fallback) {
            await _pairingStore.saveEndpointForDevice(
              device.deviceId,
              fallback,
            );
            _savedPairingsByDevice[device.deviceId] = fallback;
          }
          unawaited(
            _diagnostics.log(
              'pairing_reconnected peer=${device.deviceId.substring(0, 8)}',
            ),
          );
        } catch (_) {
          // Keep retrying quietly while the saved peer is offline.
        }
      }
      if (mounted &&
          _shouldRunNetworkWork &&
          _savedPairingsByDevice.isEmpty &&
          _savedPairing != null &&
          _pairedDevices.isEmpty) {
        for (final device in _localDevices.toList()) {
          if (!mounted || !_shouldRunNetworkWork) return;
          if (!_removedDeviceIds.contains(device.deviceId)) {
            await _followPairedPeerAddress(device);
          }
        }
      }
    } while (_pendingPairingReconnect && mounted && _shouldRunNetworkWork);
  }

  Future<void> _connectPairing(PairingEndpoint endpoint) async {
    late final DiscoveredDevice device;
    try {
      device = await _pairingRelay.connect(endpoint, requestRestore: true);
      unawaited(
        _diagnostics.log(
          'pairing_connected peer=${device.deviceId.substring(0, 8)}',
        ),
      );
    } catch (error, stackTrace) {
      unawaited(
        _diagnostics.log(
          'pairing_connect_failed',
          error: error,
          stackTrace: stackTrace,
        ),
      );
      rethrow;
    }
    await _restoreRemovedDevice(device.deviceId, reason: 'manual_pairing');
    await _trustDevice(device.deviceId, reason: 'paired');
    await _pairingStore.saveEndpoint(endpoint, deviceId: device.deviceId);
    _savedPairing = endpoint;
    _savedPairingsByDevice[device.deviceId] = endpoint;
  }

  Future<void> _openPairingPage() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => PairingPage(
          pairingCode: widget.pairingCode,
          port: _transferServer.actualPort ?? DiscoveryService.transferPort,
          onConnect: _connectPairing,
        ),
      ),
    );
  }

  @override
  void didUpdateWidget(DeviceListPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identity != widget.identity) {
      _discovery.updateIdentity(widget.identity);
      _pairingRelay.updateIdentity(widget.identity);
      _transferServer.updateIdentity(widget.identity);
    }
    if (oldWidget.remoteSettings != widget.remoteSettings ||
        oldWidget.identity != widget.identity) {
      unawaited(_configureRemoteRelay());
    }
    if (oldWidget.settings.androidBackgroundReceive !=
        widget.settings.androidBackgroundReceive) {
      unawaited(_applyBackgroundReceive(askPermission: true));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _outboxTimer?.cancel();
    _peerProbeTimer?.cancel();
    _cancelPulseTimers();
    _updateCheckTimer?.cancel();
    _updatePeriodicTimer?.cancel();
    _devicesSubscription?.cancel();
    _pairedDevicesSubscription?.cancel();
    _incomingSubscription?.cancel();
    _pairedIncomingSubscription?.cancel();
    _completedSubscription?.cancel();
    _pairedCompletedSubscription?.cancel();
    _messageSubscription?.cancel();
    _pairedMessageSubscription?.cancel();
    _progressSubscription?.cancel();
    _pairedProgressSubscription?.cancel();
    _peerActivitySubscription?.cancel();
    _restoreRequestSubscription?.cancel();
    _remotePeersSubscription?.cancel();
    _remoteEnvelopeSubscription?.cancel();
    _remoteStatusSubscription?.cancel();
    _remoteErrorSubscription?.cancel();
    _stopReconnectTimers();
    if (widget.discoveryService == null) {
      _discovery.dispose();
    }
    if (widget.transferServer == null) {
      unawaited(_transferServer.dispose());
    }
    unawaited(_pairingRelay.dispose());
    _receivedFileService.setSharedFilesListener(null);
    if (widget.remoteRelayClient == null) {
      unawaited(_remoteRelay.dispose());
    }
    unawaited(_remoteCrypto.dispose());
    for (final cancellation in _remoteOutgoingCancellations.values) {
      cancellation.cancel();
    }
    _remoteOutgoingCancellations.clear();
    for (final timer in _remoteIncomingTimeouts.values) {
      timer.cancel();
    }
    _remoteIncomingTimeouts.clear();
    for (final incoming in _remoteIncomingFiles.values) {
      unawaited(incoming.abort());
    }
    _remoteIncomingFiles.clear();
    for (final notifier in _chatNotifiers.values) {
      notifier.dispose();
    }
    if (Platform.isWindows &&
        DesktopTrayService.instance.onWindowActivated ==
            _desktopActivatedCallback) {
      DesktopTrayService.instance.onWindowActivated = null;
    }
    for (final notifier in _liveDeviceNotifiers.values) {
      notifier.dispose();
    }
    for (final notifier in _reconnectingNotifiers.values) {
      notifier.dispose();
    }
    for (final notifier in _incomingProgressNotifiers.values) {
      notifier.dispose();
    }
    super.dispose();
  }

  Future<void> _handleIncomingTransfer(IncomingTransferRequest request) async {
    if (!mounted) {
      request.reject();
      return;
    }

    final automatic = shouldAutoAccept(
      widget.settings.autoAcceptMode,
      trusted: _trustedDeviceIds.contains(request.senderId),
    );
    if (automatic) {
      unawaited(
        _diagnostics.log(
          'incoming_transfer_auto_accepted '
          'mode=${widget.settings.autoAcceptMode.name} '
          'bytes=${request.fileSize}',
        ),
      );
      await _acceptIncomingTransfer(request);
      return;
    }

    final navigator = Navigator.of(context);
    final dialog = showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('接收文件？'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('发送设备：${request.senderName}'),
            const SizedBox(height: 8),
            Text('文件：${request.fileName}'),
            const SizedBox(height: 8),
            Text('大小：${_formatBytes(request.fileSize)}'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('接收'),
          ),
        ],
      ),
    );
    final accepted = await Future.any<bool?>([
      dialog,
      request.cancelled.then((_) {
        if (mounted && navigator.canPop()) navigator.pop(false);
        return false;
      }),
    ]);

    if (accepted != true) {
      unawaited(_diagnostics.log('incoming_transfer_rejected'));
      request.reject();
      return;
    }
    await _trustDevice(request.senderId, reason: 'accepted_file');
    await _acceptIncomingTransfer(request);
  }

  Future<void> _acceptIncomingTransfer(IncomingTransferRequest request) async {
    try {
      final destination = await _receiveDirectory();
      await _restoreRemovedDevice(
        request.senderId,
        reason: 'accepted_incoming_transfer',
      );
      unawaited(
        _diagnostics.log(
          'incoming_transfer_accepted bytes=${request.fileSize}',
        ),
      );
      request.accept(destination);
    } catch (error) {
      unawaited(_diagnostics.log('incoming_prepare_failed', error: error));
      request.reject();
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法准备接收目录：$error')));
      }
    }
  }

  Future<Directory> _receiveDirectory() async {
    if (Platform.isAndroid) {
      final root = await getTemporaryDirectory();
      final directory = Directory(path.join(root.path, 'incoming'));
      await directory.create(recursive: true);
      return directory;
    }

    final configured = widget.settings.windowsSaveDirectory;
    if (configured != null && configured.trim().isNotEmpty) {
      final directory = Directory(configured);
      await directory.create(recursive: true);
      return directory;
    }
    Directory? root;
    try {
      root = await getDownloadsDirectory();
    } catch (_) {
      root = null;
    }
    root ??= await getApplicationDocumentsDirectory();
    final directory = Directory(path.join(root.path, '猛人快传'));
    await directory.create(recursive: true);
    return directory;
  }

  Future<void> _sendFiles(
    DiscoveredDevice requested,
    void Function(String fileName, int sentBytes, int totalBytes) onProgress, {
    Iterable<String>? filePaths,
    TransferCancellationToken? cancellation,
  }) async {
    final List<({String name, String path})> selectedFiles;
    if (filePaths == null) {
      final selection = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: false,
      );
      if (selection == null || selection.files.isEmpty) return;
      selectedFiles = selection.files
          .where((selected) => selected.path != null)
          .map((selected) => (name: selected.name, path: selected.path!))
          .toList();
    } else {
      selectedFiles = filePaths
          .map((filePath) => (name: path.basename(filePath), path: filePath))
          .toList();
    }
    if (selectedFiles.isEmpty) return;
    await _trustDevice(requested.deviceId, reason: 'sent_file');
    // Discovery can drop a peer for a few seconds (broadcasts are lossy on
    // Wi-Fi). Try the address it used a moment ago before queueing: otherwise
    // a picture that is milliseconds away waits for the next announcement.
    final device = _reachableDeviceFor(requested);
    if (device == null) {
      await _queueFiles(requested, selectedFiles);
      return;
    }
    await _sendSelectedFiles(
      device,
      selectedFiles,
      onProgress,
      cancellation: cancellation,
      queueWhenUnreachable: true,
    );
  }

  /// [queueWhenUnreachable]: a file that fails before any byte left (peer
  /// gone) is queued together with the ones after it instead of failing.
  Future<void> _sendSelectedFiles(
    DiscoveredDevice device,
    List<({String name, String path})> selectedFiles,
    void Function(String fileName, int sentBytes, int totalBytes) onProgress, {
    TransferCancellationToken? cancellation,
    required bool queueWhenUnreachable,
  }) async {
    if (device.isRemote) {
      await _sendRemoteFiles(
        device,
        selectedFiles,
        onProgress,
        cancellation: cancellation,
        queueWhenUnreachable: queueWhenUnreachable,
      );
      return;
    }

    for (var index = 0; index < selectedFiles.length; index++) {
      final selectedFile = selectedFiles[index];
      cancellation?.throwIfCancelled();
      final file = File(selectedFile.path);
      if (!await file.exists()) {
        throw TransferException('文件不存在或无法读取：${selectedFile.path}');
      }
      final fileSize = await file.length();
      onProgress(selectedFile.name, 0, fileSize);
      late final TransferResult result;
      final directDevice =
          _directDeviceFor(device.deviceId) ??
          (device.connectionMode == DeviceConnectionMode.direct
              ? device
              : null);
      final isConfirmedDirect = _directDeviceFor(device.deviceId) != null;
      final connectionTimeout = isConfirmedDirect
          ? TransferClient.confirmedConnectionTimeout
          : TransferClient.rememberedConnectionTimeout;
      final usePaired = _pairingRelay.hasSession(device.deviceId);
      final remoteFallback = _onlineRemoteDeviceFor(device.deviceId);
      final canRemoteFallback =
          remoteFallback != null &&
          fileSize >= 1 &&
          fileSize <= RemotePayload.maxRemoteFileBytes;
      final preferDirect = directDevice != null;
      var sentBytes = 0;
      var delegatedToRemote = false;
      unawaited(
        _diagnostics.log(
          'send_start bytes=$fileSize route=${preferDirect ? 'direct' : 'paired'}',
        ),
      );
      try {
        if (preferDirect) {
          try {
            result = await _transferClient.sendFile(
              receiver: directDevice,
              senderId: widget.identity.deviceId,
              senderName: widget.identity.displayName,
              file: file,
              connectionTimeout: connectionTimeout,
              onProgress: (sent, total) {
                sentBytes = sent;
                onProgress(selectedFile.name, sent, total);
              },
              cancellation: cancellation,
            );
            _activateDirectPeer(directDevice);
          } on TransferException catch (error) {
            if (sentBytes != 0) rethrow;
            if (usePaired) {
              unawaited(
                _diagnostics.log(
                  'direct_send_unavailable_fallback_to_paired',
                  error: error,
                ),
              );
              try {
                result = await _pairingRelay.sendFile(
                  receiverId: device.deviceId,
                  file: file,
                  onProgress: (sent, total) {
                    sentBytes = sent;
                    onProgress(selectedFile.name, sent, total);
                  },
                  cancellation: cancellation,
                );
              } on TransferException {
                if (sentBytes != 0 || !canRemoteFallback) rethrow;
                unawaited(
                  _diagnostics.log(
                    'paired_send_unavailable_fallback_to_remote',
                    error: error,
                  ),
                );
                delegatedToRemote = true;
                await _sendRemoteFiles(
                  remoteFallback,
                  selectedFiles.sublist(index),
                  onProgress,
                  cancellation: cancellation,
                  queueWhenUnreachable: queueWhenUnreachable,
                );
                return;
              }
            } else if (canRemoteFallback) {
              unawaited(
                _diagnostics.log(
                  'direct_send_unavailable_fallback_to_remote',
                  error: error,
                ),
              );
              delegatedToRemote = true;
              await _sendRemoteFiles(
                remoteFallback,
                selectedFiles.sublist(index),
                onProgress,
                cancellation: cancellation,
                queueWhenUnreachable: queueWhenUnreachable,
              );
              return;
            } else {
              rethrow;
            }
          }
        } else if (usePaired) {
          try {
            result = await _pairingRelay.sendFile(
              receiverId: device.deviceId,
              file: file,
              onProgress: (sent, total) {
                sentBytes = sent;
                onProgress(selectedFile.name, sent, total);
              },
              cancellation: cancellation,
            );
          } on TransferException catch (error) {
            if (sentBytes != 0 || !canRemoteFallback) rethrow;
            unawaited(
              _diagnostics.log(
                'paired_send_unavailable_fallback_to_remote',
                error: error,
              ),
            );
            delegatedToRemote = true;
            await _sendRemoteFiles(
              remoteFallback,
              selectedFiles.sublist(index),
              onProgress,
              cancellation: cancellation,
              queueWhenUnreachable: queueWhenUnreachable,
            );
            return;
          }
        } else if (canRemoteFallback) {
          delegatedToRemote = true;
          await _sendRemoteFiles(
            remoteFallback,
            selectedFiles.sublist(index),
            onProgress,
            cancellation: cancellation,
            queueWhenUnreachable: queueWhenUnreachable,
          );
          return;
        } else {
          throw const TransferException('设备连接已经断开，请等待重新连接', unreachable: true);
        }
      } catch (error, stackTrace) {
        unawaited(
          _diagnostics.log(
            'send_failed route=${delegatedToRemote ? 'remote' : (preferDirect ? 'direct' : 'paired')}',
            error: error,
            stackTrace: stackTrace,
          ),
        );
        if (!delegatedToRemote &&
            queueWhenUnreachable &&
            error is TransferException &&
            error.unreachable &&
            sentBytes == 0) {
          await _queueFiles(device, selectedFiles.sublist(index));
          return;
        }
        rethrow;
      }
      unawaited(_diagnostics.log('send_complete bytes=$fileSize'));
      final isSharedCache = _sharedCachePaths.contains(file.path);
      _appendChat(
        ChatMessage(
          id: 'sent-${DateTime.now().microsecondsSinceEpoch}-${result.fileName}',
          peerId: device.deviceId,
          peerName: device.displayName,
          senderId: widget.identity.deviceId,
          senderName: widget.identity.displayName,
          kind: ChatMessageKind.file,
          sentAt: DateTime.now(),
          isOutgoing: true,
          fileName: result.fileName,
          filePath: isSharedCache ? null : file.path,
          displayLocation: isSharedCache ? '系统共享缓存已自动清理' : file.path,
          fileSize: fileSize,
          isCache: !isSharedCache && _isAppCacheFile(file.path),
        ),
      );
      if (_sharedCachePaths.remove(file.path) && await file.exists()) {
        await file.delete();
      }
    }
  }

  /// Sends now when the peer is reachable; otherwise queues the text until it
  /// is seen again (see [_flushOutbox]).
  Future<void> _sendText(DiscoveredDevice requested, String text) async {
    await _trustDevice(requested.deviceId, reason: 'sent_text');
    final device = _reachableDeviceFor(requested);
    if (device == null) {
      await _queueOutgoing(requested, text: text.trim());
      return;
    }
    try {
      await _sendTextNow(device, text);
    } on TransferException catch (error) {
      if (!error.unreachable) rethrow;
      await _queueOutgoing(requested, text: text.trim());
    }
  }

  Future<void> _sendTextNow(DiscoveredDevice device, String text) async {
    if (device.isRemote) {
      final trimmed = text.trim();
      final uri = Uri.tryParse(trimmed);
      final isLink =
          uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty;
      final messageId = await _sendRemotePayload(
        device.deviceId,
        isLink ? RemotePayload.link(trimmed) : RemotePayload.text(trimmed),
      );
      _appendChat(
        ChatMessage(
          id: messageId,
          peerId: device.deviceId,
          peerName: device.displayName,
          senderId: widget.identity.deviceId,
          senderName: widget.identity.displayName,
          kind: ChatMessageKind.text,
          sentAt: DateTime.now(),
          isOutgoing: true,
          text: trimmed,
        ),
      );
      return;
    }
    late String messageId;
    final directDevice =
        _directDeviceFor(device.deviceId) ??
        (device.connectionMode == DeviceConnectionMode.direct ? device : null);
    final isConfirmedDirect = _directDeviceFor(device.deviceId) != null;
    final connectionTimeout = isConfirmedDirect
        ? TransferClient.confirmedConnectionTimeout
        : TransferClient.rememberedConnectionTimeout;
    final remoteFallback = _onlineRemoteDeviceFor(device.deviceId);
    if (directDevice != null) {
      try {
        messageId = await _transferClient.sendText(
          receiver: directDevice,
          senderId: widget.identity.deviceId,
          senderName: widget.identity.displayName,
          text: text,
          connectionTimeout: connectionTimeout,
        );
        _activateDirectPeer(directDevice);
      } on TransferException {
        if (_pairingRelay.hasSession(device.deviceId)) {
          try {
            messageId = await _pairingRelay.sendText(
              receiverId: device.deviceId,
              text: text,
            );
          } on TransferException {
            if (remoteFallback == null) rethrow;
            await _sendTextNow(remoteFallback, text);
            return;
          }
        } else if (remoteFallback != null) {
          await _sendTextNow(remoteFallback, text);
          return;
        } else {
          rethrow;
        }
      }
    } else if (_pairingRelay.hasSession(device.deviceId)) {
      try {
        messageId = await _pairingRelay.sendText(
          receiverId: device.deviceId,
          text: text,
        );
      } on TransferException {
        if (remoteFallback == null) rethrow;
        await _sendTextNow(remoteFallback, text);
        return;
      }
    } else if (remoteFallback != null) {
      await _sendTextNow(remoteFallback, text);
      return;
    } else {
      throw const TransferException('设备连接已经断开，请等待重新连接', unreachable: true);
    }
    _appendChat(
      ChatMessage(
        id: messageId,
        peerId: device.deviceId,
        peerName: device.displayName,
        senderId: widget.identity.deviceId,
        senderName: widget.identity.displayName,
        kind: ChatMessageKind.text,
        sentAt: DateTime.now(),
        isOutgoing: true,
        text: text.trim(),
      ),
    );
  }

  DiscoveredDevice? _directDeviceFor(String deviceId) {
    for (final device in _localDevices) {
      if (device.deviceId == deviceId) return device;
    }
    return null;
  }

  /// [forwardFiles]: files forwarded from another conversation, sent as soon
  /// as this one opens so its progress and stop button are visible.
  Future<void> _openChat(
    DiscoveredDevice device, {
    List<String> forwardFiles = const [],
  }) async {
    final sharedFiles = List<String>.from(_pendingSharedFiles);
    if (sharedFiles.isNotEmpty) {
      setState(() => _pendingSharedFiles.clear());
    }
    final latestDevice = _currentDeviceFor(device.deviceId, fallback: device);
    final liveNotifier = _liveDeviceNotifierFor(latestDevice);
    if (latestDevice.isOffline) {
      triggerFastReconnect();
    }
    final unreadCount = _unreadCountFor(device.deviceId);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ChatPage(
          device: latestDevice,
          liveDevice: liveNotifier,
          isReconnecting: _reconnectingNotifierFor(device.deviceId),
          messages: _messagesFor(device.deviceId),
          incomingProgress: _incomingProgressFor(device.deviceId),
          unreadCount: unreadCount,
          onSendText: (text) => _sendText(
            _currentDeviceFor(device.deviceId, fallback: liveNotifier.value),
            text,
          ),
          onSendFiles: (filePaths, onProgress, cancellation) => _sendFiles(
            _currentDeviceFor(device.deviceId, fallback: liveNotifier.value),
            onProgress,
            filePaths: filePaths,
            cancellation: cancellation,
          ),
          initialFilePaths: [...sharedFiles, ...forwardFiles],
          onClearConversation: (deleteCache) =>
              _clearConversation(device.deviceId, deleteCache: deleteCache),
          onRemoveDevice: () => _removeDevice(
            _currentDeviceFor(device.deviceId, fallback: liveNotifier.value),
          ),
          onDiscardUndelivered: (messageId) =>
              _removeChatMessage(device.deviceId, messageId),
          onDeleteMessage: (message) => _deleteChatMessage(message),
          onTranscribed: _setTranscript,
          onForward: _forwardMessage,
          forwardTargets: () => _devices,
          onCancelIncomingTransfer: (transferId) =>
              _cancelIncomingRemoteTransfer(device.deviceId, transferId),
        ),
      ),
    );
    // Leaving the conversation marks everything shown as read; the next open
    // starts a fresh "N 条新消息" bar.
    await _markConversationRead(device.deviceId);
    final remaining = <String>[];
    for (final filePath in sharedFiles) {
      if (await File(filePath).exists()) remaining.add(filePath);
    }
    if (mounted && remaining.isNotEmpty) {
      setState(() => _pendingSharedFiles.addAll(remaining));
    }
  }

  /// Long-press 删除. A cache file (pasted picture, forwarded copy, Android
  /// fallback copy) goes with the message unless another message uses it.
  Future<void> _deleteChatMessage(ChatMessage message) async {
    _removeChatMessage(message.peerId, message.id);
    await _diagnostics.log('chat_message_deleted kind=${message.kind.name}');
    final filePath = message.filePath;
    if (!message.isCache || filePath == null || _isFileReferenced(filePath)) {
      return;
    }
    final file = File(filePath);
    if (await file.exists()) await file.delete();
  }

  bool _isFileReferenced(String filePath) => _chatHistory.values.any(
    (messages) => messages.any((message) => message.filePath == filePath),
  );

  /// Long-press 转发. Text goes out in the background (queued if the target
  /// is offline). A file opens the target conversation and is sent there, so
  /// its progress and stop button are visible.
  Future<String?> _forwardMessage(
    ChatMessage message,
    DiscoveredDevice target,
  ) async {
    await _diagnostics.log(
      'chat_forward kind=${message.kind.name} '
      'route=${target.connectionMode.name}',
    );
    if (message.kind == ChatMessageKind.text) {
      final text = parseQuotedText(message.text ?? '').reply.trim();
      if (text.isEmpty) throw const TransferException('这条消息没有可以转发的文字');
      await _sendText(target, text);
      return _onlineDeviceFor(target.deviceId) == null
          ? '${target.displayName} 不在线，上线后自动发送'
          : '已转发给 ${target.displayName}';
    }
    final filePath = await _forwardableFile(message);
    if (!mounted) return null;
    Navigator.of(context).popUntil((route) => route.isFirst);
    unawaited(_openChat(target, forwardFiles: [filePath]));
    return null;
  }

  /// 图片查看 window → 发送: the edited picture goes into that conversation
  /// the same way as a forward (progress, offline queue and errors as usual).
  Future<void> _sendFromViewer(String peerId, String filePath) async {
    final target = _devices
        .where((device) => device.deviceId == peerId)
        .firstOrNull;
    await _diagnostics.log('image_viewer_send found=${target != null}');
    if (target == null || !mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    unawaited(_openChat(target, forwardFiles: [filePath]));
  }

  /// A readable local copy of a file message. Android files saved through
  /// 系统下载 only have a content URI and are copied to the outgoing cache.
  Future<String> _forwardableFile(ChatMessage message) async {
    final filePath = message.filePath;
    if (filePath != null && await File(filePath).exists()) return filePath;
    final contentUri = message.contentUri;
    if (Platform.isAndroid && contentUri != null) {
      return PlatformClipboardFiles.instance.copyContentUriToCache(contentUri);
    }
    throw const TransferException('文件已被移动或删除，无法转发');
  }

  Future<void> _clearConversation(
    String deviceId, {
    required bool deleteCache,
  }) async {
    final messages = _chatHistory.remove(deviceId) ?? const <ChatMessage>[];
    if (deleteCache) {
      for (final message in messages.where((message) => message.isCache)) {
        final filePath = message.filePath;
        // The same pasted picture may have been sent to another device too.
        if (filePath == null || _isFileReferenced(filePath)) continue;
        final file = File(filePath);
        if (await file.exists()) await file.delete();
      }
    }
    _messagesFor(deviceId).value = const [];
    await _chatStore.save(_chatHistory.values.expand((items) => items));
    // An offline peer with no history left drops out of the list.
    if (mounted) setState(_mergeDevices);
  }

  Future<void> _removeDevice(DiscoveredDevice device) async {
    await _clearConversation(device.deviceId, deleteCache: true);
    if (_pairingRelay.hasSession(device.deviceId)) {
      await _pairingRelay.disconnect(device.deviceId);
    }
    _savedPairingsByDevice.remove(device.deviceId);
    await _pairingStore.clearEndpoint(deviceId: device.deviceId);
    _savedPairing = await _pairingStore.loadEndpoint();
    _discovery.forgetPeer(device.deviceId);
    _removedDeviceIds.add(device.deviceId);
    _removedDeviceNames[device.deviceId] = device.displayName;
    await _saveRemovedDevices();
    if (_trustedDeviceIds.remove(device.deviceId)) {
      await _trustedStore.save(_trustedDeviceIds);
    }
    if (mounted) {
      setState(_mergeDevices);
    }
  }

  Future<void> _discardSharedFiles() async {
    final paths = List<String>.from(_pendingSharedFiles);
    setState(() => _pendingSharedFiles.clear());
    for (final filePath in paths) {
      _sharedCachePaths.remove(filePath);
      final file = File(filePath);
      if (await file.exists()) await file.delete();
    }
  }

  Future<void> _renameDevice() async {
    final name = await showDialog<String>(
      context: context,
      builder: (context) =>
          _RenameDeviceDialog(initialName: widget.identity.displayName),
    );

    final trimmed = name?.trim();
    if (trimmed == null || trimmed.isEmpty || trimmed.length > 40) return;
    await widget.saveIdentity(widget.identity.copyWith(displayName: trimmed));
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => SettingsPage(
          initialSettings: widget.settings,
          saveSettings: widget.saveSettings,
          initialRemoteSettings: widget.remoteSettings,
          saveRemoteSettings: widget.saveRemoteSettings,
          removedDevices: _removedDeviceEntries(),
          restoreRemovedDevice: (deviceId) =>
              _restoreRemovedDevice(deviceId, reason: 'settings'),
          restoreAllRemovedDevices: _restoreAllRemovedDevices,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return DeviceHomeView(
      identity: widget.identity,
      devices: _devices,
      onRename: _renameDevice,
      onOpenDevice: _openChat,
      onPair: _openPairingPage,
      onRefresh: triggerFastReconnect,
      onOpenSettings: _openSettings,
      remoteEnabled: widget.remoteSettings.enabled,
      remoteConnected: _remoteStatus == RemoteRelayStatus.connected,
      statusError: _statusError,
      onDismissStatusError: () => setState(() => _statusError = null),
      remoteError: _remoteError,
      onRetryRemote: _connectRemoteRelay,
      onDismissRemoteError: () => setState(() => _remoteError = null),
      pendingSharedFileCount: _pendingSharedFiles.length,
      onDiscardSharedFiles: _discardSharedFiles,
      queuedCounts: _queuedCounts,
      reconnectingDeviceIds: Set.unmodifiable(_reconnectingPeerIds),
    );
  }
}
