part of 'chat_page.dart';

class _TransferProgress extends StatelessWidget {
  const _TransferProgress({
    required this.direction,
    required this.fileName,
    required this.progress,
    required this.transferredBytes,
    required this.totalBytes,
    required this.bytesPerSecond,
    this.onCancel,
    this.isCancelling = false,
  });

  final _TransferDirection direction;
  final String fileName;
  final double progress;
  final int transferredBytes;
  final int totalBytes;
  final double bytesPerSecond;
  final VoidCallback? onCancel;
  final bool isCancelling;

  @override
  Widget build(BuildContext context) {
    final percent = (progress * 100).toStringAsFixed(0);
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    direction == _TransferDirection.sending
                        ? (progress == 0
                              ? '等待对方确认：$fileName'
                              : '正在发送：$fileName')
                        : (progress >= 1
                              ? '正在保存到系统文件夹：$fileName'
                              : progress == 0
                              ? '准备接收：$fileName'
                              : '正在接收：$fileName'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text('$percent%'),
                if (onCancel != null) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: isCancelling
                        ? '正在停止'
                        : direction == _TransferDirection.sending
                        ? '停止发送'
                        : '停止接收',
                    onPressed: isCancelling ? null : onCancel,
                    icon: isCancelling
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.stop_circle_outlined),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 7),
            LinearProgressIndicator(value: progress),
            const SizedBox(height: 4),
            Text(
              '${_formatBytes(transferredBytes)} / ${_formatBytes(totalBytes)}'
              '  ·  ${_formatSpeed(bytesPerSecond)}',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    this.actions = const [],
    this.textMenuActions = const [],
    this.onDiscard,
    this.onTapQuote,
    this.highlighted = false,
    this.onPlayVoice,
    this.onOpenPicture,
    this.transcribing = false,
  });

  final ChatMessage message;

  /// Long-press / right-click menu of the bubble.
  final List<ChatMessageAction> actions;

  /// Added to the text selection menu (it brings its own 复制).
  final List<ChatMessageAction> textMenuActions;

  /// Cancels a queued item or deletes a failed one.
  final VoidCallback? onDiscard;

  /// Tap on the grey quote: asks, then scrolls to the original message.
  final VoidCallback? onTapQuote;

  /// Briefly true for the original message after jumping to it.
  final bool highlighted;

  /// Tap on a voice message.
  final VoidCallback? onPlayVoice;

  /// Tap on a picture: the in-app viewer.
  final VoidCallback? onOpenPicture;

  /// 转文字 is running for this voice message.
  final bool transcribing;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final outgoing = message.isOutgoing;
    final state = message.deliveryState;
    final isText = message.kind == ChatMessageKind.text;
    final isPicture =
        !isText && isImageFileName(message.fileName ?? message.filePath ?? '');
    final voiceSeconds = isText
        ? null
        : voiceSecondsFromName(message.fileName ?? message.filePath ?? '');
    final quoted = isText ? parseQuotedText(message.text ?? '') : null;
    final time = Text(
      _formatTime(message.sentAt),
      style: Theme.of(context).textTheme.labelSmall
          ?.copyWith(color: colors.onSurfaceVariant),
    );

    Widget decorated(Widget child) => Container(
      constraints: const BoxConstraints(maxWidth: 560),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 7),
      decoration: BoxDecoration(
        color: outgoing
            ? colors.primaryContainer
            : colors.surfaceContainerLowest,
        border: outgoing
            ? null
            : Border.all(color: colors.outlineVariant.withValues(alpha: 0.7)),
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(16),
          topRight: const Radius.circular(16),
          bottomLeft: Radius.circular(outgoing ? 16 : 4),
          bottomRight: Radius.circular(outgoing ? 4 : 16),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [child, const SizedBox(height: 4), time],
      ),
    );

    final Widget content;
    if (isText) {
      content = decorated(
        ChatTextMessage(text: quoted!.reply, extraActions: textMenuActions),
      );
    } else if (voiceSeconds != null) {
      content = decorated(
        _VoiceContent(
          messageId: message.id,
          seconds: voiceSeconds,
          outgoing: outgoing,
          available:
              message.filePath != null &&
              LocalFileProbeCache.instance.checkExists(message.filePath!),
        ),
      );
    } else if (isPicture) {
      // WeChat style: only a small picture, no name/size/location.
      content = ChatImageThumbnail(
        key: ValueKey('thumbnail_${message.id}'),
        filePath: message.filePath,
        contentUri: message.contentUri,
        footer: time,
        alignEnd: outgoing,
        fallback: _ClearedPicture(footer: time, alignEnd: outgoing),
      );
    } else {
      content = decorated(_FileCard(message: message));
    }

    void showMenuAt(Offset position) =>
        unawaited(_showMessageMenu(context, position, actions));

    final bubble = AnimatedContainer(
      key: ValueKey('row_${message.id}'),
      duration: const Duration(milliseconds: 250),
      decoration: BoxDecoration(
        color: highlighted
            ? colors.primary.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Align(
        alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: outgoing
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [
              GestureDetector(
                key: ValueKey('bubble_${message.id}'),
                onTap: isText
                    ? null
                    : voiceSeconds != null
                    ? onPlayVoice
                    : isPicture && onOpenPicture != null
                    ? onOpenPicture
                    : () => _openMessageFile(context, message),
                onLongPressStart: (details) =>
                    showMenuAt(details.globalPosition),
                onSecondaryTapUp: (details) =>
                    showMenuAt(details.globalPosition),
                child: content,
              ),
              if (quoted?.quote != null)
                _QuotedBlock(quote: quoted!.quote!, onTap: onTapQuote),
              if (voiceSeconds != null &&
                  (transcribing || message.transcript != null))
                _TranscriptBlock(
                  text: transcribing ? null : message.transcript,
                ),
            ],
          ),
        ),
      ),
    );
    if (state == null) return bubble;
    final failed = state == ChatDeliveryState.failed;
    final tone = failed ? colors.error : colors.onSurfaceVariant;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Opacity(opacity: failed ? 1 : 0.7, child: bubble),
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                failed ? Icons.error_outline : Icons.schedule,
                size: 14,
                color: tone,
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  failed
                      ? '未发送：${message.deliveryNote ?? '发送失败'}'
                      : '等待对方上线，上线后自动发送',
                  key: Key('delivery_${message.id}'),
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: tone),
                ),
              ),
              if (onDiscard != null)
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: onDiscard,
                  child: Text(failed ? '删除' : '取消'),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

