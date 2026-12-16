import 'package:flutter/material.dart';

import 'speech_hotwords.dart';
import 'speech_service.dart';

String _mib(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(0)} MB';

/// Asks before the first download, then downloads with a progress dialog.
/// Returns true once the model is ready.
Future<bool> ensureSpeechModel(
  BuildContext context,
  SpeechEngine engine, {
  SpeechModelKind? kind,
}) async {
  if (await engine.isModelInstalled()) return true;
  if (!context.mounted) return false;
  final currentKind = kind ?? SpeechModel.instance.currentKind;
  final expectedBytes = SpeechModel.instance.downloadBytesFor(currentKind);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('下载语音识别模型'),
      content: Text(
        '语音转文字完全在本机离线完成，录音不会上传。\n\n'
        '当前选择：${currentKind.title}（约 ${_mib(expectedBytes)}，只需下载一次，'
        '可在「设置 → 常规 → 语音识别模型」切换高精度或轻量版，也可随时删除）。\n\n'
        '下载内置国内高速镜像测速切换，支持断点续传；若网络较慢可稍后重试或打开代理。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('下载'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  return downloadSpeechModel(context, engine);
}

/// Shows download progress; returns true when the model is installed.
Future<bool> downloadSpeechModel(
  BuildContext context,
  SpeechEngine engine,
) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _SpeechDownloadDialog(engine: engine),
  );
  return result == true;
}

class _SpeechDownloadDialog extends StatefulWidget {
  const _SpeechDownloadDialog({required this.engine});

  final SpeechEngine engine;

  @override
  State<_SpeechDownloadDialog> createState() => _SpeechDownloadDialogState();
}

class _SpeechDownloadDialogState extends State<_SpeechDownloadDialog> {
  SpeechDownloadToken _token = SpeechDownloadToken();
  int _received = 0;
  int _total = SpeechModel.totalBytes;
  String? _error;
  DateTime? _startedAt;
  int _startedFrom = 0;
  String? _stage;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _token.stage.removeListener(_onStageChanged);
    _token.dispose();
    super.dispose();
  }

  void _onStageChanged() {
    if (!mounted) return;
    setState(() => _stage = _token.stage.value);
  }

  Future<void> _start() async {
    _token.stage.removeListener(_onStageChanged);
    _token.dispose();
    final token = SpeechDownloadToken();
    token.stage.addListener(_onStageChanged);
    setState(() {
      _error = null;
      _token = token;
      _startedAt = null;
      _stage = null;
    });
    try {
      await widget.engine.downloadModel(
        token: _token,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            if (_startedAt == null) {
              _startedAt = DateTime.now();
              _startedFrom = received;
            }
            _received = received;
            _total = total;
          });
        },
      );
      if (mounted) Navigator.pop(context, true);
    } on SpeechDownloadCancelled {
      if (mounted) Navigator.pop(context, false);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  String get _speed {
    final startedAt = _startedAt;
    if (startedAt == null) return '正在连接…';
    final seconds = DateTime.now().difference(startedAt).inMilliseconds / 1000;
    if (seconds < 0.5) return '正在连接…';
    final perSecond = (_received - _startedFrom) / seconds;
    return '${(perSecond / 1024 / 1024).toStringAsFixed(1)} MB/s';
  }

  @override
  Widget build(BuildContext context) {
    final progress = _total <= 0 ? 0.0 : (_received / _total).clamp(0.0, 1.0);
    final error = _error;
    final stage = _stage;
    return AlertDialog(
      title: Text(error == null ? '正在下载语音识别模型' : '下载没有完成'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(value: stage != null ? null : progress),
          const SizedBox(height: 8),
          Text(
            stage ??
                '${_mib(_received)} / ${_mib(_total)}'
                    '${error == null ? '  ·  $_speed' : ''}',
            key: const Key('speech_download_progress'),
          ),
          if (error != null) ...[
            const SizedBox(height: 10),
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: error == null
          ? [
              TextButton(
                onPressed: stage != null ? null : _token.cancel,
                child: const Text('取消下载'),
              ),
            ]
          : [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('关闭'),
              ),
              FilledButton(onPressed: _start, child: const Text('重试')),
            ],
    );
  }
}
