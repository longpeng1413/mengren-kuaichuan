import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../app_version.dart';
import '../image_view/desktop_viewer_host.dart';

class DesktopTrayService with WindowListener, TrayListener {
  DesktopTrayService._() : _clock = DateTime.now, _skipNativeCalls = false;

  @visibleForTesting
  DesktopTrayService.forTesting({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now,
      _skipNativeCalls = true;

  static final DesktopTrayService instance = DesktopTrayService._();
  static const Duration activationThrottle = Duration(milliseconds: 1500);

  final DateTime Function() _clock;
  final bool _skipNativeCalls;
  bool _initialized = false;

  /// Invoked (throttled to [activationThrottle]) whenever the main desktop
  /// window is restored from the tray, focused, or raised by a shortcut launch.
  VoidCallback? onWindowActivated;
  DateTime? _lastActivatedAt;

  Future<void> initialize() async {
    if (!Platform.isWindows || _initialized) return;
    _initialized = true;
    await windowManager.ensureInitialized();
    windowManager.addListener(this);
    trayManager.addListener(this);
    await windowManager.setPreventClose(true);
    // Narrower than this the device cards and chat input start to wrap badly.
    await windowManager.setMinimumSize(const Size(380, 520));
    await trayManager.setIcon('assets/icon/mengren_tray.ico');
    await trayManager.setToolTip(appVersionLabel);
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'show', label: '打开猛人快传'),
          MenuItem.separator(),
          MenuItem(key: 'exit', label: '彻底退出'),
        ],
      ),
    );
  }

  Future<void> showWindow() async {
    if (_skipNativeCalls) {
      _notifyWindowActivated();
      return;
    }
    if (!Platform.isWindows) return;
    await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
    _notifyWindowActivated();
  }

  void _notifyWindowActivated() {
    final callback = onWindowActivated;
    if (callback == null) return;
    final now = _clock();
    final last = _lastActivatedAt;
    if (last != null && now.difference(last) < activationThrottle) {
      return;
    }
    _lastActivatedAt = now;
    callback();
  }

  @override
  void onWindowFocus() {
    _notifyWindowActivated();
  }

  @override
  void onWindowRestore() {
    _notifyWindowActivated();
  }

  Future<void> exitApplication() async {
    if (!Platform.isWindows) return;
    await DesktopImageViewerHost.instance.shutdown();
    windowManager.removeListener(this);
    trayManager.removeListener(this);
    await trayManager.destroy();
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
  }

  @override
  void onWindowClose() {
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    unawaited(windowManager.hide());
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(showWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        unawaited(showWindow());
      case 'exit':
        unawaited(exitApplication());
    }
  }
}