Future<void> _showMessageMenu(
  BuildContext context,
  Offset position,
  List<ChatMessageAction> actions,
) async {
  if (actions.isEmpty) return;
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
  final selected = await showMenu<ChatMessageAction>(
    context: context,
    position: RelativeRect.fromRect(
      position & const Size(1, 1),
      Offset.zero & overlay.size,
    ),
    items: [
      for (final action in actions)
        PopupMenuItem<ChatMessageAction>(
          value: action,
          height: 42,
          child: Row(
            children: [
              if (action.icon != null) ...[
                Icon(action.icon, size: 18),
                const SizedBox(width: 12),
              ],
              Text(action.label),
            ],
          ),
        ),
    ],
  );
  selected?.onSelected();
}

final ReceivedFileService _fileService = ReceivedFileService();

Future<void> _openMessageFile(BuildContext context, ChatMessage message) async {
  final filePath = message.filePath;
  final localExists =
      filePath != null &&
      await LocalFileProbeCache.instance.verifyExists(filePath);
  if (!localExists && message.contentUri == null) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('文件已清理，无法打开')));
    return;
  }
  try {
    await _fileService.openFile(
      filePath: localExists ? filePath : null,
      contentUri: message.contentUri,
    );
  } catch (error) {
    if (filePath != null) {
      final stillExists = await LocalFileProbeCache.instance.verifyExists(
        filePath,
      );
      if (!stillExists && message.contentUri == null) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('文件已清理，无法打开')));
        return;
      }
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('无法打开文件：$error')));
  }
}

