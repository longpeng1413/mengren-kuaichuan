part of 'app.dart';

extension _DeviceListPageRemoteTransfer on _DeviceListPageState {
  Future<void> _handleRemoteEnvelope(EncryptedRemoteEnvelope envelope) async {
    late final RemotePayload payload;
    try {
      payload = await _remoteCrypto.decrypt(
        envelope: envelope,
        familySecret: widget.remoteSettings.familySecret,
      );
    } catch (error, stackTrace) {
      await _diagnostics.log(
        'remote_decrypt_failed',
        error: error,
        stackTrace: stackTrace,
      );
      await _acknowledgeRemoteEnvelope(
        envelope.messageId,
        failureCode: 'decrypt_failed',
      );
      _showRemoteReceiveError('收到一条无法解密的公网消息，请核对所有设备的家庭加密口令');
      return;
    }
    final shouldLogEnvelope = payload.kind != RemotePayloadKind.fileChunk;
    if (shouldLogEnvelope) {
      await _diagnostics.log(
        'remote_envelope_received '
        'message=${envelope.messageId.substring(0, 8)} '
        'sender=${envelope.senderId.substring(0, 8)} '
        'bytes=${envelope.cipherText.length} '
        'kind=${payload.kind.name}',
      );
    }
    final peerName = _remotePeerName(envelope.senderId);
    try {
      switch (payload.kind) {
        case RemotePayloadKind.text:
        case RemotePayloadKind.link:
          _appendChat(
            ChatMessage(
              id: envelope.messageId,
              peerId: envelope.senderId,
              peerName: peerName,
              senderId: envelope.senderId,
              senderName: peerName,
              kind: ChatMessageKind.text,
              sentAt: envelope.sentAt,
              isOutgoing: false,
              text: payload.text,
            ),
          );
        case RemotePayloadKind.fileStart:
          await _startRemoteFile(envelope.senderId, peerName, payload);
        case RemotePayloadKind.fileChunk:
          await _writeRemoteFileChunk(envelope.senderId, peerName, payload);
        case RemotePayloadKind.fileEnd:
          await _completeRemoteFile(envelope.senderId, peerName, payload);
        case RemotePayloadKind.cancel:
          await _handleRemoteCancel(payload.transferId!);
      }
    } catch (error, stackTrace) {
      await _diagnostics.log(
        'remote_processing_failed kind=${payload.kind.name}',
        error: error,
        stackTrace: stackTrace,
      );
      await _acknowledgeRemoteEnvelope(
        envelope.messageId,
        failureCode: 'processing_failed',
      );
      _showRemoteReceiveError('公网消息已经收到，但保存或处理失败，请导出诊断日志');
      return;
    }
    if (shouldLogEnvelope) {
      await _diagnostics.log(
        'remote_envelope_processed '
        'message=${envelope.messageId.substring(0, 8)} '
        'kind=${payload.kind.name}',
      );
    }
    await _acknowledgeRemoteEnvelope(envelope.messageId);
  }

  Future<void> _handleRemoteCancel(String transferId) async {
    final outgoing = _remoteOutgoingCancellations[transferId];
    if (outgoing != null) {
      outgoing.cancel();
      await _diagnostics.log(
        'remote_file_cancelled_by_receiver transfer=${transferId.substring(0, 8)}',
      );
      return;
    }
    await _cancelRemoteFile(transferId);
  }

