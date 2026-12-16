import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

import '../diagnostics/diagnostic_log_service.dart';
import '../discovery/discovered_device.dart';
import '../image_edit/image_editor_page.dart';
import '../image_view/desktop_viewer_host.dart';
import '../image_view/viewer_protocol.dart';
import '../storage/received_file_service.dart';
import '../transfer/transfer_client.dart' show TransferException;
import '../transfer/transfer_models.dart';
import 'chat_camera_page.dart';
import 'chat_message.dart';
import 'chat_dates.dart';
import 'chat_quote.dart';
import 'chat_text_message.dart';
import 'chat_thumbnail.dart';
import 'image_viewer.dart';
import 'clipboard_files.dart';
import 'local_file_probe_cache.dart';
import '../voice/speech_download_dialog.dart';
import '../voice/speech_service.dart';
import '../voice/voice_audio.dart';
import '../voice/voice_level.dart';
import '../voice/voice_store.dart';

part 'chat_page_widgets.dart';

typedef SendChatText = Future<void> Function(String text);
typedef ClearConversation = Future<void> Function(bool deleteCache);
typedef RemoveDevice = Future<void> Function();
typedef CancelIncomingTransfer = Future<void> Function(String transferId);
typedef PickAndSendFiles = Future<void> Function(
  Iterable<String>? filePaths,
  void Function(String fileName, int sentBytes, int totalBytes) onProgress,
  TransferCancellationToken cancellation,
);

/// Forwards [message] to [target]; returns a short note for the user, or null
/// when the app switched to the target conversation to show the progress.
typedef ForwardChatMessage = Future<String?> Function(
  ChatMessage message,
  DiscoveredDevice target,
);

const double _composerButtonSize = 40;
const double _mobileComposerTapSize = 48;

class ChatPage extends StatefulWidget {
  const ChatPage({
    required this.device,
    this.liveDevice,
    required this.messages,
    required this.incomingProgress,
    required this.onSendText,
    required this.onSendFiles,
    required this.onClearConversation,
    required this.onRemoveDevice,
    this.onCancelIncomingTransfer,
    this.onDiscardUndelivered,
    this.onDeleteMessage,
    this.onForward,
    this.forwardTargets,
    this.clipboard,
    this.onTranscribed,
    this.voiceRecorder,
    this.speech,
    this.captureMedia,
    this.initialFilePaths = const [],
    this.unreadCount = 0,
    this.isReconnecting,
    super.key,
  });

  final DiscoveredDevice device;
  final ValueListenable<DiscoveredDevice>? liveDevice;
  final ValueListenable<bool>? isReconnecting;
  final ValueListenable<List<ChatMessage>> messages;
  final ValueListenable<TransferProgressUpdate?> incomingProgress;
  final SendChatText onSendText;
  final PickAndSendFiles onSendFiles;
  final ClearConversation onClearConversation;
  final RemoveDevice onRemoveDevice;
  final CancelIncomingTransfer? onCancelIncomingTransfer;

  /// Cancels a queued message/file or removes one that failed to send.
  final void Function(String messageId)? onDiscardUndelivered;

  /// Long-press 删除: removes the message from this device's history only.
  final Future<void> Function(ChatMessage message)? onDeleteMessage;

  /// Long-press 转发 to another device (online, offline or via VPS).
  final ForwardChatMessage? onForward;
  final List<DiscoveredDevice> Function()? forwardTargets;

  /// Pasting pictures/files from the clipboard; tests pass a fake.
  final ClipboardFileSource? clipboard;
  final Future<String?> Function(BuildContext context, bool video)?
  captureMedia;

  /// Saves the text of a voice message (转文字), or null to hide it.
  final Future<void> Function(ChatMessage message, String? text)? onTranscribed;

  /// Microphone and offline speech recognition; tests pass fakes.
  final VoiceRecorder? voiceRecorder;
  final SpeechEngine? speech;
  final List<String> initialFilePaths;