/// A compact file card: type icon, name and size. The save location is in
/// the long-press menu (在文件夹中显示 / 保存位置) instead of taking space here.
class _FileCard extends StatelessWidget {
  const _FileCard({required this.message});

  final ChatMessage message;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: LocalFileProbeCache.instance,
      builder: (context, _) {
        final theme = Theme.of(context);
        final filePath = message.filePath;
        final name =
            message.fileName ??
            (filePath == null ? '文件' : path.basename(filePath));
        final localExists =
            filePath != null &&
            LocalFileProbeCache.instance.checkExists(filePath);
        final canOpen = localExists || message.contentUri != null;
        final size = message.fileSize;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(
                _fileIconFor(name),
                size: 22,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 2),
                  Text(
                    canOpen
                        ? (size == null ? '点击打开' : _formatBytes(size))
                        // Files shared from another app are removed after
                        // sending on purpose; say so instead of "deleted".
                        : filePath == null && message.displayLocation != null
                        ? message.displayLocation!
                        // Received files live in the downloads folder, which
                        // the user empties regularly. Say it quietly: a red
                        // alert here looked like the app kept sending new
                        // messages.
                        : '已清理',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

IconData _fileIconFor(String name) {
  switch (path.extension(name).toLowerCase()) {
    case '.jpg':
    case '.jpeg':
    case '.png':
    case '.gif':
    case '.webp':
    case '.bmp':
      return Icons.image_outlined;
    case '.mp4':
    case '.mkv':
    case '.mov':
    case '.avi':
    case '.wmv':
      return Icons.movie_outlined;
    case '.mp3':
    case '.wav':
    case '.flac':
    case '.m4a':
      return Icons.audiotrack_outlined;
    case '.zip':
    case '.rar':
    case '.7z':
    case '.tar':
    case '.gz':
      return Icons.folder_zip_outlined;
    case '.apk':
      return Icons.android_rounded;
    case '.pdf':
      return Icons.picture_as_pdf_outlined;
    case '.doc':
    case '.docx':
    case '.txt':
    case '.md':
      return Icons.description_outlined;
    case '.xls':
    case '.xlsx':
    case '.csv':
      return Icons.table_chart_outlined;
    default:
      return Icons.insert_drive_file_outlined;
  }
}

/// A picture whose file is gone: the received files live in the downloads
/// folder, which the user empties regularly. WeChat keeps a quiet grey
/// placeholder in the history; a red "file deleted" alert here looked like a
/// new message the app kept sending.
class _ClearedPicture extends StatelessWidget {
  const _ClearedPicture({this.footer, this.alignEnd = false});

  final Widget? footer;
  final bool alignEnd;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final box = Container(
      width: 132,
      height: 96,
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.image_outlined, size: 20, color: colors.onSurfaceVariant),
          const SizedBox(height: 4),
          Text(
            '已清理',
            key: const Key('cleared_picture'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
    final footer = this.footer;
    if (footer == null) return box;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: alignEnd
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [box, const SizedBox(height: 3), footer],
    );
  }
}

/// Where the unseen messages start. The chat still opens at the newest
/// message; this only labels the boundary, as WeChat does with 以下为新消息.
class _UnreadBar extends StatelessWidget {
  const _UnreadBar({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 12),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            '$count 条新消息',
            key: const Key('unread_bar'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onPrimaryContainer,
            ),
          ),
        ),
      ),
    );
  }
}