  Future<void> _acknowledgeRemoteEnvelope(
    String messageId, {
    String? failureCode,
  }) async {
    try {
      await _remoteRelay.acknowledgeEnvelope(
        messageId,
        failureCode: failureCode,
      );
    } catch (error, stackTrace) {
      await _diagnostics.log(
        'remote_receipt_failed message=${messageId.substring(0, 8)}',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _showRemoteReceiveError(String message) {
    if (!mounted) return;
    _setRemoteErrorState(message);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _remotePeerName(String deviceId) {
    for (final device in _remoteDevices) {
      if (device.deviceId == deviceId) return device.displayName;
    }
    return '远程设备 ${deviceId.substring(0, 4).toUpperCase()}';
  }

  Future<void> _startRemoteFile(
    String senderId,
    String senderName,
    RemotePayload payload,
  ) async {
    final transferId = payload.transferId!;
    await _cancelRemoteFile(transferId);
    try {
      final incoming = await _RemoteIncomingFile.create(
        transferId: transferId,
        senderId: senderId,
        senderName: senderName,
        fileName: payload.fileName!,
        totalBytes: payload.totalBytes!,
      );
      _remoteIncomingFiles[transferId] = incoming;
      _refreshRemoteIncomingTimeout(transferId);
      _receiveProgress(
        TransferProgressUpdate(
          transferId: transferId,
          peerId: senderId,
          peerName: senderName,
          fileName: incoming.fileName,
          transferredBytes: 0,
          totalBytes: incoming.totalBytes,
        ),
      );
    } catch (error, stackTrace) {
      await _diagnostics.log(
        'remote_file_prepare_failed',
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  Future<void> _writeRemoteFileChunk(
    String senderId,
    String senderName,
    RemotePayload payload,
  ) async {
    final transferId = payload.transferId!;
    if (_cancelledRemoteIncomingTransfers.contains(transferId)) return;
    final incoming = _remoteIncomingFiles[transferId];
    if (incoming == null ||
        incoming.senderId != senderId ||
        payload.chunkIndex != incoming.nextChunkIndex) {
      await _cancelRemoteFile(transferId);
      throw const TransferException('远程文件分块顺序无效');
    }
    final bytes = payload.bytes!;
    if (incoming.receivedBytes + bytes.length > incoming.totalBytes) {
      await _cancelRemoteFile(transferId);
      throw const TransferException('远程文件大小超过声明值');
    }
    await incoming.add(bytes);
    _refreshRemoteIncomingTimeout(transferId);
    if (incoming.shouldReportProgress) {
      _receiveProgress(
        TransferProgressUpdate(
          transferId: transferId,
          peerId: senderId,
          peerName: senderName,
          fileName: incoming.fileName,
          transferredBytes: incoming.receivedBytes,
          totalBytes: incoming.totalBytes,
        ),
      );
    }
  }

  Future<void> _completeRemoteFile(
    String senderId,
    String senderName,
    RemotePayload payload,
  ) async {
    final transferId = payload.transferId!;
    if (_cancelledRemoteIncomingTransfers.remove(transferId)) return;
    _remoteIncomingTimeouts.remove(transferId)?.cancel();
    final incoming = _remoteIncomingFiles.remove(transferId);
    if (incoming == null ||
        incoming.senderId != senderId ||
        incoming.receivedBytes != incoming.totalBytes) {
      await incoming?.abort();
      _incomingProgressFor(senderId).value = null;
      throw const TransferException('远程文件不完整');
    }
    try {
      final file = await incoming.complete();
      await _finalizeCompletedTransfer(
        CompletedTransfer(
          transferId: transferId,
          senderId: senderId,
          senderName: senderName,
          file: file,
          fileSize: incoming.totalBytes,
        ),
      );
    } catch (error, stackTrace) {
      await incoming.abort();
      await _diagnostics.log(
        'remote_file_finalize_failed',
        error: error,
        stackTrace: stackTrace,
      );
      _incomingProgressFor(senderId).value = null;
      rethrow;
    }
  }

  Future<void> _cancelRemoteFile(String transferId) async {
    _remoteIncomingTimeouts.remove(transferId)?.cancel();
    final incoming = _remoteIncomingFiles.remove(transferId);
    if (incoming == null) return;
    await incoming.abort();
    _receiveProgress(
      TransferProgressUpdate(
        transferId: transferId,
        peerId: incoming.senderId,
        peerName: incoming.senderName,
        fileName: incoming.fileName,
        transferredBytes: incoming.receivedBytes,
        totalBytes: incoming.totalBytes,
        cancelled: true,
      ),
    );
  }

  void _refreshRemoteIncomingTimeout(String transferId) {
    _remoteIncomingTimeouts.remove(transferId)?.cancel();
    _remoteIncomingTimeouts[transferId] = Timer(
      const Duration(seconds: 45),
      () => unawaited(_expireRemoteFile(transferId)),
    );
  }

  Future<void> _expireRemoteFile(String transferId) async {
    if (!_remoteIncomingFiles.containsKey(transferId)) return;
    await _diagnostics.log(
      'remote_file_receive_timeout transfer=${transferId.substring(0, 8)}',
    );
    await _cancelRemoteFile(transferId);
    _showRemoteReceiveError('公网文件超过 45 秒没有收到新数据，已停止接收并清理临时文件');
  }

  Future<void> _cancelIncomingRemoteTransfer(
    String senderId,
    String transferId,
  ) async {
    final incoming = _remoteIncomingFiles[transferId];
    if (incoming == null || incoming.senderId != senderId) return;
    _cancelledRemoteIncomingTransfers.add(transferId);
    Timer(
      const Duration(minutes: 5),
      () => _cancelledRemoteIncomingTransfers.remove(transferId),
    );
    await _cancelRemoteFile(transferId);
    try {
      await _sendRemotePayload(
        senderId,
        RemotePayload.cancel(transferId: transferId),
      ).timeout(const Duration(seconds: 5));
    } on Object {
      // Local cleanup is authoritative; the sender will also stop on timeout or
      // delivery failure if the cancellation notice cannot be delivered.
    }
    await _diagnostics.log(
      'remote_file_cancelled_by_receiver_ui '
      'transfer=${transferId.substring(0, 8)}',
    );
  }

  Future<void> _handleRemoteDisconnect() async {
    for (final cancellation in _remoteOutgoingCancellations.values.toList()) {
      cancellation.cancel();
    }
    for (final transferId in _remoteIncomingFiles.keys.toList()) {
      await _cancelRemoteFile(transferId);
    }
  }

  Future<String> _sendRemotePayload(
    String recipientId,
    RemotePayload payload,
  ) async {
    final queued = await _queueRemotePayload(recipientId, payload);
    final outcome = await _RemoteDeliveryOutcome.capture(queued.delivery);
    outcome.throwIfFailed();
    return queued.messageId;
  }

  Future<_RemoteQueuedPayload> _queueRemotePayload(
    String recipientId,
    RemotePayload payload, {
    TransferCancellationToken? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    if (_remoteRelay.status != RemoteRelayStatus.connected) {
      throw const TransferException(
        '公网 VPS 尚未连接，请稍后重试',
        unreachable: true,
      );
    }
    final envelope = await _remoteCrypto.encrypt(
      payload: payload,
      familySecret: widget.remoteSettings.familySecret,
      senderId: widget.identity.deviceId,
      recipientId: recipientId,
    );
    cancellation?.throwIfCancelled();
    return _RemoteQueuedPayload(
      messageId: envelope.messageId,
      delivery: _deliverRemoteEnvelope(envelope, payload),
    );
  }

  Future<void> _deliverRemoteEnvelope(
    EncryptedRemoteEnvelope envelope,
    RemotePayload payload,
  ) async {
    try {
      await _remoteRelay.sendEnvelope(envelope);
    } on RemoteRelayException catch (error) {
      final unreachable =
          error.code == 'recipient_offline' ||
          error.code == 'recipient_disconnected' ||
          error.code == 'not_connected';
      throw TransferException(
        _remoteDeliveryErrorText(error.code),
        unreachable: unreachable,
      );
    }
    if (payload.kind != RemotePayloadKind.fileChunk) {
      unawaited(
        _diagnostics.log(
          'remote_delivery_confirmed '
          'message=${envelope.messageId.substring(0, 8)} '
          'recipient=${envelope.recipientId.substring(0, 8)} '
          'kind=${payload.kind.name}',
        ),
      );
    }
  }

  Future<void> _sendRemoteFiles(
    DiscoveredDevice device,
    List<({String name, String path})> selectedFiles,
    void Function(String fileName, int sentBytes, int totalBytes) onProgress, {
    TransferCancellationToken? cancellation,
    bool queueWhenUnreachable = false,
  }) async {
    for (var i = 0; i < selectedFiles.length; i++) {
      final selectedFile = selectedFiles[i];
      cancellation?.throwIfCancelled();
      final mimeType = _remoteFileMimeType(selectedFile.name);
      final file = File(selectedFile.path);
      if (!await file.exists()) {
        throw TransferException('文件不存在或无法读取：${selectedFile.path}');
      }
      final fileSize = await file.length();
      if (fileSize < 1 || fileSize > RemotePayload.maxRemoteFileBytes) {
        throw const TransferException('公网中转单个文件最大支持 200 MiB，请改用局域网发送');
      }
      final transferId = randomRemoteId();
      final activeCancellation = cancellation ?? TransferCancellationToken();
      var remoteStarted = false;
      var startConfirmed = false;
      var completed = false;
      Future<void>? cancelDelivery;
      Future<void> notifyCancel() {
        return cancelDelivery ??= _sendRemotePayload(
          device.deviceId,
          RemotePayload.cancel(transferId: transferId),
        ).then((_) {}).catchError((Object _) {});
      }

      _remoteOutgoingCancellations[transferId] = activeCancellation;
      final removeCancellationListener = activeCancellation.addListener(() {
        if (remoteStarted) unawaited(notifyCancel());
      });
      RandomAccessFile? source;
      try {
        onProgress(selectedFile.name, 0, fileSize);
        unawaited(
          _diagnostics.log(
            'remote_file_send_start '
            'transfer=${transferId.substring(0, 8)} bytes=$fileSize',
          ),
        );
        final start = await _queueRemotePayload(
          device.deviceId,
          RemotePayload.fileStart(
            transferId: transferId,
            fileName: selectedFile.name,
            mimeType: mimeType,
            totalBytes: fileSize,
          ),
          cancellation: activeCancellation,
        );
        remoteStarted = true;
        final startOutcome = await _waitForRemoteDelivery(
          _RemoteDeliveryOutcome.capture(start.delivery),
          activeCancellation,
        );
        startOutcome.throwIfFailed();
        startConfirmed = true;
        source = await file.open();
        var queuedBytes = 0;
        var confirmedBytes = 0;
        var chunkIndex = 0;
        var lastProgressAt = DateTime.now();
        final pending = <_RemoteChunkDelivery>[];

        Future<void> confirmOldestChunk() async {
          final oldest = pending.removeAt(0);
          final outcome = await _waitForRemoteDelivery(
            oldest.outcome,
            activeCancellation,
          );
          outcome.throwIfFailed();
          confirmedBytes = oldest.endBytes;
          final now = DateTime.now();
          if (confirmedBytes == fileSize ||
              now.difference(lastProgressAt) >=
                  const Duration(milliseconds: 100)) {
            lastProgressAt = now;
            onProgress(selectedFile.name, confirmedBytes, fileSize);
          }
        }

        while (queuedBytes < fileSize) {
          activeCancellation.throwIfCancelled();
          final bytes = await source.read(RemotePayload.remoteFileChunkBytes);
          if (bytes.isEmpty) {
            throw const TransferException('读取文件时意外结束');
          }
          final queued = await _queueRemotePayload(
            device.deviceId,
            RemotePayload.fileChunk(
              transferId: transferId,
              chunkIndex: chunkIndex,
              bytes: bytes,
            ),
            cancellation: activeCancellation,
          );
          queuedBytes += bytes.length;
          chunkIndex += 1;
          pending.add(
            _RemoteChunkDelivery(
              endBytes: queuedBytes,
              outcome: _RemoteDeliveryOutcome.capture(queued.delivery),
            ),
          );
          if (pending.length >= remoteFileDeliveryWindow) {
            await confirmOldestChunk();
          }
        }
        while (pending.isNotEmpty) {
          await confirmOldestChunk();
        }
        activeCancellation.throwIfCancelled();
        final end = await _queueRemotePayload(
          device.deviceId,
          RemotePayload.fileEnd(transferId: transferId),
          cancellation: activeCancellation,
        );
        final endOutcome = await _waitForRemoteDelivery(
          _RemoteDeliveryOutcome.capture(end.delivery),
          activeCancellation,
        );
        endOutcome.throwIfFailed();
        completed = true;
        onProgress(selectedFile.name, fileSize, fileSize);
        unawaited(
          _diagnostics.log(
            'remote_file_send_complete '
            'transfer=${transferId.substring(0, 8)} bytes=$fileSize',
          ),
        );
        final isSharedCache = _sharedCachePaths.contains(file.path);
        _appendChat(
          ChatMessage(
            id: transferId,
            peerId: device.deviceId,
            peerName: device.displayName,
            senderId: widget.identity.deviceId,
            senderName: widget.identity.displayName,
            kind: ChatMessageKind.file,
            sentAt: DateTime.now(),
            isOutgoing: true,
            fileName: selectedFile.name,
            filePath: isSharedCache ? null : file.path,
            displayLocation: isSharedCache ? '系统共享缓存已自动清理' : file.path,
            fileSize: fileSize,
            isCache: !isSharedCache && _isAppCacheFile(file.path),
          ),
        );
        if (_sharedCachePaths.remove(file.path) && await file.exists()) {
          await file.delete();
        }
      } on TransferException catch (error) {
        if (!startConfirmed) {
          if (error.unreachable) {
            remoteStarted = false;
            if (queueWhenUnreachable) {
              await _queueFiles(device, selectedFiles.sublist(i));
              return;
            }
          }
          rethrow;
        }
        if (error.unreachable) {
          throw TransferException(error.message, unreachable: false);
        }
        rethrow;
      } finally {
        removeCancellationListener();
        await source?.close();
        if (remoteStarted && !completed) {
          await notifyCancel().timeout(
            const Duration(seconds: 5),
            onTimeout: () {},
          );
        }
        if (identical(
          _remoteOutgoingCancellations[transferId],
          activeCancellation,
        )) {
          _remoteOutgoingCancellations.remove(transferId);
        }
      }
    }
  }

  Future<_RemoteDeliveryOutcome> _waitForRemoteDelivery(
    Future<_RemoteDeliveryOutcome> delivery,
    TransferCancellationToken cancellation,
  ) async {
    if (cancellation.isCancelled) {
      throw const TransferCancelledException();
    }
    final cancelled = Completer<_RemoteDeliveryOutcome>();
    final removeCancellationListener = cancellation.addListener(() {
      if (!cancelled.isCompleted) {
        cancelled.complete(const _RemoteDeliveryOutcome.cancelled());
      }
    });
    final _RemoteDeliveryOutcome outcome;
    try {
      outcome = await Future.any<_RemoteDeliveryOutcome>([
        delivery,
        cancelled.future,
      ]);
    } finally {
      removeCancellationListener();
    }
    if (outcome.cancelled) throw const TransferCancelledException();
    return outcome;
  }
}

class _RenameDeviceDialog extends StatefulWidget {
  const _RenameDeviceDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameDeviceDialog> createState() => _RenameDeviceDialogState();
}

class _RenameDeviceDialogState extends State<_RenameDeviceDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() => Navigator.pop(context, _controller.text);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('修改设备名称'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        decoration: const InputDecoration(
          labelText: '设备名称',
          hintText: '例如：小李的笔记本',
        ),
        onSubmitted: (_) => _save(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _save, child: const Text('保存')),
      ],
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kibibytes = bytes / 1024;
  if (kibibytes < 1024) return '${kibibytes.toStringAsFixed(1)} KiB';
  final mebibytes = kibibytes / 1024;
  if (mebibytes < 1024) return '${mebibytes.toStringAsFixed(1)} MiB';
  return '${(mebibytes / 1024).toStringAsFixed(2)} GiB';
}

// Sixteen 256 KiB chunks keep 4 MiB of source data in flight. This is large
// enough to cover common cross-region latency and packet-loss recovery without
// allowing a 200 MiB transfer to accumulate unbounded WebSocket buffers.
const remoteFileDeliveryWindow = 16;

class _RemoteQueuedPayload {
  const _RemoteQueuedPayload({required this.messageId, required this.delivery});

  final String messageId;
  final Future<void> delivery;
}

class _RemoteChunkDelivery {
  const _RemoteChunkDelivery({required this.endBytes, required this.outcome});

  final int endBytes;
  final Future<_RemoteDeliveryOutcome> outcome;
}

class _RemoteDeliveryOutcome {
  const _RemoteDeliveryOutcome._({
    this.error,
    this.stackTrace,
    this.cancelled = false,
  });

  const _RemoteDeliveryOutcome.cancelled() : this._(cancelled: true);

  final Object? error;
  final StackTrace? stackTrace;
  final bool cancelled;

  static Future<_RemoteDeliveryOutcome> capture(Future<void> delivery) async {
    try {
      await delivery;
      return const _RemoteDeliveryOutcome._();
    } catch (error, stackTrace) {
      return _RemoteDeliveryOutcome._(error: error, stackTrace: stackTrace);
    }
  }

  void throwIfFailed() {
    final failure = error;
    if (failure == null) return;
    Error.throwWithStackTrace(failure, stackTrace ?? StackTrace.current);
  }
}

String _remoteFileMimeType(String fileName) {
  return switch (path.extension(fileName).toLowerCase()) {
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.png' => 'image/png',
    '.gif' => 'image/gif',
    '.webp' => 'image/webp',
    '.bmp' => 'image/bmp',
    '.mp4' => 'video/mp4',
    '.mkv' => 'video/x-matroska',
    '.mov' => 'video/quicktime',
    '.avi' => 'video/x-msvideo',
    '.mp3' => 'audio/mpeg',
    '.wav' => 'audio/wav',
    '.pdf' => 'application/pdf',
    '.apk' => 'application/vnd.android.package-archive',
    '.zip' => 'application/zip',
    '.7z' => 'application/x-7z-compressed',
    '.rar' => 'application/vnd.rar',
    '.txt' => 'text/plain',
    _ => 'application/octet-stream',
  };
}

String _remoteErrorText(String code) => switch (code) {
  'recipient_offline' => '对方远程设备已经离线',
  'protocol_mismatch' => '远程协议版本不一致，请升级两端软件',
  'connection_closed' || 'connection_error' => '公网 VPS 连接已断开，正在自动重试',
  _ => '公网 VPS 返回错误：$code',
};

String _remoteDeliveryErrorText(String code) => switch (code) {
  'recipient_offline' || 'recipient_disconnected' => '对方远程设备已经离线',
  'delivery_timeout' => '对方没有确认收到，请确认对方软件保持运行并升级到同一版本',
  'decrypt_failed' => '对方无法解密，请重新核对所有设备的家庭加密口令',
  'processing_failed' => '对方已收到密文，但保存或处理失败，请导出对方诊断日志',
  'protocol_mismatch' => '远程协议版本不一致，请升级两端软件',
  _ => '公网传输失败：$code',
};

class _RemoteIncomingFile {
  _RemoteIncomingFile._({
    required this.transferId,
    required this.senderId,
    required this.senderName,
    required this.fileName,
    required this.totalBytes,
    required this.partFile,
    required this.sink,
  });

  final String transferId;
  final String senderId;
  final String senderName;
  final String fileName;
  final int totalBytes;
  final File partFile;
  final IOSink sink;
  int receivedBytes = 0;
  int nextChunkIndex = 0;
  int _bytesSinceFlush = 0;
  DateTime _lastProgressAt = DateTime.now();
  bool _closed = false;

  static Future<_RemoteIncomingFile> create({
    required String transferId,
    required String senderId,
    required String senderName,
    required String fileName,
    required int totalBytes,
  }) async {
    final root = await getTemporaryDirectory();
    final directory = Directory(
      path.join(root.path, 'remote-incoming', transferId),
    );
    await directory.create(recursive: true);
    final safeName = path
        .basename(fileName)
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
    final finalName = safeName.isEmpty ? 'remote-file' : safeName;
    final partFile = File(path.join(directory.path, '$finalName.part'));
    return _RemoteIncomingFile._(
      transferId: transferId,
      senderId: senderId,
      senderName: senderName,
      fileName: finalName,
      totalBytes: totalBytes,
      partFile: partFile,
      sink: partFile.openWrite(),
    );
  }

  Future<void> add(List<int> bytes) async {
    if (_closed) throw StateError('remote file is already closed');
    sink.add(bytes);
    receivedBytes += bytes.length;
    nextChunkIndex += 1;
    _bytesSinceFlush += bytes.length;
    if (_bytesSinceFlush >= 8 * 1024 * 1024) {
      await sink.flush();
      _bytesSinceFlush = 0;
    }
  }

  bool get shouldReportProgress {
    final now = DateTime.now();
    if (receivedBytes == totalBytes ||
        now.difference(_lastProgressAt) >= const Duration(milliseconds: 100)) {
      _lastProgressAt = now;
      return true;
    }
    return false;
  }

  Future<File> complete() async {
    if (_closed) throw StateError('remote file is already closed');
    _closed = true;
    await sink.flush();
    await sink.close();
    if (receivedBytes != totalBytes) {
      throw const FileSystemException('remote file size mismatch');
    }
    final target = File(
      partFile.path.substring(0, partFile.path.length - '.part'.length),
    );
    return partFile.rename(target.path);
  }

  Future<void> abort() async {
    if (!_closed) {
      _closed = true;
      await sink.close();
    }
    final directory = partFile.parent;
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}
