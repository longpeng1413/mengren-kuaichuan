import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

enum ChatMessageKind { text, file }

/// Outgoing items that have not reached the peer yet. A queued message is the
/// outbox entry itself: it is sent once the peer comes online again.
enum ChatDeliveryState { queued, failed }

class IncomingTextMessage {
  const IncomingTextMessage({
    required this.messageId,
    required this.senderId,
    required this.senderName,
    required this.text,
    required this.sentAt,
  });

  final String messageId;
  final String senderId;
  final String senderName;
  final String text;
  final DateTime sentAt;
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.peerId,
    required this.peerName,
    required this.senderId,
    required this.senderName,
    required this.kind,
    required this.sentAt,
    required this.isOutgoing,
    this.text,
    this.fileName,
    this.filePath,
    this.contentUri,
    this.displayLocation,
    this.fileSize,
    this.isCache = false,
    this.deliveryState,
    this.deliveryNote,
    this.transcript,
  });

  final String id;
  final String peerId;
  final String peerName;
  final String senderId;
  final String senderName;
  final ChatMessageKind kind;
  final DateTime sentAt;
  final bool isOutgoing;
  final String? text;
  final String? fileName;
  final String? filePath;
  final String? contentUri;
  final String? displayLocation;
  final int? fileSize;
  final bool isCache;
  final ChatDeliveryState? deliveryState;

  /// Why a failed item was not sent, shown under the bubble.
  final String? deliveryNote;

  /// Voice message converted to text on this device (转文字).
  final String? transcript;

  bool get isQueued => deliveryState == ChatDeliveryState.queued;

  ChatMessage withTranscript(String? value) => ChatMessage(
    id: id,
    peerId: peerId,
    peerName: peerName,
    senderId: senderId,
    senderName: senderName,
    kind: kind,
    sentAt: sentAt,
    isOutgoing: isOutgoing,
    text: text,
    fileName: fileName,
    filePath: filePath,
    contentUri: contentUri,
    displayLocation: displayLocation,
    fileSize: fileSize,
    isCache: isCache,
    deliveryState: deliveryState,
    deliveryNote: deliveryNote,
    transcript: value,
  );

  ChatMessage withDelivery(ChatDeliveryState? state, {String? note}) =>
      ChatMessage(
        id: id,
        peerId: peerId,
        peerName: peerName,
        senderId: senderId,
        senderName: senderName,
        kind: kind,
        sentAt: sentAt,
        isOutgoing: isOutgoing,
        text: text,
        fileName: fileName,
        filePath: filePath,
        contentUri: contentUri,
        displayLocation: displayLocation,
        fileSize: fileSize,
        isCache: isCache,
        deliveryState: state,
        deliveryNote: note,
        transcript: transcript,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'peerId': peerId,
    'peerName': peerName,
    'senderId': senderId,
    'senderName': senderName,
    'kind': kind.name,
    // Always UTC. Writing the local wall clock made old messages jump into the
    // future (and to the newest end of the chat) after the computer's timezone
    // changed: 08:44 written in Beijing was later read as 08:44 in California.
    'sentAt': sentAt.toUtc().toIso8601String(),
    'isOutgoing': isOutgoing,
    'text': text,
    'fileName': fileName,
    'filePath': filePath,
    'contentUri': contentUri,
    'displayLocation': displayLocation,
    'fileSize': fileSize,
    'isCache': isCache,
    if (deliveryState != null) 'deliveryState': deliveryState!.name,
    if (deliveryNote != null) 'deliveryNote': deliveryNote,
    if (transcript != null) 'transcript': transcript,
  };

  /// Reads a stored timestamp. Records written before v1.12.2 kept the local
  /// wall clock without a timezone; if the computer's timezone changed since,
  /// such a value can land in the future and push old pictures to the newest
  /// end of the chat. Reading it as UTC is the only interpretation that cannot
  /// put a message after "now", so legacy future values are repaired that way.
  static DateTime? _readSentAt(String raw) {
    final parsed = DateTime.tryParse(raw);
    if (parsed == null || parsed.isUtc) return parsed;
    final now = DateTime.now();
    if (!parsed.isAfter(now.add(const Duration(hours: 2)))) return parsed;
    var repaired = DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    );
    while (repaired.isAfter(now)) {
      repaired = repaired.subtract(const Duration(days: 1));
    }
    return repaired;
  }

  static ChatMessage? tryFromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final id = value['id'];
    final peerId = value['peerId'];
    final peerName = value['peerName'];
    final senderId = value['senderId'];
    final senderName = value['senderName'];
    final kindName = value['kind'];
    final sentAt = _readSentAt(value['sentAt']?.toString() ?? '');
    final isOutgoing = value['isOutgoing'];
    final kind = ChatMessageKind.values.where(
      (candidate) => candidate.name == kindName,
    );
    if (id is! String ||
        peerId is! String ||
        peerName is! String ||
        senderId is! String ||
        senderName is! String ||
        sentAt == null ||
        isOutgoing is! bool ||
        kind.isEmpty) {
      return null;
    }
    return ChatMessage(
      id: id,
      peerId: peerId,
      peerName: peerName,
      senderId: senderId,
      senderName: senderName,
      kind: kind.first,
      sentAt: sentAt,
      isOutgoing: isOutgoing,
      text: value['text'] as String?,
      fileName: value['fileName'] as String?,
      filePath: value['filePath'] as String?,
      contentUri: value['contentUri'] as String?,
      displayLocation: value['displayLocation'] as String?,
      fileSize: value['fileSize'] as int?,
      isCache: value['isCache'] as bool? ?? false,
      deliveryState: ChatDeliveryState.values
          .where((state) => state.name == value['deliveryState'])
          .firstOrNull,
      deliveryNote: value['deliveryNote'] as String?,
      transcript: value['transcript'] as String?,
    );
  }
}