/// "N 条新消息" pill shown while the reader is up in the history. Tapping it
/// goes back to the newest message; nothing jumps on its own.
class _NewMessagesPill extends StatelessWidget {
  const _NewMessagesPill({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.primaryContainer,
      elevation: 2,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        key: const Key('new_messages_pill'),
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '$count 条新消息',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.arrow_downward_rounded,
                size: 15,
                color: theme.colorScheme.onPrimaryContainer,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The centred date bar between days (今天 / 昨天 / 星期三 / 11月3日).
class _DaySeparator extends StatelessWidget {
  const _DaySeparator({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 14),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest.withValues(
              alpha: 0.7,
            ),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            label,
            key: const Key('day_separator'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

enum _VoiceMode { message, dictation }

/// Hold: voice message (slide up to cancel). Tap: dictation into the box.
class _MicButton extends StatelessWidget {
  const _MicButton({
    required this.enabled,
    required this.recording,
    required this.onTap,
    required this.onHoldStart,
    required this.onHoldMove,
    required this.onHoldEnd,
    super.key,
  });

  final bool enabled;
  final bool recording;
  final VoidCallback onTap;
  final VoidCallback onHoldStart;
  final ValueChanged<double> onHoldMove;
  final VoidCallback onHoldEnd;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Tooltip(
      message: '按住发语音（上滑取消），点一下语音输入文字',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        onLongPressStart: enabled ? (_) => onHoldStart() : null,
        onLongPressMoveUpdate: enabled
            ? (details) => onHoldMove(details.localOffsetFromOrigin.dy)
            : null,
        onLongPressEnd: enabled ? (_) => onHoldEnd() : null,
        child: SizedBox.square(
          dimension: theme.platform == TargetPlatform.android
              ? _mobileComposerTapSize
              : _composerButtonSize,
          child: Center(
            child: Container(
              width: _composerButtonSize,
              height: _composerButtonSize,
              decoration: BoxDecoration(
                color: recording
                    ? colors.errorContainer
                    : colors.secondaryContainer.withValues(
                        alpha: enabled ? 1 : 0.5,
                      ),
                shape: BoxShape.circle,
              ),
              child: Icon(
                recording ? Icons.mic_rounded : Icons.mic_none_rounded,
                color: recording ? colors.error : colors.onSecondaryContainer,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RecordingBar extends StatelessWidget {
  const _RecordingBar({
    required this.mode,
    required this.elapsed,
    required this.cancelArmed,
    required this.recognizing,
  });

  final _VoiceMode? mode;
  final Duration elapsed;
  final bool cancelArmed;
  final bool recognizing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final seconds = elapsed.inSeconds;
    final clock = '0:${seconds.toString().padLeft(2, '0')}';
    final String label;
    if (recognizing) {
      label = '正在识别…';
    } else if (mode == _VoiceMode.dictation) {
      label = '正在听写 $clock · 再点一次麦克风结束';
    } else if (cancelArmed) {
      label = '松开手指，取消发送';
    } else {
      label = '正在录音 $clock · 松开发送，上滑取消';
    }
    final danger = cancelArmed && !recognizing;
    return Container(
      key: const Key('recording_bar'),
      width: double.infinity,
      color: danger
          ? theme.colorScheme.errorContainer
          : theme.colorScheme.surfaceContainerHigh,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          if (recognizing)
            const SizedBox.square(
              dimension: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            Icon(
              danger ? Icons.cancel_outlined : Icons.fiber_manual_record,
              size: 14,
              color: theme.colorScheme.error,
            ),
          const SizedBox(width: 10),
          Expanded(child: Text(label, style: theme.textTheme.bodySmall)),
          if (!recognizing && mode == _VoiceMode.message)
            Text(
              '最长 $maximumVoiceSeconds 秒',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

/// ▶ 12″ — width grows with the length, like WeChat.
class _VoiceContent extends StatelessWidget {
  const _VoiceContent({
    required this.messageId,
    required this.seconds,
    required this.outgoing,
    required this.available,
  });

  final String messageId;
  final int seconds;
  final bool outgoing;
  final bool available;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final width = (64 + seconds * 2.6)
        .clamp(available ? 64 : 112, 210)
        .toDouble();
    return ValueListenableBuilder<String?>(
      valueListenable: VoicePlayer.instance.playingId,
      builder: (context, playing, _) {
        final isPlaying = playing == messageId;
        final icon = Icon(
          isPlaying ? Icons.stop_circle_outlined : Icons.graphic_eq_rounded,
          size: 20,
          color: available
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurfaceVariant,
        );
        final label = Text(
          available ? '$seconds″' : '$seconds″ 已过期',
          key: Key('voice_$messageId'),
        );
        return SizedBox(
          width: width,
          child: Row(
            mainAxisAlignment: outgoing
                ? MainAxisAlignment.end
                : MainAxisAlignment.start,
            children: outgoing
                ? [label, const SizedBox(width: 6), icon]
                : [icon, const SizedBox(width: 6), label],
          ),
        );
      },
    );
  }
}

/// The text of a voice message (转文字), under its bubble.
class _TranscriptBlock extends StatelessWidget {
  const _TranscriptBlock({required this.text});

  /// Null while recognizing.
  final String? text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = text;
    return Container(
      key: const Key('transcript_block'),
      constraints: const BoxConstraints(maxWidth: 420),
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLowest,
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: value == null
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox.square(
                  dimension: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Text('正在转文字…', style: theme.textTheme.bodySmall),
              ],
            )
          : SelectableText(value, style: theme.textTheme.bodyMedium),
    );
  }
}

/// The grey quote under a reply bubble, as in WeChat.
class _QuotedBlock extends StatelessWidget {
  const _QuotedBlock({required this.quote, this.onTap});

  final ChatQuote quote;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final block = Container(
      constraints: const BoxConstraints(maxWidth: 420),
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '${quote.senderName}：${quote.snippet}',
        key: const Key('quoted_block'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
    if (onTap == null) return block;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: block,
      ),
    );
  }
}

/// Shown above the input box while replying with a quote.
class _QuoteBar extends StatelessWidget {
  const _QuoteBar({required this.quote, required this.onClose});

  final ChatQuote quote;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      key: const Key('quote_bar'),
      color: theme.colorScheme.surfaceContainerHigh,
      padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
      child: Row(
        children: [
          Icon(
            Icons.format_quote_rounded,
            size: 18,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '引用 ${quote.senderName}：${quote.snippet}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          IconButton(
            tooltip: '取消引用',
            visualDensity: VisualDensity.compact,
            onPressed: onClose,
            icon: const Icon(Icons.close_rounded, size: 18),
          ),
        ],
      ),
    );
  }
}

/// The input box's long-press / right-click menu in Chinese, plus
/// 粘贴图片 / 粘贴文件 when the clipboard holds something to send.
class _InputContextMenu extends StatefulWidget {
  const _InputContextMenu({
    required this.editableTextState,
    required this.clipboard,
    required this.onPasteAttachments,
  });

  final EditableTextState editableTextState;
  final ClipboardFileSource clipboard;
  final VoidCallback onPasteAttachments;

  @override
  State<_InputContextMenu> createState() => _InputContextMenuState();
}

class _InputContextMenuState extends State<_InputContextMenu> {
  ClipboardPeek _peek = ClipboardPeek.empty;

  @override
  void initState() {
    super.initState();
    // The menu is built synchronously; the clipboard check adds its button
    // a moment later.
    unawaited(
      widget.clipboard.peek().then((peek) {
        if (mounted) setState(() => _peek = peek);
      }),
    );
  }

  static String? _chineseLabel(ContextMenuButtonType type) => switch (type) {
    ContextMenuButtonType.cut => '剪切',
    ContextMenuButtonType.copy => '复制',
    ContextMenuButtonType.paste => '粘贴',
    ContextMenuButtonType.selectAll => '全选',
    ContextMenuButtonType.delete => '删除',
    ContextMenuButtonType.lookUp => '查询',
    ContextMenuButtonType.searchWeb => '搜索',
    ContextMenuButtonType.share => '分享',
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    final items = [
      for (final item in widget.editableTextState.contextMenuButtonItems)
        item.label == null && _chineseLabel(item.type) != null
            ? item.copyWith(label: _chineseLabel(item.type))
            : item,
    ];
    if (_peek.hasAttachment) {
      final pasteIndex = items.indexWhere(
        (item) => item.type == ContextMenuButtonType.paste,
      );
      items.insert(
        pasteIndex < 0 ? 0 : pasteIndex + 1,
        ContextMenuButtonItem(
          label: _peek.files ? '粘贴文件' : '粘贴图片',
          onPressed: widget.onPasteAttachments,
        ),
      );
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: widget.editableTextState.contextMenuAnchors,
      buttonItems: items,
    );
  }
}

IconData _deviceIcon(DiscoveredDevice device) => device.isRemote
    ? Icons.cloud_outlined
    : device.platform == 'android'
    ? Icons.smartphone_rounded
    : Icons.laptop_windows_rounded;

class _ForwardDialog extends StatefulWidget {
  const _ForwardDialog({required this.devices, required this.preview});

  final List<DiscoveredDevice> devices;
  final String preview;

  @override
  State<_ForwardDialog> createState() => _ForwardDialogState();
}

class _ForwardDialogState extends State<_ForwardDialog> {
  DiscoveredDevice? _selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('转发给'),
      contentPadding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 12),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                widget.preview,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final device in widget.devices)
                    ListTile(
                      key: ValueKey('forward_${device.deviceId}'),
                      leading: Icon(_deviceIcon(device)),
                      title: Text(
                        device.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        device.isOffline ? '随时可发 · 上线后自动送达' : device.routeLabel,
                      ),
                      trailing: Icon(
                        _selected?.deviceId == device.deviceId
                            ? Icons.check_circle_rounded
                            : Icons.radio_button_unchecked_rounded,
                        color: _selected?.deviceId == device.deviceId
                            ? theme.colorScheme.primary
                            : theme.colorScheme.outline,
                      ),
                      onTap: () => setState(() => _selected = device),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _selected == null
              ? null
              : () => Navigator.pop(context, _selected),
          child: const Text('发送'),
        ),
      ],
    );
  }
}

class _PasteConfirmDialog extends StatelessWidget {
  const _PasteConfirmDialog({
    required this.device,
    required this.paths,
    this.skippedFolders = 0,
  });

  final DiscoveredDevice device;
  final List<String> paths;
  final int skippedFolders;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final single = paths.length == 1;
    return AlertDialog(
      title: Text('发送给 ${device.displayName}'),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (single && isImageFileName(paths.first))
              Center(
                child: ChatImageThumbnail(
                  filePath: paths.first,
                  maxWidth: 260,
                  maxHeight: 260,
                  fallback: Text(path.basename(paths.first)),
                ),
              )
            else
              ListenableBuilder(
                listenable: LocalFileProbeCache.instance,
                builder: (context, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final filePath in paths.take(5))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Icon(_fileIconFor(filePath), size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                path.basename(filePath),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _sizeLabel(filePath),
                              style: theme.textTheme.labelSmall,
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            if (paths.length > 5)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('等 ${paths.length} 个文件'),
              ),
            if (skippedFolders > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '已跳过 $skippedFolders 个文件夹（暂不支持发送文件夹）',
                  style: theme.textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('发送'),
        ),
      ],
    );
  }

  static String _sizeLabel(String filePath) {
    final bytes = LocalFileProbeCache.instance.checkLength(filePath);
    return bytes == null ? '' : _formatBytes(bytes);
  }
}

String _formatTime(DateTime value) {
  final local = value.toLocal();
  final hour = local.hour.toString().padLeft(2, '0');
  final minute = local.minute.toString().padLeft(2, '0');
  return '$hour:$minute';
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kib = bytes / 1024;
  if (kib < 1024) return '${kib.toStringAsFixed(1)} KiB';
  final mib = kib / 1024;
  if (mib < 1024) return '${mib.toStringAsFixed(1)} MiB';
  return '${(mib / 1024).toStringAsFixed(2)} GiB';
}

String _formatSpeed(double bytesPerSecond) {
  if (!bytesPerSecond.isFinite || bytesPerSecond <= 0) return '测速中';
  return '${_formatBytes(bytesPerSecond.round())}/s';
}
