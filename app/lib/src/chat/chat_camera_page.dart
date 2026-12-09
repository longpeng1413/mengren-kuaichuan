import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

import 'clipboard_files.dart';

/// Captures locally and returns a cached file only after the user taps 发送.
class ChatCameraPage extends StatefulWidget {
  const ChatCameraPage({required this.video, super.key});

  final bool video;

  @override
  State<ChatCameraPage> createState() => _ChatCameraPageState();
}

class _ChatCameraPageState extends State<ChatCameraPage>
    with WidgetsBindingObserver {
  CameraController? _controller;
  CameraDescription? _selected;
  List<CameraDescription> _cameras = [];
  Future<void>? _operation;
  XFile? _shot;
  bool _foreground = true;
  bool _resumePending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _run(_openCamera);
  }

  void _run(Future<void> Function() action) {
    if (_operation != null || !mounted) return;
    setState(() {
      _error = null;
      _operation = Future<void>.microtask(action);
    });
    unawaited(_finishOperation(_operation!));
  }

  Future<void> _finishOperation(Future<void> operation) async {
    try {
      await operation;
    } catch (error) {
      _error = switch (error) {
        CameraException(
          code: 'CameraAccessDenied' || 'CameraAccessDeniedWithoutPrompt',
        ) =>
          '请在手机设置中允许猛人快传使用相机',
        CameraException(
          code: 'AudioAccessDenied' || 'AudioAccessDeniedWithoutPrompt',
        ) =>
          '录像需要麦克风权限，请在手机设置中允许',
        _ => '相机操作失败，请重试',
      };
    } finally {
      if (!_foreground || !mounted) await _releaseCamera();
      if (mounted) {
        setState(() => _operation = null);
        if (_resumePending &&
            _foreground &&
            _controller == null &&
            _shot == null) {
          _resumePending = false;
          _run(_openCamera);
        }
        _resumePending = false;
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Permission prompts can briefly make the activity inactive.
    if (state == AppLifecycleState.inactive) return;
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      if (_operation != null) {
        _resumePending = true;
      } else if (_controller == null && _shot == null) {
        _run(_openCamera);
      }
    } else {
      _run(_releaseCamera);
    }
  }

  Future<void> _openCamera() async {
    if (_cameras.isEmpty) {
      final cameras = await availableCameras();
      // Pick one camera for each facing direction. Devices with only one
      // camera still get the normal shutter and review controls.
      final byDirection = <CameraLensDirection, CameraDescription>{};
      for (final camera in cameras) {
        byDirection.putIfAbsent(camera.lensDirection, () => camera);
      }
      _cameras = [
        ?byDirection[CameraLensDirection.back],
        ?byDirection[CameraLensDirection.front],
      ];
      if (_cameras.isEmpty && cameras.isNotEmpty) _cameras = [cameras.first];
    }
    if (_cameras.isEmpty) {
      _error = '未找到可用的摄像头';
      return;
    }
    _selected ??= _cameras.first;
    await _releaseCamera();
    if (!mounted || !_foreground) return;
    final controller = CameraController(
      _selected!,
      ResolutionPreset.high,
      enableAudio: widget.video,
    );
    _controller = controller;
    try {
      await controller.initialize();
    } catch (_) {
      await _releaseCamera();
      rethrow;
    }
  }

  Future<void> _releaseCamera() async {
    final controller = _controller;
    _controller = null;
    if (controller == null) return;
    try {
      if (controller.value.isRecordingVideo) {
        await _discard(await controller.stopVideoRecording());
      }
    } catch (_) {
      // The camera may already have been revoked by Android.
    } finally {
      try {
        await controller.dispose();
      } catch (_) {}
    }
  }

  Future<void> _toggleLens() async {
    _selected = _cameras.firstWhere((camera) => camera != _selected);
    await _openCamera();
  }

  Future<void> _capture() async {
    final controller = _controller!;
    if (!widget.video) {
      _shot = await controller.takePicture();
    } else if (controller.value.isRecordingVideo) {
      _shot = await controller.stopVideoRecording();
    } else {
      await controller.startVideoRecording();
    }
  }

  Future<void> _send() async {
    final source = File(_shot!.path);
    if (await source.length() == 0) throw const FileSystemException('拍摄文件为空');
    final kind = widget.video ? '视频' : '照片';
    final extension = widget.video ? 'mp4' : 'jpg';
    final file = await OutgoingCache.instance.createFile(
      '${kind}_${DateTime.now().millisecondsSinceEpoch}.$extension',
    );
    final partial = File('${file.path}.part');
    try {
      await source.copy(partial.path);
      await partial.rename(file.path);
    } finally {
      await _discard(XFile(partial.path));
    }
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, file.path);
    } else {
      await _discard(XFile(file.path));
    }
  }

  static Future<void> _discard(XFile? file) async {
    if (file == null) return;
    try {
      await File(file.path).delete();
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _foreground = false;
    unawaited(() async {
      try {
        await _operation;
      } catch (_) {}
      await _releaseCamera();
      await _discard(_shot);
    }());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shot = _shot;
    final controller = _controller;
    final busy = _operation != null;
    final ready = controller?.value.isInitialized == true;
    final recording = controller?.value.isRecordingVideo == true;
    final canSwitch = _cameras.length > 1 && !busy && ready && !recording;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.video ? '录像' : '拍照'),
        actions: [
          if (shot == null && _cameras.length > 1)
            IconButton(
              tooltip: '切换前后摄像头',
              onPressed: canSwitch ? () => _run(_toggleLens) : null,
              icon: const Icon(Icons.cameraswitch_outlined),
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: shot != null
                    ? widget.video
                          ? const Text('录像已完成')
                          : Image.file(
                              File(shot.path),
                              cacheWidth: 1440,
                              fit: BoxFit.contain,
                            )
                    : ready && !busy
                    ? CameraPreview(controller!)
                    : busy
                    ? const CircularProgressIndicator()
                    : Text(_error ?? '相机已暂停'),
              ),
            ),
            if (_error != null && (ready || shot != null)) Text(_error!),
            Padding(
              padding: const EdgeInsets.all(16),
              child: shot != null
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        OutlinedButton(
                          onPressed: busy
                              ? null
                              : () => _run(() async {
                                  _shot = null;
                                  await _discard(shot);
                                  if (_controller == null) await _openCamera();
                                }),
                          child: const Text('重拍'),
                        ),
                        FilledButton(
                          onPressed: busy ? null : () => _run(_send),
                          child: const Text('发送'),
                        ),
                      ],
                    )
                  : FilledButton.icon(
                      onPressed: busy
                          ? null
                          : () => _run(ready ? _capture : _openCamera),
                      icon: Icon(
                        recording
                            ? Icons.stop
                            : widget.video
                            ? Icons.videocam
                            : Icons.photo_camera,
                      ),
                      label: Text(
                        !ready && !busy
                            ? '重试'
                            : recording
                            ? '停止录像'
                            : widget.video
                            ? '开始录像'
                            : '拍照',
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