class ChatHistoryStore {
  static const _storageKey = 'chat_history_v1';
  static const _maximumMessages = 1000;
  bool _writing = false;
  List<ChatMessage>? _latestSnapshot;
  List<Completer<void>> _waitingCompleters = <Completer<void>>[];

  Future<List<ChatMessage>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_storageKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .map(ChatMessage.tryFromJson)
          .whereType<ChatMessage>()
          .toList();
    } on FormatException {
      return const [];
    }
  }

  List<ChatMessage> _trimForStorage(Iterable<ChatMessage> messages) {
    final queued = <ChatMessage>[];
    final nonQueued = <ChatMessage>[];
    for (final message in messages) {
      if (message.isQueued) {
        queued.add(message);
      } else {
        nonQueued.add(message);
      }
    }
    nonQueued.sort((left, right) => left.sentAt.compareTo(right.sentAt));
    final nonQueuedBudget = math.max(0, _maximumMessages - queued.length);
    final retainedNonQueued = nonQueued.length <= nonQueuedBudget
        ? nonQueued
        : nonQueued.sublist(nonQueued.length - nonQueuedBudget);
    final retained = <ChatMessage>[...queued, ...retainedNonQueued]
      ..sort((left, right) => left.sentAt.compareTo(right.sentAt));
    return retained;
  }

  Future<void> save(Iterable<ChatMessage> messages) {
    _latestSnapshot = List<ChatMessage>.of(messages);
    final completer = Completer<void>();
    _waitingCompleters.add(completer);
    if (!_writing) {
      unawaited(_drainSaves());
    }
    return completer.future;
  }

  Future<void> _drainSaves() async {
    _writing = true;
    try {
      while (_latestSnapshot != null) {
        final snapshot = _latestSnapshot!;
        final batchCompleters = _waitingCompleters;
        _latestSnapshot = null;
        _waitingCompleters = <Completer<void>>[];
        try {
          final retained = _trimForStorage(snapshot);
          final encoded = jsonEncode(
            retained.map((message) => message.toJson()).toList(),
          );
          final preferences = await SharedPreferences.getInstance();
          await preferences.setString(_storageKey, encoded);
          for (final completer in batchCompleters) {
            if (!completer.isCompleted) completer.complete();
          }
        } catch (error, stackTrace) {
          for (final completer in batchCompleters) {
            if (!completer.isCompleted) {
              completer.completeError(error, stackTrace);
            }
          }
        }
      }
    } finally {
      _writing = false;
    }
  }
}
