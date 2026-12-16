import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as path;

import '../discovery/discovered_device.dart';
import '../network/local_network_service.dart';
import 'transfer_models.dart';

/// Shown when the connection is cut without an answer from the receiver.
/// Seen in practice with AdGuard filtering 猛人快传.exe on the sender.
const interceptedConnectionHint =
    '可能被 AdGuard、杀毒软件或防火墙等拦截，可在该软件里把猛人快传设为不过滤';

/// How far a file send got when the connection dropped.
enum _SendStage { offer, content, awaitingReply }

class _ConnectionDropped implements Exception {
  const _ConnectionDropped(this.stage, this.detail);

  final _SendStage stage;
  final String detail;
}

class TransferClient {
  const TransferClient({this.retryDelay = const Duration(milliseconds: 600)});

  /// Pause before retrying an offer whose connection was cut; tests use zero.
  final Duration retryDelay;

  /// Retries only cover drops before any file data left, within this time of
  /// asking: later the receiver may be showing a confirmation dialog.
  static const confirmedConnectionTimeout = Duration(seconds: 5);
  static const rememberedConnectionTimeout = Duration(milliseconds: 1200);
  static const _quickDropWindow = Duration(seconds: 3);
  static const _maximumAttempts = 3;

  Future<DiscoveredDevice?> pingDevice(
    InternetAddress address,
    int port, {
    String? localDeviceId,
    Duration timeout = const Duration(milliseconds: 800),
  }) async {
    if (port < 1 || port > 65535) return null;
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = Duration.zero;
    try {
      final uri = Uri(
        scheme: 'http',
        host: address.address,
        port: port,
        path: '/v1/ping',
      );
      final request = await client.getUrl(uri).timeout(timeout);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(timeout)) {
        bytes.addAll(chunk);
        if (bytes.length > 4096) return null;
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) return null;
      final deviceId = decoded['deviceId'];
      final displayName = decoded['displayName'];
      final platform = decoded['platform'];
      final transferPort = decoded['transferPort'];
      if (deviceId is! String ||
          deviceId.length < 8 ||
          deviceId.length > 128 ||
          deviceId == localDeviceId ||
          displayName is! String ||
          displayName.trim().isEmpty ||
          displayName.length > 80 ||
          (platform != 'android' && platform != 'windows')) {
        return null;
      }
      final resolvedPort =
          transferPort is int && transferPort >= 1 && transferPort <= 65535
          ? transferPort
          : port;
      return DiscoveredDevice(
        deviceId: deviceId,
        displayName: displayName.trim(),
        platform: platform as String,
        address: address,
        transferPort: resolvedPort,
        lastSeen: DateTime.now(),
        connectionMode: DeviceConnectionMode.direct,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<String> sendText({
    required DiscoveredDevice receiver,
    required String senderId,
    required String senderName,
    required String text,
    Duration connectionTimeout = confirmedConnectionTimeout,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) throw const TransferException('消息不能为空');
    if (trimmed.length > 16000) {
      throw const TransferException('单条消息不能超过 16000 个字符');
    }
    final messageId = _randomClientId();
    final client = HttpClient()..connectionTimeout = connectionTimeout;
    try {
      final uri = Uri(
        scheme: 'http',
        host: receiver.address.address,
        port: receiver.transferPort,
        path: '/v1/messages',
      );
      final request = await client
          .postUrl(uri)
          .timeout(
            connectionTimeout,
            onTimeout: () => throw const SocketException('Connection timed out'),
          );
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'messageId': messageId,
          'senderId': senderId,
          'senderName': senderName,
          'text': trimmed,
          'sentAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode != HttpStatus.created) {
        throw TransferException(_readError(body, response.statusCode));
      }
      return messageId;
    } on SocketException catch (error) {
      throw TransferException('无法连接接收设备：${error.message}', unreachable: true);
    } on HttpException {
      throw const TransferException(
        '消息发出后连接被断开，对方可能已经收到；$interceptedConnectionHint',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<TransferResult> sendFile({
    required DiscoveredDevice receiver,
    required String senderId,
    required String senderName,
    required File file,
    TransferProgress? onProgress,
    TransferCancellationToken? cancellation,
    Duration connectionTimeout = confirmedConnectionTimeout,
  }) async {
    for (var attempt = 1; ; attempt++) {
      final started = Stopwatch()..start();
      try {
        return await _sendFileOnce(
          receiver: receiver,
          senderId: senderId,
          senderName: senderName,
          file: file,
          onProgress: onProgress,
          cancellation: cancellation,
          connectionTimeout: connectionTimeout,
        );
      } on _ConnectionDropped catch (dropped) {
        if (cancellation?.isCancelled ?? false) {
          throw const TransferCancelledException();
        }
        // Nothing of the file has left yet, so asking again cannot create a
        // duplicate on the receiver.
        if (dropped.stage == _SendStage.offer &&
            started.elapsed < _quickDropWindow &&
            attempt < _maximumAttempts) {
          await Future<void>.delayed(retryDelay * attempt);
          continue;
        }
        throw TransferException(switch (dropped.stage) {
          _SendStage.offer =>
            '连接被中途断开，文件还没有发出；$interceptedConnectionHint',
          _SendStage.content =>
            '传输到一半连接被断开，文件没有发完；$interceptedConnectionHint',
          _SendStage.awaitingReply =>
            '文件已全部发出，但没收到对方的确认：对方可能已经收到，'
                '请先在对方那边确认，不要急着重发；$interceptedConnectionHint',
        });
      }
    }
  }

  Future<TransferResult> _sendFileOnce({
    required DiscoveredDevice receiver,
    required String senderId,
    required String senderName,
    required File file,
    TransferProgress? onProgress,
    TransferCancellationToken? cancellation,
    Duration connectionTimeout = confirmedConnectionTimeout,
  }) async {
    final transferId = _randomClientId();
    var stage = _SendStage.offer;
    final client = HttpClient()..connectionTimeout = connectionTimeout;
    final removeCancellationListener = cancellation?.addListener(() {
      unawaited(_cancelRemoteTransfer(receiver, transferId));
      client.close(force: true);
    });
    final fileSize = await file.length();
    final fileName = path.basename(file.path);
    try {
      cancellation?.throwIfCancelled();
      final createUri = Uri(
        scheme: 'http',
        host: receiver.address.address,
        port: receiver.transferPort,
        path: '/v1/transfers',
      );
      final createRequest = await client
          .postUrl(createUri)
          .timeout(
            connectionTimeout,
            onTimeout: () => throw const SocketException('Connection timed out'),
          );
      createRequest.headers.contentType = ContentType.json;
      createRequest.write(
        jsonEncode({
          'senderId': senderId,
          'senderName': senderName,
          'fileName': fileName,
          'fileSize': fileSize,
          'transferId': transferId,
        }),
      );
      final createResponse = await createRequest.close();
      cancellation?.throwIfCancelled();
      final createBody = await utf8.decoder.bind(createResponse).join();
      if (createResponse.statusCode != HttpStatus.created) {
        throw TransferException(
          _readError(createBody, createResponse.statusCode),
        );
      }

      final createJson = jsonDecode(createBody);
      if (createJson is! Map<String, dynamic> ||
          createJson['transferId'] is! String) {
        throw const TransferException('接收方返回了无效响应');
      }
      final acceptedTransferId = createJson['transferId'] as String;
      if (acceptedTransferId != transferId) {
        throw const TransferException('接收方返回了错误的传输编号');
      }

      final contentUri = Uri(
        scheme: 'http',
        host: receiver.address.address,
        port: receiver.transferPort,
        path: '/v1/transfers/$acceptedTransferId/content',
      );
      final contentRequest = await client.putUrl(contentUri);
      contentRequest.contentLength = fileSize;
      onProgress?.call(0, fileSize);
      stage = _SendStage.content;
      await contentRequest.addStream(
        _fileChunksWithProgress(file, fileSize, onProgress, cancellation),
      );
      cancellation?.throwIfCancelled();
      stage = _SendStage.awaitingReply;
      final contentResponse = await contentRequest.close();
      final contentBody = await utf8.decoder.bind(contentResponse).join();
      if (contentResponse.statusCode != HttpStatus.ok) {
        throw TransferException(
          _readError(contentBody, contentResponse.statusCode),
        );
      }

      final contentJson = jsonDecode(contentBody);
      if (contentJson is! Map<String, dynamic> ||
          contentJson['savedFileName'] is! String) {
        throw const TransferException('接收方未确认文件保存结果');
      }
      return TransferResult(
        fileName: fileName,
        savedFileName: contentJson['savedFileName'] as String,
      );
    } on SocketException catch (error) {
      if (cancellation?.isCancelled ?? false) {
        throw const TransferCancelledException();
      }
      // Once the receiver agreed, a socket error is a cut connection, not an
      // offline device (which would wrongly queue the file for later).
      if (stage != _SendStage.offer) {
        throw _ConnectionDropped(stage, error.message);
      }
      throw TransferException('无法连接接收设备：${error.message}', unreachable: true);
    } on HttpException catch (error) {
      if (cancellation?.isCancelled ?? false) {
        throw const TransferCancelledException();
      }
      throw _ConnectionDropped(stage, error.message);
    } on FormatException {
      throw const TransferException('接收方返回了无法识别的数据');
    } on _ConnectionDropped {
      rethrow;
    } catch (_) {
      if (cancellation?.isCancelled ?? false) {
        throw const TransferCancelledException();
      }
      rethrow;
    } finally {
      removeCancellationListener?.call();
      client.close(force: true);
    }
  }

  static String _readError(String body, int statusCode) {
    try {
      final value = jsonDecode(body);
      final error = value is Map<String, dynamic> ? value['error'] : null;
      switch (error) {
        case 'rejected':
          return '接收方拒绝了文件';
        case 'confirmation_timeout':
          return '等待接收方确认超时';
        case 'file_size_mismatch':
          return '文件大小校验失败';
        case 'file_too_large':
          return '发送的数据超过声明大小';
        case 'write_failed':
          return '接收方保存文件失败';
        case 'cancelled':
          return '发送已取消';
      }
    } on FormatException {
      // Fall through to the generic status message.
    }
    return '传输失败（HTTP $statusCode）';
  }
}

Future<void> _cancelRemoteTransfer(
  DiscoveredDevice receiver,
  String transferId,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final request = await client.deleteUrl(
      Uri(
        scheme: 'http',
        host: receiver.address.address,
        port: receiver.transferPort,
        path: '/v1/transfers/$transferId',
      ),
    );
    final response = await request.close();
    await response.drain<void>();
  } catch (_) {
    // Closing the primary upload still stops the sender. The receiver also
    // removes a short/incomplete body if this best-effort signal cannot arrive.
  } finally {
    client.close(force: true);
  }
}

Stream<List<int>> _fileChunksWithProgress(
  File file,
  int total,
  TransferProgress? onProgress,
  TransferCancellationToken? cancellation,
) async* {
  var transferred = 0;
  DateTime? lastProgressAt;
  final input = await file.open();
  try {
    while (transferred < total) {
      cancellation?.throwIfCancelled();
      final chunk = await input.read(min(1024 * 1024, total - transferred));
      if (chunk.isEmpty) break;
      transferred += chunk.length;
      final now = DateTime.now();
      if (transferred == total ||
          lastProgressAt == null ||
          now.difference(lastProgressAt) >= const Duration(milliseconds: 100)) {
        lastProgressAt = now;
        onProgress?.call(transferred, total);
      }
      yield chunk;
    }
  } finally {
    await input.close();
  }
}

String _randomClientId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class TransferException implements Exception {
  const TransferException(this.message, {this.unreachable = false});

  final String message;

  /// The receiver could not be reached at all (offline, asleep, out of
  /// range), as opposed to refusing or failing mid-way. Such sends are queued
  /// until the peer is seen again.
  final bool unreachable;

  @override
  String toString() => message;
}

/// Generates candidate IPv4 hosts in the primary physical LAN `/24` subnet,
/// ordering hosts closest to [preferredHintAddress] first so DHCP address
/// changes are rediscovered in the first probe batch.
List<InternetAddress> buildSubnetProbeTargets({
  required Iterable<LocalNetworkAddress> interfaces,
  Set<String> excludeAddresses = const {},
  String? preferredHintAddress,
}) {
  final list = interfaces.toList(growable: false);
  LocalNetworkAddress? primary;
  for (final item in list) {
    if (isValidIpv4(item.address) && !item.address.startsWith('169.254.')) {
      primary = item;
      break;
    }
  }
  if (primary == null) return const [];

  final localSet = list.map((item) => item.address).toSet();
  final parts = primary.address.split('.');
  final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';

  int? hintOctet;
  if (preferredHintAddress != null &&
      isValidIpv4(preferredHintAddress) &&
      preferredHintAddress.startsWith('$prefix.')) {
    hintOctet = int.tryParse(preferredHintAddress.split('.')[3]);
  }

  final octets = <int>[];
  for (var octet = 1; octet <= 254; octet++) {
    final ip = '$prefix.$octet';
    if (localSet.contains(ip) || excludeAddresses.contains(ip)) continue;
    octets.add(octet);
  }
  if (hintOctet != null) {
    final targetOctet = hintOctet;
    octets.sort(
      (left, right) =>
          (left - targetOctet).abs().compareTo((right - targetOctet).abs()),
    );
  }
  return [for (final octet in octets) InternetAddress('$prefix.$octet')];
}

Future<List<DiscoveredDevice>> scanSubnetForPeers({
  required List<InternetAddress> targets,
  required Iterable<int> ports,
  required TransferClient client,
  String? localDeviceId,
  int maxConcurrency = 24,
  Duration timeout = const Duration(milliseconds: 350),
  bool Function()? shouldStop,
  void Function(DiscoveredDevice device)? onFound,
}) async {
  final uniquePorts = ports
      .where((port) => port >= 1 && port <= 65535)
      .toSet()
      .toList(growable: false);
  if (targets.isEmpty || uniquePorts.isEmpty) return const [];

  final queue = <({InternetAddress address, int port})>[
    for (final address in targets)
      for (final port in uniquePorts) (address: address, port: port),
  ];
  final workerCount = min(maxConcurrency.clamp(1, 24), queue.length);
  var cursor = 0;
  final found = <DiscoveredDevice>[];

  Future<void> worker() async {
    while (true) {
      if (shouldStop?.call() ?? false) return;
      if (cursor >= queue.length) return;
      final task = queue[cursor++];
      final device = await client.pingDevice(
        task.address,
        task.port,
        localDeviceId: localDeviceId,
        timeout: timeout,
      );
      if (device != null) {
        found.add(device);
        onFound?.call(device);
      }
    }
  }

  await Future.wait(List.generate(workerCount, (_) => worker()));
  return found;
}