  /// Incoming messages newer than the last visit. WeChat-style: the chat still
  /// opens at the newest message, and a small "N 条新消息" bar marks where the
  /// unseen ones start instead of leaving the view at an old position.
  final int unreadCount;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with WidgetsBindingObserver {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scrollController = ScrollController();
  bool _sending = false;
  bool _capturing = false;
  bool get _busy => _sending || _capturing;
  String? _sendingFileName;
  int _sentBytes = 0;
  int _totalBytes = 0;
  DateTime? _outgoingStartedAt;
  double _outgoingBytesPerSecond = 0;
  String? _incomingTransferId;
  DateTime? _incomingStartedAt;
  double _incomingBytesPerSecond = 0;
  bool _dragging = false;
  TransferCancellationToken? _activeCancellation;
  bool _cancelling = false;
  bool _incomingCancelling = false;

  /// The message shown above the input box while replying with a quote.
  ChatMessage? _quoting;

  /// One key per message row, so a tapped quote can scroll to the original.
  final Map<String, GlobalKey> _messageKeys = {};

  /// The original message briefly highlighted after jumping to it.
  String? _highlightedId;
  Timer? _highlightTimer;

  /// Only one picture viewer at a time, even after a fast double tap.
  bool _viewerOpen = false;
  Route<void>? _viewerRoute;
  bool _editorOpen = false;

  /// Unread messages captured when the page opened, anchored to the first one
  /// so messages that arrive later are not counted into the "N 条新消息" bar.
  int _unreadCount = 0;
  String? _unreadAnchorId;

  /// Messages that arrived while the user was reading older history. Shown as
  /// a WeChat-style "N 条新消息" pill; the list never jumps on its own.
  int _newBelow = 0;

  /// How many messages the newest end of the list already showed.
  int _seenCount = 0;

  ClipboardFileSource get _clipboard =>
      widget.clipboard ?? PlatformClipboardFiles.instance;
  DiscoveredDevice get _device => widget.liveDevice?.value ?? widget.device;
  bool get _isReconnecting => widget.isReconnecting?.value ?? false;

  // ---- 语音 ----
  late final VoiceRecorder _recorder =
      widget.voiceRecorder ?? PlatformVoiceRecorder();
  SpeechEngine get _speech => widget.speech ?? const PlatformSpeechEngine();

  /// Holding the mic button records a voice message; tapping it dictates
  /// text into the input box.
  _VoiceMode? _recordingMode;
  DateTime? _recordStartedAt;
  File? _recordingFile;
  Future<bool>? _recordingStart;
  Timer? _recordTicker;
  bool _cancelArmed = false;
  bool _dictating = false;
  final Set<String> _transcribingIds = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    LocalFileProbeCache.instance.invalidateAll(notify: false);
    LocalFileProbeCache.instance.addListener(_liveDeviceChanged);
    widget.liveDevice?.addListener(_liveDeviceChanged);
    widget.isReconnecting?.addListener(_liveDeviceChanged);
    widget.messages.addListener(_messagesChanged);
    widget.incomingProgress.addListener(_incomingProgressChanged);
    final initialIncoming = widget.incomingProgress.value;
    if (initialIncoming != null) {
      _incomingTransferId = initialIncoming.transferId;
      _incomingStartedAt = DateTime.now();
    }
    final initial = widget.messages.value;
    _seenCount = initial.length;
    final unread = widget.unreadCount < 0 ? 0 : widget.unreadCount;
    _unreadCount = unread > initial.length ? initial.length : unread;
    if (_unreadCount > 0) {
      _unreadAnchorId = initial[initial.length - _unreadCount].id;
    }
    // The list is reversed, so the newest message is already the initial
    // position; the jump covers a layout that finished one frame later.
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToNewest());
    if (widget.initialFilePaths.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_sendFiles(widget.initialFilePaths));
      });
    }
  }

  @override
  void didUpdateWidget(ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.liveDevice, widget.liveDevice)) {
      oldWidget.liveDevice?.removeListener(_liveDeviceChanged);
      widget.liveDevice?.addListener(_liveDeviceChanged);
    }
    if (!identical(oldWidget.isReconnecting, widget.isReconnecting)) {
      oldWidget.isReconnecting?.removeListener(_liveDeviceChanged);
      widget.isReconnecting?.addListener(_liveDeviceChanged);
    }
    if (!identical(oldWidget.messages, widget.messages)) {
      oldWidget.messages.removeListener(_messagesChanged);
      widget.messages.addListener(_messagesChanged);
    }
    if (!identical(oldWidget.incomingProgress, widget.incomingProgress)) {
      oldWidget.incomingProgress.removeListener(_incomingProgressChanged);
      widget.incomingProgress.addListener(_incomingProgressChanged);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      LocalFileProbeCache.instance.invalidateAll();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    LocalFileProbeCache.instance.removeListener(_liveDeviceChanged);
    widget.liveDevice?.removeListener(_liveDeviceChanged);
    widget.isReconnecting?.removeListener(_liveDeviceChanged);
    widget.messages.removeListener(_messagesChanged);
    widget.incomingProgress.removeListener(_incomingProgressChanged);
    _textController.dispose();
    _inputFocus.dispose();
    _scrollController.dispose();
    _highlightTimer?.cancel();
    _recordTicker?.cancel();
    if (_recordingMode != null) {
      unawaited(_recorder.cancel());
      final file = _recordingFile;
      if (file != null) unawaited(file.delete().then((_) {}, onError: (_) {}));
    }
    unawaited(VoicePlayer.instance.stop());
    super.dispose();
  }

  void _liveDeviceChanged() {
    if (mounted) setState(() {});
  }

  void _messagesChanged() {
    final messages = widget.messages.value;
    final ids = {for (final message in messages) message.id};
    _messageKeys.removeWhere((id, _) => !ids.contains(id));
    if (!mounted) return;
    // WeChat: follow new messages only while the list already sits at the
    // newest one, or when this device just sent it. Reading older history is
    // never interrupted; a "N 条新消息" pill offers the jump instead.
    final sentByMe =
        messages.isNotEmpty &&
        messages.last.isOutgoing &&
        messages.length > _seenCount;
    if (sentByMe || _isAtNewest()) {
      _seenCount = messages.length;
      setState(() => _newBelow = 0);
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToNewest());
    } else {
      final pending = messages.length - _seenCount;
      setState(() => _newBelow = pending < 0 ? 0 : pending);
    }
  }

  // ---- 点击引用跳到原消息 ----

  Future<void> _jumpToQuoted(
    List<ChatMessage> messages,
    int replyIndex,
    ChatQuote quote,
  ) async {
    final targetIndex = findQuotedMessage(messages, replyIndex, quote);
    if (targetIndex == null) {
      _showNotice('找不到原消息，可能已经被删除');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('跳转到原消息？'),
        content: Text(
          '${quote.senderName}：${quote.snippet}',
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('跳转'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final target = messages[targetIndex];
    if (!await _scrollToMessage(messages, targetIndex)) {
      _showNotice('没能定位到原消息');
      return;
    }
    if (!mounted) return;
    _highlightTimer?.cancel();
    setState(() => _highlightedId = target.id);
    _highlightTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _highlightedId = null);
    });
  }

  /// Rows have different heights and far rows are not built yet, so jump to
  /// the estimated position first, then step a screen at a time until the
  /// row exists, and finally scroll it smoothly into view.
  ///
  /// The list is reversed: builder index 0 is the newest message at the
  /// minimum offset, so a message's distance from the newest end is
  /// [messages].length - 1 - index.
  Future<bool> _scrollToMessage(List<ChatMessage> messages, int index) async {
    final id = messages[index].id;
    final builderIndex = messages.length - 1 - index;
    for (var attempt = 0; attempt < 60; attempt++) {
      final rowContext = _messageKeys[id]?.currentContext;
      if (rowContext != null && rowContext.mounted) {
        await Scrollable.ensureVisible(
          rowContext,
          alignment: 0.3,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOut,
        );
        return true;
      }
      if (!_scrollController.hasClients) return false;
      final position = _scrollController.position;
      final double next;
      if (attempt == 0) {
        next = messages.length <= 1
            ? 0
            : position.maxScrollExtent * builderIndex / (messages.length - 1);
      } else {
        int? nearestBuilt;
        for (var i = 0; i < messages.length; i++) {
          if (_messageKeys[messages[i].id]?.currentContext != null) {
            final built = messages.length - 1 - i;
            if (nearestBuilt == null ||
                (built - builderIndex).abs() <
                    (nearestBuilt - builderIndex).abs()) {
              nearestBuilt = built;
            }
          }
        }
        if (nearestBuilt == null) return false;
        final step = position.viewportDimension * 0.8;
        next = nearestBuilt < builderIndex
            ? position.pixels + step
            : position.pixels - step;
      }
      final clamped = next
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if (attempt > 0 && clamped == position.pixels) return false;
      position.jumpTo(clamped);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return false;
    }
    return false;
  }

  void _incomingProgressChanged() {
    final progress = widget.incomingProgress.value;
    if (progress == null) {
      _incomingTransferId = null;
      _incomingStartedAt = null;
      _incomingBytesPerSecond = 0;
      _incomingCancelling = false;
    } else {
      final now = DateTime.now();
      if (_incomingTransferId != progress.transferId ||
          progress.transferredBytes == 0) {
        _incomingTransferId = progress.transferId;
        _incomingStartedAt = now;
        _incomingBytesPerSecond = 0;
        _incomingCancelling = false;
      } else {
        final elapsed = now.difference(_incomingStartedAt!).inMilliseconds;
        if (elapsed > 0) {
          _incomingBytesPerSecond = progress.transferredBytes * 1000 / elapsed;
        }
      }
    }
    if (mounted) setState(() {});
  }

  /// The list is reversed, so the newest message is at the minimum offset.
  bool _isAtNewest() {
    if (!_scrollController.hasClients) return true;
    final position = _scrollController.position;
    return position.pixels <= position.minScrollExtent + 32;
  }

  void _scrollToNewest({bool animate = true}) {
    if (!_scrollController.hasClients) return;
    final target = _scrollController.position.minScrollExtent;
    if (!animate) {
      _scrollController.jumpTo(target);
      return;
    }
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  /// Opening a conversation shows the newest message, as in WeChat. The lazy
  /// list can still grow after the first frame (date bars, thumbnails), so
  /// repeat until the offset really is the newest one.
  Future<void> _jumpToNewest() async {
    var previousExtent = -1.0;
    for (var attempt = 0; attempt < 8; attempt++) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      final extent = position.maxScrollExtent;
      if (position.pixels > position.minScrollExtent) {
        position.jumpTo(position.minScrollExtent);
      }
      if (attempt > 0 && extent == previousExtent) return;
      previousExtent = extent;
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  void _tapNewMessages() {
    setState(() {
      _newBelow = 0;
      _seenCount = widget.messages.value.length;
    });
    _scrollToNewest();
  }

  Future<void> _sendText() async {
    if (isImeComposing(_textController.value)) return;
    final draft = _textController.text;
    final text = draft.trim();
    if (_busy || text.isEmpty) return;
    final quoting = _quoting;
    setState(() => _sending = true);
    try {
      await widget.onSendText(
        quoting == null ? text : composeQuotedText(quoteFor(quoting), text),
      );
      if (!mounted) return;
      if (_textController.text == draft) _textController.clear();
      if (identical(_quoting, quoting)) {
        setState(() => _quoting = null);
      }
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) {
        setState(() => _sending = false);
        // Keep typing after Enter without clicking back into the box.
        _inputFocus.requestFocus();
      }
    }
  }

  Future<void> _sendFiles([Iterable<String>? filePaths]) async {
    if (!mounted || _busy) return;
    final cancellation = TransferCancellationToken();
    setState(() {
      _sending = true;
      _activeCancellation = cancellation;
      _cancelling = false;
      _sendingFileName = null;
      _sentBytes = 0;
      _totalBytes = 0;
      _outgoingStartedAt = null;
      _outgoingBytesPerSecond = 0;
    });
    try {
      await widget.onSendFiles(filePaths, (fileName, sentBytes, totalBytes) {
        if (!mounted) return;
        final now = DateTime.now();
        setState(() {
          if (_sendingFileName != fileName || sentBytes == 0) {
            _outgoingStartedAt = now;
            _outgoingBytesPerSecond = 0;
          } else {
            final elapsed = now
                .difference(_outgoingStartedAt ?? now)
                .inMilliseconds;
            if (elapsed > 0) {
              _outgoingBytesPerSecond = sentBytes * 1000 / elapsed;
            }
          }
          _sendingFileName = fileName;
          _sentBytes = sentBytes;
          _totalBytes = totalBytes;
        });
      }, cancellation);
    } on TransferCancelledException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('文件发送已取消')));
      }
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _activeCancellation = null;
          _cancelling = false;
          _sendingFileName = null;
          _sentBytes = 0;
          _totalBytes = 0;
          _outgoingStartedAt = null;
          _outgoingBytesPerSecond = 0;
        });
      }
    }
  }

  Future<void> _captureAndSend() async {
    if (!mounted ||
        _busy ||
        _recordingStart != null ||
        _recordingMode != null ||
        _dictating) {
      return;
    }
    final peerId = _device.deviceId;
    _inputFocus.unfocus();
    setState(() => _capturing = true);
    String? capturedPath;
    try {
      final video = await showModalBottomSheet<bool>(
        context: context,
        useSafeArea: true,
        builder: (context) => SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(title: Text('拍摄后发送给 ${_device.displayName}')),
              ListTile(
                leading: const Icon(Icons.photo_camera_outlined),
                title: const Text('拍照'),
                onTap: () => Navigator.pop(context, false),
              ),
              ListTile(
                leading: const Icon(Icons.videocam_outlined),
                title: const Text('录像'),
                onTap: () => Navigator.pop(context, true),
              ),
            ],
          ),
        ),
      );
      if (video == null || !mounted || _device.deviceId != peerId) return;
      final capture = widget.captureMedia;
      capturedPath = capture == null
          ? await Navigator.of(context).push<String>(
              MaterialPageRoute(builder: (_) => ChatCameraPage(video: video)),
            )
          : await capture(context, video);
    } catch (error) {
      _showNotice('拍摄失败：${_describe(error)}');
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
    if (capturedPath == null) return;
    if (!mounted ||
        _device.deviceId != peerId ||
        ModalRoute.of(context)?.isActive == false) {
      await _deleteQuietly(File(capturedPath));
      return;
    }
    await _sendFiles([capturedPath]);
  }

  void _cancelTransfer() {
    final cancellation = _activeCancellation;
    if (cancellation == null || cancellation.isCancelled) return;
    setState(() => _cancelling = true);
    cancellation.cancel();
  }

  Future<void> _cancelIncomingTransfer() async {
    final transferId = _incomingTransferId;
    final cancel = widget.onCancelIncomingTransfer;
    if (transferId == null || cancel == null || _incomingCancelling) return;
    setState(() => _incomingCancelling = true);
    try {
      await cancel(transferId);
    } catch (error) {
      _showError(error);
      if (mounted) setState(() => _incomingCancelling = false);
    }
  }

  Future<void> _sendDroppedFiles(DropDoneDetails details) async {
    final paths = <String>[];
    for (final item in details.files) {
      if (await File(item.path).exists()) paths.add(item.path);
    }
    if (mounted) setState(() => _dragging = false);
    if (paths.isEmpty) {
      _showError('请拖入一个或多个文件，暂不支持直接发送文件夹');
      return;
    }
    await _sendFiles(paths);
  }

  void _showError(Object error) {
    if (!mounted) return;
    final details = error.toString();
    final windowsFirewallHint =
        _device.platform == 'windows' && details.contains('无法连接接收设备')
        ? '\n请在电脑端重新运行安装目录中的 enable_lan_access.cmd，并允许 Windows 用户账户控制。'
        : '';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('发送失败：$details$windowsFirewallHint')),
    );
  }

  Future<void> _openConversationMenu() async {
    final action = await showModalBottomSheet<_ConversationAction>(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
                child: Text(
                  '会话设置',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              ListTile(
                leading: const Icon(Icons.delete_sweep_outlined),
                title: const Text('清空消息与缓存'),
                subtitle: const Text('删除本会话的聊天记录'),
                onTap: () => Navigator.pop(context, _ConversationAction.clear),
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_forever_outlined,
                  color: Theme.of(context).colorScheme.error,
                ),
                title: const Text('移除设备'),
                subtitle: const Text('忘记此设备，需要重新发现或扫码配对'),
                onTap: () => Navigator.pop(context, _ConversationAction.remove),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _ConversationAction.clear:
        await _confirmClearConversation();
      case _ConversationAction.remove:
        await _confirmRemoveDevice();
    }
  }

  Future<void> _confirmClearConversation() async {
    var deleteCache = true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('清空消息'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('将删除本会话的全部聊天记录。已保存到系统下载或自定义文件夹的文件不会删除。'),
              const SizedBox(height: 10),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: deleteCache,
                title: const Text('同时删除应用缓存文件'),
                onChanged: (value) =>
                    setDialogState(() => deleteCache = value ?? true),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('清空消息'),
            ),
          ],
        ),
      ),
    );
    if (confirmed == true) await widget.onClearConversation(deleteCache);
  }

  Future<void> _confirmRemoveDevice() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除设备？'),
        content: Text(
          '将移除“${_device.displayName}”并清空本会话。已保存的接收文件不会删除。以后可通过重新发现或扫码再次添加。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('移除设备'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.onRemoveDevice();
    if (mounted) Navigator.of(context).pop();
  }

  void _showNotice(String text, {ScaffoldMessengerState? messenger}) {
    final target =
        messenger ?? (mounted ? ScaffoldMessenger.of(context) : null);
    target?.showSnackBar(SnackBar(content: Text(text)));
  }

  static String _describe(Object error) => switch (error) {
    FileSystemException(:final message) => message,
    TransferException(:final message) => message,
    // Plugins often put the readable text in details (e.g. record on
    // Windows: code "Record", message null, details "指定的对象或值不存在。").
    PlatformException(:final message, :final details) =>
      message ?? details?.toString() ?? '$error',
    _ => '$error',
  };

  // ---- 长按菜单 ----

  List<ChatMessageAction> _actionsFor(
    ChatMessage message, {
    bool inTextMenu = false,
  }) {
    final isText = message.kind == ChatMessageKind.text;
    final filePath = message.filePath;
    final localFile =
        filePath != null && LocalFileProbeCache.instance.checkExists(filePath);
    final isVoice =
        !isText && isVoiceFileName(message.fileName ?? filePath ?? '');
    return [
      // The text selection menu already has its own 复制.
      if (isText && !inTextMenu)
        ChatMessageAction(
          '复制',
          () => unawaited(_copyMessage(message)),
          icon: Icons.copy_rounded,
        ),
      if (!isText &&
          _clipboard.canCopyFiles &&
          (localFile || (Platform.isAndroid && message.contentUri != null)))
        ChatMessageAction(
          '复制',
          () => unawaited(_copyMessage(message)),
          icon: Icons.copy_rounded,
        ),
      if (widget.onForward != null)
        ChatMessageAction(
          '转发',
          () => unawaited(_forwardMessage(message)),
          icon: Icons.shortcut_rounded,
        ),
      ChatMessageAction(
        '引用',
        () => _startQuote(message),
        icon: Icons.format_quote_rounded,
      ),
      if (!isText &&
          !isVoice &&
          isImageFileName(message.fileName ?? filePath ?? '') &&
          canViewPicture(message))
        ChatMessageAction(
          '编辑',
          () => unawaited(_openPicture(message, edit: true)),
          icon: Icons.edit_outlined,
        ),
      if (!isText && localFile && Platform.isWindows)
        ChatMessageAction(
          '在文件夹中显示',
          () => unawaited(_revealInFolder(filePath)),
          icon: Icons.folder_open_outlined,
        ),
      if (!isText && !Platform.isWindows && message.displayLocation != null)
        ChatMessageAction(
          '保存位置',
          () => _showNotice('保存位置：${message.displayLocation}'),
          icon: Icons.info_outline_rounded,
        ),
      if (isVoice && widget.onTranscribed != null && message.transcript == null)
        ChatMessageAction(
          '转文字',
          () => unawaited(_transcribeMessage(message)),
          icon: Icons.subtitles_outlined,
        ),
      if (isVoice && widget.onTranscribed != null && message.transcript != null)
        ChatMessageAction(
          '隐藏文字',
          () => unawaited(widget.onTranscribed!(message, null)),
          icon: Icons.subtitles_off_outlined,
        ),
      if (widget.onDeleteMessage != null)
        ChatMessageAction(
          '删除',
          () => unawaited(_deleteMessage(message)),
          icon: Icons.delete_outline_rounded,
        ),
    ];
  }

  // ---- 语音消息与语音输入 ----

  Future<bool> _startRecording(_VoiceMode mode) async {
    if (_recordingMode != null || _dictating) return false;
    if (!await _recorder.ensurePermission()) {
      _showNotice(
        Platform.isWindows
            ? '无法使用麦克风：请在 Windows 设置 → 隐私和安全性 → 麦克风 中允许桌面应用访问麦克风'
            : '没有麦克风权限，请在手机设置里允许猛人快传使用麦克风',
      );
      return false;
    }
    if (!mounted) return false;
    await VoicePlayer.instance.stop();
    final startedAt = DateTime.now();
    final file = await VoiceStore.instance.newRecordingFile(startedAt);
    try {
      await _recorder.start(file.path);
    } catch (error) {
      _showNotice('无法开始录音：${_describe(error)}');
      return false;
    }
    if (!mounted) {
      await _recorder.cancel();
      return false;
    }
    if (Platform.isAndroid) unawaited(HapticFeedback.mediumImpact());
    setState(() {
      _recordingMode = mode;
      _recordStartedAt = startedAt;
      _recordingFile = file;
      _cancelArmed = false;
    });
    _recordTicker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!mounted) return;
      final elapsed = DateTime.now().difference(startedAt);
      if (elapsed.inSeconds >= maximumVoiceSeconds) {
        // WeChat-style limit: a voice message is sent at 60 s.
        unawaited(
          _recordingMode == _VoiceMode.message
              ? _finishVoiceMessage(send: true)
              : _finishDictation(),
        );
      } else {
        setState(() {});
      }
    });
    return true;
  }

  /// Stops the recorder; returns the recorded file and its length.
  Future<({File file, Duration length, DateTime startedAt})?>
  _stopRecording() async {
    final starting = _recordingStart;
    if (starting != null && !await starting) return null;
    final file = _recordingFile;
    final startedAt = _recordStartedAt;
    _recordTicker?.cancel();
    _recordTicker = null;
    if (file == null || startedAt == null) return null;
    String? recorded;
    try {
      recorded = await _recorder.stop();
    } catch (_) {}
    final length = DateTime.now().difference(startedAt);
    if (mounted) {
      setState(() {
        _recordingMode = null;
        _recordingFile = null;
        _recordStartedAt = null;
        _cancelArmed = false;
      });
    }
    return (
      file: File(recorded ?? file.path),
      length: length,
      startedAt: startedAt,
    );
  }

  Future<void> _finishVoiceMessage({required bool send}) async {
    if (_recordingMode != _VoiceMode.message && _recordingStart == null) {
      return;
    }
    final recorded = await _stopRecording();
    _recordingStart = null;
    if (recorded == null) return;
    if (!send || recorded.length < const Duration(seconds: 1)) {
      await _deleteQuietly(recorded.file);
      if (send) _showNotice('说话时间太短');
      return;
    }
    final seconds = (recorded.length.inMilliseconds / 1000).round().clamp(
      1,
      maximumVoiceSeconds,
    );
    final File voice;
    try {
      voice = await VoiceStore.instance.finishRecording(
        recorded.file,
        recorded.startedAt,
        seconds,
      );
    } catch (error) {
      _showNotice('录音保存失败：${_describe(error)}');
      return;
    }
    // Laptop/USB-camera microphones record far below normal speech level.
    await _normalizeQuietly(voice);
    if (mounted) await _sendFiles([voice.path]);
  }

  Future<void> _toggleDictation() async {
    if (_recordingMode == _VoiceMode.dictation) {
      await _finishDictation();
      return;
    }
    if (_recordingMode != null || _dictating || _busy) return;
    if (!await ensureSpeechModel(context, _speech) || !mounted) return;
    final start = _startRecording(_VoiceMode.dictation);
    _recordingStart = start;
    await start;
    _recordingStart = null;
  }

  Future<void> _finishDictation() async {
    if (_recordingMode != _VoiceMode.dictation) return;
    final recorded = await _stopRecording();
    if (recorded == null) return;
    if (recorded.length < const Duration(milliseconds: 600)) {
      await _deleteQuietly(recorded.file);
      return;
    }
    setState(() => _dictating = true);
    try {
      await _normalizeQuietly(recorded.file);
      final text = await _speech.transcribe(recorded.file.path);
      if (!mounted) return;
      if (text.isEmpty) {
        _showNotice('没有识别出文字，请靠近麦克风再说一次');
        return;
      }
      final value = _textController.value;
      final selection = value.selection;
      final start = selection.isValid ? selection.start : value.text.length;
      final end = selection.isValid ? selection.end : value.text.length;
      final updated = value.text.replaceRange(start, end, text);
      _textController.value = TextEditingValue(
        text: updated,
        selection: TextSelection.collapsed(offset: start + text.length),
      );
      _inputFocus.requestFocus();
    } catch (error) {
      _showNotice('语音输入失败：${_describe(error)}');
    } finally {
      // Dictation audio is only needed for recognition.
      await _deleteQuietly(recorded.file);
      if (mounted) setState(() => _dictating = false);
    }
  }

  /// A failed volume adjustment must never stop the message itself.
  static Future<void> _normalizeQuietly(File file) async {
    try {
      await normalizeVoiceFile(file);
    } catch (_) {}
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Opens [message] with the conversation's other pictures to browse.
  /// Windows: the separate 图片查看 window (one window, reused — like WeChat
  /// for PC). Android: the in-app viewer, closed by tapping the picture.
  /// [edit] goes straight to the editor. A missing file falls back to the
  /// usual notice.
  Future<void> _openPicture(ChatMessage message, {bool edit = false}) async {
    final pictures = [
      for (final item in widget.messages.value)
        if (item.kind == ChatMessageKind.file &&
            isImageFileName(item.fileName ?? item.filePath ?? '') &&
            canViewPicture(item))
          item,
    ];
    final index = pictures.indexWhere((item) => item.id == message.id);
    if (index < 0) {
      await _openMessageFile(context, message);
      return;
    }
    if (DesktopImageViewerHost.isAvailable &&
        await _showInViewerWindow(pictures, index, edit)) {
      return;
    }
    if (!mounted) return;
    if (edit) {
      await _editPicture(message);
      return;
    }
    if (_viewerOpen) return;
    _viewerOpen = true;
    final route = PageRouteBuilder<void>(
      pageBuilder: (context, _, _) => ChatImageViewer(
        images: pictures,
        initialIndex: index,
        closeOnTap: Platform.isAndroid,
        onOpenExternal: (item) => _openMessageFile(context, item),
        onReveal: Platform.isWindows
            ? (item) => _revealInFolder(item.filePath!)
            : null,
        onEdit: _editPicture,
      ),
      transitionsBuilder: (_, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
      transitionDuration: const Duration(milliseconds: 150),
      reverseTransitionDuration: const Duration(milliseconds: 120),
    );
    _viewerRoute = route;
    try {
      await Navigator.of(context).push<void>(route);
    } finally {
      _viewerOpen = false;
      _viewerRoute = null;
    }
  }

  /// Hands the pictures to the 图片查看 window; false when it could not be
  /// started (then the in-app viewer is used).
  Future<bool> _showInViewerWindow(
    List<ChatMessage> pictures,
    int index,
    bool edit,
  ) async {
    try {
      await DesktopImageViewerHost.instance.show(
        ViewerShowCommand(
          images: [
            for (final item in pictures)
              ViewerImage(
                id: item.id,
                path: item.filePath!,
                name: item.fileName ?? path.basename(item.filePath!),
                sentAt: item.sentAt,
              ),
          ],
          index: index,
          peerId: _device.deviceId,
          peerName: _device.displayName,
          edit: edit,
        ),
      );
      return true;
    } catch (error, stackTrace) {
      await DiagnosticLogService.instance.log(
        'image_viewer_window_failed',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// Picture editor (mirror, crop, draw, text, mosaic). The original is
  /// never changed: 发送 sends the edited copy in this conversation, 复制
  /// puts it on the clipboard, 保存 keeps a copy (phone: 下载/猛人快传).
  Future<void> _editPicture(ChatMessage message) async {
    if (_editorOpen) return;
    final stem = path.basenameWithoutExtension(
      message.fileName ?? message.filePath ?? '图片',
    );
    final editedName = '${stem}_编辑.png';
    Future<File> writeEdited(List<int> png) async {
      final file = await OutgoingCache.instance.createFile(editedName);
      await file.writeAsBytes(png, flush: true);
      return file;
    }

    String? sendPath;
    _editorOpen = true;
    try {
      await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => ImageEditorPage(
            loadPicture: () => loadPictureBytes(message),
            onSend: (png) async {
              sendPath = (await writeEdited(png)).path;
              return null;
            },
            onCopy: _clipboard.canCopyFiles
                ? (png) async {
                    final file = await writeEdited(png);
                    await _clipboard.copyFiles([file.path]);
                    return Platform.isAndroid
                        ? '编辑后的图片已复制，可以到微信里粘贴'
                        : '编辑后的图片已复制';
                  }
                : null,
            onSave: (png) async {
              final file = await writeEdited(png);
              if (Platform.isAndroid) {
                final location = await ReceivedFileService()
                    .saveCopyToDownloads(file, fileName: editedName);
                return '已保存到 $location';
              }
              final target = await FilePicker.platform.saveFile(
                dialogTitle: '保存编辑后的图片',
                fileName: editedName,
                lockParentWindow: true,
              );
              if (target == null) return null;
              await file.copy(target);
              return '已保存到 $target';
            },
          ),
        ),
      );
    } finally {
      _editorOpen = false;
    }
    final toSend = sendPath;
    if (toSend == null || !mounted) return;
    // Back to the conversation (close the viewer too), then send.
    final viewer = _viewerRoute;
    if (viewer != null && viewer.isActive) {
      Navigator.of(context).removeRoute(viewer);
    }
    await _sendFiles([toSend]);
  }

  Future<void> _toggleVoicePlayback(ChatMessage message) async {
    final filePath = message.filePath;
    if (filePath == null ||
        !await LocalFileProbeCache.instance.verifyExists(filePath)) {
      _showNotice('语音已过期或被删除');
      return;
    }
    try {
      await VoicePlayer.instance.toggle(message.id, filePath);
    } catch (error) {
      _showNotice('无法播放：${_describe(error)}');
    }
  }

  Future<void> _transcribeMessage(ChatMessage message) async {
    final save = widget.onTranscribed;
    final filePath = message.filePath;
    if (save == null || _transcribingIds.contains(message.id)) return;
    if (filePath == null ||
        !await LocalFileProbeCache.instance.verifyExists(filePath)) {
      _showNotice('语音已过期或被删除，无法转文字');
      return;
    }
    if (!mounted) return;
    if (!await ensureSpeechModel(context, _speech) || !mounted) return;
    setState(() => _transcribingIds.add(message.id));
    try {
      final text = await _speech.transcribe(filePath);
      await save(message, text.isEmpty ? '（没有识别出文字）' : text);
    } catch (error) {
      _showNotice('转文字失败：${_describe(error)}');
    } finally {
      if (mounted) setState(() => _transcribingIds.remove(message.id));
    }
  }

  void _startQuote(ChatMessage message) {
    setState(() => _quoting = message);
    _inputFocus.requestFocus();
  }

  Future<void> _copyMessage(ChatMessage message) async {
    try {
      if (message.kind == ChatMessageKind.text) {
        await Clipboard.setData(
          ClipboardData(text: parseQuotedText(message.text ?? '').reply),
        );
        _showNotice('已复制');
        return;
      }
      final filePath = message.filePath;
      final localFile =
          filePath != null &&
          await LocalFileProbeCache.instance.verifyExists(filePath);
      // Android files saved through 系统下载 only have a content URI.
      final source = localFile
          ? filePath
          : Platform.isAndroid
          ? message.contentUri
          : null;
      if (source == null) {
        throw const FileSystemException('文件已被移动或删除');
      }
      await _clipboard.copyFiles([source]);
      final picture = isImageFileName(message.fileName ?? filePath ?? '');
      _showNotice(
        Platform.isAndroid
            ? (picture ? '图片已复制，可以到微信等应用里长按输入框粘贴' : '文件已复制，可以到支持粘贴文件的应用里粘贴')
            : picture
            ? '图片已复制，可以粘贴到微信、QQ、画图或文件夹里'
            : '文件已复制，可以粘贴到文件夹或微信里',
      );
    } catch (error) {
      _showNotice('复制失败：${_describe(error)}');
    }
  }

  Future<void> _revealInFolder(String filePath) async {
    try {
      await Process.start('explorer.exe', ['/select,', filePath]);
    } catch (error) {
      _showNotice('无法打开文件夹：${_describe(error)}');
    }
  }

  Future<void> _deleteMessage(ChatMessage message) async {
    final delete = widget.onDeleteMessage;
    if (delete == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除这条消息？'),
        content: Text(
          message.kind == ChatMessageKind.file
              ? '只删除本机的聊天记录，已经保存的文件不会删除，对方那边也不受影响。'
              : '只删除本机的聊天记录，对方那边不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (_quoting?.id == message.id) setState(() => _quoting = null);
    try {
      await delete(message);
    } catch (error) {
      _showNotice('删除失败：${_describe(error)}');
    }
  }

  Future<void> _forwardMessage(ChatMessage message) async {
    final forward = widget.onForward;
    if (forward == null) return;
    final candidates = (widget.forwardTargets?.call() ?? const [])
        .where((device) => device.deviceId != _device.deviceId)
        .toList();
    if (candidates.isEmpty) {
      _showNotice('附近没有其他设备，请先在另一台设备上打开猛人快传');
      return;
    }
    final target = await showDialog<DiscoveredDevice>(
      context: context,
      builder: (_) => _ForwardDialog(
        devices: candidates,
        preview: quoteSnippetFor(message),
      ),
    );
    if (target == null || !mounted) return;
    // Forwarding a file switches to the target conversation; keep a handle
    // to show the result there.
    final messenger = ScaffoldMessenger.of(context);
    try {
      final note = await forward(message, target);
      if (note != null) _showNotice(note, messenger: messenger);
    } on TransferCancelledException {
      _showNotice('已取消转发', messenger: messenger);
    } catch (error) {
      _showNotice('转发失败：${_describe(error)}', messenger: messenger);
    }
  }

  // ---- 粘贴图片和文件 ----

  Future<void> _pasteAttachments() async {
    if (_busy) {
      _showNotice('正在发送，请稍候再粘贴');
      return;
    }
    ClipboardAttachments attachments;
    try {
      attachments = await _clipboard.read();
    } catch (error) {
      _showNotice('读取剪贴板失败：${_describe(error)}');
      return;
    }
    if (!mounted) return;
    if (attachments.paths.isEmpty) {
      _showNotice(
        attachments.skippedFolders > 0
            ? '暂不支持发送文件夹，请复制文件夹里的文件'
            : '剪贴板里没有可以发送的图片或文件',
      );
      return;
    }
    await _confirmAndSend(
      attachments.paths,
      skippedFolders: attachments.skippedFolders,
    );
  }

  Future<void> _confirmAndSend(
    List<String> paths, {
    int skippedFolders = 0,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => _PasteConfirmDialog(
        device: _device,
        paths: paths,
        skippedFolders: skippedFolders,
      ),
    );
    if (confirmed == true && mounted) {
      await _sendFiles(paths);
      return;
    }
    // A pasted screenshot that was not sent is not kept.
    for (final filePath in paths) {
      if (!OutgoingCache.instance.contains(filePath)) continue;
      try {
        await File(filePath).delete();
      } catch (_) {}
    }
  }

  /// Ctrl+V on Windows: copied files (or a bitmap without text) are offered
  /// for sending; anything else is pasted into the box as usual.
  Future<void> _handlePasteShortcut() async {
    final peek = await _clipboard.peek();
    if (!mounted) return;
    if (peek.files || (peek.image && !peek.text)) {
      await _pasteAttachments();
      return;
    }
    final focusContext = _inputFocus.context;
    if (focusContext != null && focusContext.mounted) {
      Actions.maybeInvoke(
        focusContext,
        const PasteTextIntent(SelectionChangedCause.keyboard),
      );
    }
  }

  /// Android keyboards (Gboard's clipboard panel, stickers) insert pictures
  /// as content instead of text.
  Future<void> _insertKeyboardContent(KeyboardInsertedContent content) async {
    final data = content.data;
    if (data == null || data.isEmpty) {
      _showNotice('输入法没有提供图片内容，请换用长按输入框粘贴');
      return;
    }
    final extension = switch (content.mimeType) {
      'image/gif' => '.gif',
      'image/webp' => '.webp',
      'image/jpeg' || 'image/jpg' => '.jpg',
      _ => '.png',
    };
    try {
      final file = await OutgoingCache.instance.createFile(
        pastedImageName().replaceFirst(RegExp(r'\.png$'), extension),
      );
      await file.writeAsBytes(data, flush: true);
      if (!mounted) {
        await file.delete();
        return;
      }
      await _confirmAndSend([file.path]);
    } catch (error) {
      _showNotice('无法读取输入法的图片：${_describe(error)}');
    }
  }

  Widget _buildSendButton({ButtonStyle? style}) {
    return IconButton.filled(
      tooltip: '发送',
      style: style,
      onPressed: _busy ? null : _sendText,
      icon: _sending && _sendingFileName == null
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.send),
    );
  }

  Widget _buildMobileComposerAction(ButtonStyle? buttonStyle) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _textController,
      builder: (context, value, _) {
        if (value.text.trim().isNotEmpty) {
          return _buildSendButton(style: buttonStyle);
        }
        final colors = Theme.of(context).colorScheme;
        return MenuAnchor(
          style: MenuStyle(
            alignment: AlignmentDirectional.bottomEnd,
            backgroundColor: WidgetStatePropertyAll(colors.surface),
            elevation: const WidgetStatePropertyAll(0),
            side: WidgetStatePropertyAll(
              BorderSide(color: colors.outlineVariant),
            ),
            shape: const WidgetStatePropertyAll(
              RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(16)),
              ),
            ),
          ),
          alignmentOffset: const Offset(0, 4),
          menuChildren: [
            MenuItemButton(
              leadingIcon: const Icon(Icons.attach_file),
              onPressed: () => _sendFiles(),
              child: const Text('发送附件'),
            ),
            MenuItemButton(
              leadingIcon: const Icon(Icons.photo_camera_outlined),
              onPressed: _recordingMode != null || _dictating
                  ? null
                  : _captureAndSend,
              child: const Text('拍摄'),
            ),
          ],
          builder: (context, controller, _) {
            return IconButton.filledTonal(
              tooltip: '添加',
              style: buttonStyle,
              onPressed: _busy
                  ? null
                  : () => controller.isOpen
                        ? controller.close()
                        : controller.open(),
              icon: const Icon(Icons.add),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isAndroid = Theme.of(context).platform == TargetPlatform.android;
    final mobileButtonStyle = isAndroid
        ? IconButton.styleFrom(
            fixedSize: const Size.square(_composerButtonSize),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          )
        : null;
    final progress = _totalBytes <= 0
        ? 0.0
        : (_sentBytes / _totalBytes).clamp(0.0, 1.0);
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 4,
        title: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(
                _device.isRemote
                    ? Icons.cloud_outlined
                    : _device.platform == 'android'
                    ? Icons.smartphone_rounded
                    : Icons.laptop_windows_rounded,
                size: 20,
                color: Theme.of(context).colorScheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _device.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  Text(
                    _device.isRemote
                        ? '公网 VPS 中转 · 单文件 ≤ 200 MiB · 可随时停止'
                        : _device.isOffline
                        ? (_isReconnecting
                              ? '正在连接 · 现在即可直接发送'
                              : '随时可发 · 对方上线后自动送达')
                        : _device.routeLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '会话设置',
            onPressed: _busy ? null : _openConversationMenu,
            icon: const Icon(Icons.more_vert),
          ),
        ],
      ),
      body: DropTarget(
        onDragEntered: _busy ? null : (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: _busy ? null : _sendDroppedFiles,
        child: Stack(
          children: [
            SafeArea(
              child: Column(
                children: [
                  if (_sendingFileName != null)
                    _TransferProgress(
                      direction: _TransferDirection.sending,
                      fileName: _sendingFileName!,
                      progress: progress,
                      transferredBytes: _sentBytes,
                      totalBytes: _totalBytes,
                      bytesPerSecond: _outgoingBytesPerSecond,
                      onCancel: _cancelTransfer,
                      isCancelling: _cancelling,
                    ),
                  ValueListenableBuilder<TransferProgressUpdate?>(
                    valueListenable: widget.incomingProgress,
                    builder: (context, incoming, _) {
                      if (incoming == null) return const SizedBox.shrink();
                      final incomingProgress = incoming.totalBytes <= 0
                          ? 0.0
                          : (incoming.transferredBytes / incoming.totalBytes)
                                .clamp(0.0, 1.0);
                      return _TransferProgress(
                        direction: _TransferDirection.receiving,
                        fileName: incoming.fileName,
                        progress: incomingProgress,
                        transferredBytes: incoming.transferredBytes,
                        totalBytes: incoming.totalBytes,
                        bytesPerSecond: _incomingBytesPerSecond,
                        onCancel:
                            widget.onCancelIncomingTransfer == null ||
                                !_device.isRemote
                            ? null
                            : () => unawaited(_cancelIncomingTransfer()),
                        isCancelling: _incomingCancelling,
                      );
                    },
                  ),
                  Expanded(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: ValueListenableBuilder<List<ChatMessage>>(
                            valueListenable: widget.messages,
                            builder: (context, messages, _) {
                              if (messages.isEmpty) {
                                final theme = Theme.of(context);
                                return Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(32),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 72,
                                          height: 72,
                                          decoration: BoxDecoration(
                                            color: theme
                                                .colorScheme
                                                .primaryContainer
                                                .withValues(alpha: 0.6),
                                            shape: BoxShape.circle,
                                          ),
                                          child: Icon(
                                            Icons.forum_outlined,
                                            size: 32,
                                            color: theme.colorScheme.primary,
                                          ),
                                        ),
                                        const SizedBox(height: 16),
                                        Text(
                                          '还没有消息',
                                          style: theme.textTheme.titleSmall
                                              ?.copyWith(
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          !isAndroid && Platform.isWindows
                                              ? '可以发送文字、链接、图片、视频或文件\n也可以把文件直接拖到这里'
                                              : '可以发送文字、链接、图片、视频或文件',
                                          textAlign: TextAlign.center,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: theme
                                                    .colorScheme
                                                    .onSurfaceVariant,
                                                height: 1.6,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              }
                              // Reversed like WeChat: offset 0 is the newest message, so
                              // opening the chat always shows the latest one and new
                              // messages never move the reader's position.
                              return ListView.builder(
                                controller: _scrollController,
                                reverse: true,
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  16,
                                  16,
                                  10,
                                ),
                                itemCount: messages.length,
                                itemBuilder: (context, position) {
                                  final index = messages.length - 1 - position;
                                  final message = messages[index];
                                  final quote =
                                      message.kind == ChatMessageKind.text
                                      ? parseQuotedText(message.text ?? '')
                                            .quote
                                      : null;
                                  final bubble = _MessageBubble(
                                    message: message,
                                    highlighted: message.id == _highlightedId,
                                    transcribing: _transcribingIds.contains(
                                      message.id,
                                    ),
                                    onPlayVoice: () => unawaited(
                                      _toggleVoicePlayback(message),
                                    ),
                                    onOpenPicture: () =>
                                        unawaited(_openPicture(message)),
                                    onTapQuote: quote == null
                                        ? null
                                        : () => unawaited(
                                            _jumpToQuoted(
                                              messages,
                                              index,
                                              quote,
                                            ),
                                          ),
                                    actions: _actionsFor(message),
                                    textMenuActions: _actionsFor(
                                      message,
                                      inTextMenu: true,
                                    ),
                                    onDiscard:
                                        message.deliveryState == null ||
                                            widget.onDiscardUndelivered == null
                                        ? null
                                        : () => widget.onDiscardUndelivered!(
                                            message.id,
                                          ),
                                  );
                                  // WeChat-style: one date bar above the first
                                  // message of each day.
                                  final newDay = startsNewDay(
                                    index == 0
                                        ? null
                                        : messages[index - 1].sentAt,
                                    message.sentAt,
                                  );
                                  final row = newDay
                                      ? Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            _DaySeparator(
                                              label: chatDayLabel(
                                                message.sentAt,
                                              ),
                                            ),
                                            bubble,
                                          ],
                                        )
                                      : bubble;
                                  return KeyedSubtree(
                                    key: _messageKeys.putIfAbsent(
                                      message.id,
                                      () => GlobalKey(),
                                    ),
                                    child: message.id == _unreadAnchorId
                                        ? Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              _UnreadBar(count: _unreadCount),
                                              row,
                                            ],
                                          )
                                        : row,
                                  );
                                },
                              );
                            },
                          ),
                        ),
                        if (_newBelow > 0)
                          Positioned(
                            right: 16,
                            bottom: 12,
                            child: _NewMessagesPill(
                              count: _newBelow,
                              onTap: _tapNewMessages,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  if (_recordingMode != null || _dictating)
                    _RecordingBar(
                      mode: _recordingMode,
                      elapsed: _recordStartedAt == null
                          ? Duration.zero
                          : DateTime.now().difference(_recordStartedAt!),
                      cancelArmed: _cancelArmed,
                      recognizing: _dictating,
                    ),
                  if (_quoting != null)
                    _QuoteBar(
                      quote: quoteFor(_quoting!),
                      onClose: () => setState(() => _quoting = null),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                    child: Row(
                      crossAxisAlignment: isAndroid
                          ? CrossAxisAlignment.center
                          : CrossAxisAlignment.end,
                      children: [
                        if (!isAndroid) ...[
                          IconButton.filledTonal(
                            tooltip: '发送图片、视频或文件',
                            onPressed: _busy ? null : () => _sendFiles(),
                            icon: const Icon(Icons.attach_file),
                          ),
                          const SizedBox(width: 4),
                        ],
                        _MicButton(
                          key: const Key('mic_button'),
                          enabled: !_busy && !_dictating,
                          recording: _recordingMode != null,
                          onTap: () => unawaited(_toggleDictation()),
                          onHoldStart: () {
                            if (_recordingMode != null || _busy) return;
                            final start = _startRecording(_VoiceMode.message);
                            _recordingStart = start;
                          },
                          onHoldMove: (dy) {
                            final armed = dy < -60;
                            if (armed != _cancelArmed &&
                                _recordingMode == _VoiceMode.message) {
                              setState(() => _cancelArmed = armed);
                            }
                          },
                          onHoldEnd: () => unawaited(
                            _finishVoiceMessage(send: !_cancelArmed),
                          ),
                        ),
                        if (isAndroid) const SizedBox(width: 6),
                        Expanded(
                          child: Shortcuts(
                            shortcuts: {
                              const SingleActivator(LogicalKeyboardKey.enter):
                                  const _SendMessageIntent(),
                              if (Platform.isWindows)
                                const SingleActivator(
                                  LogicalKeyboardKey.keyV,
                                  control: true,
                                ): const _PasteIntent(),
                            },
                            child: Actions(
                              actions: {
                                _SendMessageIntent: _SendMessageAction(
                                  isComposing: () =>
                                      isImeComposing(_textController.value),
                                  onSend: () => unawaited(_sendText()),
                                ),
                                _PasteIntent: CallbackAction<_PasteIntent>(
                                  onInvoke: (_) {
                                    unawaited(_handlePasteShortcut());
                                    return null;
                                  },
                                ),
                              },
                              child: TextField(
                                controller: _textController,
                                // Stays enabled while sending: disabling it
                                // dropped the keyboard focus after every
                                // Enter. _sendText ignores Enter while busy.
                                focusNode: _inputFocus,
                                autofocus: !Platform.isAndroid,
                                minLines: 1,
                                maxLines: 5,
                                maxLength: 16000,
                                buildCounter: (
                                  _, {
                                  required currentLength,
                                  required isFocused,
                                  maxLength,
                                }) => null,
                                textInputAction: Platform.isAndroid
                                    ? TextInputAction.send
                                    : TextInputAction.newline,
                                onSubmitted: Platform.isAndroid
                                    ? (_) => _sendText()
                                    : null,
                                contextMenuBuilder: (context, state) =>
                                    _InputContextMenu(
                                      editableTextState: state,
                                      clipboard: _clipboard,
                                      onPasteAttachments: () {
                                        state.hideToolbar();
                                        unawaited(_pasteAttachments());
                                      },
                                    ),
                                contentInsertionConfiguration:
                                    Platform.isAndroid
                                    ? ContentInsertionConfiguration(
                                        onContentInserted: (content) =>
                                            unawaited(
                                              _insertKeyboardContent(content),
                                            ),
                                      )
                                    : null,
                                decoration: InputDecoration(
                                  hintText: isAndroid
                                      ? '输入消息'
                                      : '输入文字，Enter 发送，Ctrl+V 可粘贴图片',
                                  hintMaxLines: isAndroid ? 1 : null,
                                  isDense: true,
                                  constraints: isAndroid
                                      ? const BoxConstraints(
                                          minHeight: _composerButtonSize,
                                        )
                                      : null,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(22),
                                    borderSide: BorderSide.none,
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(22),
                                    borderSide: BorderSide.none,
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(22),
                                    borderSide: BorderSide(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .primary,
                                      width: 1.5,
                                    ),
                                  ),
                                  contentPadding: EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: isAndroid ? 8 : 11,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        if (isAndroid)
                          _buildMobileComposerAction(mobileButtonStyle)
                        else
                          _buildSendButton(),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (_dragging)
              Positioned.fill(
                child: IgnorePointer(
                  child: ColoredBox(
                    color: Theme.of(context).colorScheme.primaryContainer
                        .withValues(alpha: 0.92),
                    child: const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.file_download_outlined, size: 72),
                          SizedBox(height: 12),
                          Text('松开鼠标发送文件'),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

bool isImeComposing(TextEditingValue value) =>
    value.isComposingRangeValid && !value.composing.isCollapsed;

class _SendMessageIntent extends Intent {
  const _SendMessageIntent();
}

class _SendMessageAction extends Action<_SendMessageIntent> {
  _SendMessageAction({required this.isComposing, required this.onSend});

  final bool Function() isComposing;
  final VoidCallback onSend;

  @override
  bool isEnabled(_SendMessageIntent intent) => !isComposing();

  @override
  Object? invoke(_SendMessageIntent intent) {
    onSend();
    return null;
  }
}

class _PasteIntent extends Intent {
  const _PasteIntent();
}

enum _ConversationAction { clear, remove }

enum _TransferDirection { sending, receiving }
