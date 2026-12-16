import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../diagnostics/diagnostic_log_service.dart';
import 'viewer_protocol.dart';

typedef ViewerSendHandler = Future<void> Function(String peerId, String path);
typedef ViewerProcessStarter =
    Future<Process> Function(String executable, List<String> arguments);

/// Chat side of the separate picture window (Windows): starts it once and
/// reuses it, so clicking pictures never opens a second window — the open
/// one switches to the clicked picture and comes to the front.
class DesktopImageViewerHost {
  DesktopImageViewerHost._({
    ViewerProcessStarter? startProcess,
    void Function(int pid)? allowForeground,
  }) : _startProcess = startProcess ?? Process.start,
       _allowForegroundFn = allowForeground ?? _allowForeground;

  @visibleForTesting
  DesktopImageViewerHost.forTesting({
    required ViewerProcessStarter startProcess,
    void Function(int pid)? allowForeground,
  }) : this._(
         startProcess: startProcess,
         allowForeground: allowForeground ?? _noopAllowForeground,
       );

  static void _noopAllowForeground(int _) {}

  static final DesktopImageViewerHost instance = DesktopImageViewerHost._();

  final ViewerProcessStarter _startProcess;
  final void Function(int pid) _allowForegroundFn;
  Process? _process;
  ViewerSendHandler? onSend;

  bool get isRunning => _process != null;

  /// Windows only; widget tests (FLUTTER_TEST) keep the in-app viewer
  /// instead of starting a second program.
  static bool get isAvailable =>
      Platform.isWindows && !Platform.environment.containsKey('FLUTTER_TEST');

  Future<void> show(ViewerShowCommand command) =>
      _show(command, allowRetry: true);

  Future<void> _show(
    ViewerShowCommand command, {
    required bool allowRetry,
  }) async {
    var process = _process;
    if (process == null) {
      try {
        process = await _startProcess(Platform.resolvedExecutable, [
          imageViewerArgument,
        ]);
      } catch (error) {
        await DiagnosticLogService.instance.log(
          'image_viewer_start_failed',
          error: error,
        );
        return;
      }
      _process = process;
      unawaited(
        DiagnosticLogService.instance.log(
          'image_viewer_started pid=${process.pid}',
        ),
      );
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_onLine, onError: (_) {});
      process.stderr.drain<void>().ignore();
      unawaited(
        process.exitCode.then((_) {
          if (identical(_process, process)) _process = null;
        }),
      );
    }
    _allowForegroundFn(process.pid);
    try {
      process.stdin.writeln(command.encode());
      await process.stdin.flush();
    } catch (error) {
      // The window was closed a moment ago; retry at most once so a broken
      // child process can never recurse indefinitely.
      if (identical(_process, process)) _process = null;
      await DiagnosticLogService.instance.log(
        'image_viewer_pipe_failed retry=$allowRetry',
        error: error,
      );
      if (allowRetry && _process == null) {
        await _show(command, allowRetry: false);
      }
    }
  }

  /// Closes the viewer child process cleanly before app exit or update apply,
  /// ensuring executable and DLL handles are released.
  Future<void> shutdown({
    Duration grace = const Duration(milliseconds: 800),
  }) async {
    final process = _process;
    if (process == null) return;
    _process = null;
    try {
      await process.stdin.close();
    } catch (_) {}
    try {
      await process.exitCode.timeout(grace);
      return;
    } catch (_) {}
    try {
      process.kill();
    } catch (_) {}
    try {
      await process.exitCode.timeout(const Duration(milliseconds: 200));
    } catch (_) {}
  }

  void _onLine(String line) {
    final command = decodeViewerLine(line);
    if (command is ViewerSendCommand) {
      final handler = onSend;
      if (handler != null) unawaited(handler(command.peerId, command.path));
    }
  }

  /// Windows only lets the foreground program hand focus to another one:
  /// the chat window (just clicked) allows the viewer to come to the front.
  static void _allowForeground(int pid) {
    try {
      final user32 = DynamicLibrary.open('user32.dll');
      final allow = user32
          .lookupFunction<Int32 Function(Uint32), int Function(int)>(
            'AllowSetForegroundWindow',
          );
      allow(pid);
    } catch (_) {}
  }
}
