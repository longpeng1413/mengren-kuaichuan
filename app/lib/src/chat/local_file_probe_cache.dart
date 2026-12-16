import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Bounded in-memory LRU cache for local file existence and byte-length probes.
///
/// Eliminates synchronous `existsSync()` / `lengthSync()` syscalls from list
/// scrolling and widget `build` hot paths while staying deadlock-free under
/// Flutter's `FakeAsync` widget tests.
class LocalFileProbeCache extends ChangeNotifier {
  LocalFileProbeCache({
    this.maxEntries = 500,
    bool? forceAsync,
    Future<bool> Function(String filePath)? asyncExists,
    bool Function(String filePath)? syncExists,
    Future<int?> Function(String filePath)? asyncLength,
    int? Function(String filePath)? syncLength,
  }) : _forceAsync = forceAsync == null ? null : (forceAsync == true),
       _asyncExists = asyncExists == null ? null : ((p) => asyncExists(p)),
       _syncExists = syncExists == null ? null : ((p) => syncExists(p)),
       _asyncLength = asyncLength == null ? null : ((p) => asyncLength(p)),
       _syncLength = syncLength == null ? null : ((p) => syncLength(p));

  static final LocalFileProbeCache instance = LocalFileProbeCache();

  final int maxEntries;
  final bool? _forceAsync;
  final Future<bool> Function(String filePath)? _asyncExists;
  final bool Function(String filePath)? _syncExists;
  final Future<int?> Function(String filePath)? _asyncLength;
  final int? Function(String filePath)? _syncLength;

  final LinkedHashMap<String, bool> _existsCache = LinkedHashMap();
  final LinkedHashMap<String, int?> _lengthCache = LinkedHashMap();
  final Map<String, Future<bool>> _inFlightExists = {};
  final Map<String, Future<int?>> _inFlightLength = {};
  final Map<String, int> _pathEpochs = {};
  int _globalEpoch = 0;

  bool get _useAsync =>
      _forceAsync ?? !Platform.environment.containsKey('FLUTTER_TEST');

  /// Pure O(1) memory lookup on cache hit (zero syscalls during scrolling).
  ///
  /// On cache miss:
  /// - Production (`!FLUTTER_TEST`) or `forceAsync: true`: returns
  ///   [optimisticDefault] immediately without blocking the UI isolate and
  ///   deduplicates a background `File(filePath).exists()` check.
  /// - Default `FLUTTER_TEST` widget test environment: performs a single
  ///   probe into the LRU cache so synchronous `FakeAsync` assertions pass,
  ///   while subsequent frames hit memory with zero repeated disk I/O.
  bool checkExists(String filePath, {bool optimisticDefault = true}) {
    if (_existsCache.containsKey(filePath)) {
      final cached = _existsCache.remove(filePath)!;
      _existsCache[filePath] = cached;
      return cached;
    }
    if (!_useAsync) {
      final exists = _runSyncExists(filePath);
      _putExists(filePath, exists);
      return exists;
    }
    _scheduleAsyncExists(filePath, optimisticDefault: optimisticDefault);
    return optimisticDefault;
  }

  /// Pure O(1) memory lookup for file byte size on cache hit.
  int? checkLength(String filePath) {
    if (_lengthCache.containsKey(filePath)) {
      final cached = _lengthCache.remove(filePath);
      _lengthCache[filePath] = cached;
      return cached;
    }
    if (!_useAsync) {
      final length = _runSyncLength(filePath);
      _putLength(filePath, length);
      return length;
    }
    _scheduleAsyncLength(filePath);
    return null;
  }

  /// Asynchronous probe for tap/action callbacks (`_toggleVoicePlayback`,
  /// `_transcribeMessage`, `_copyMessage`, `_openMessageFile`,
  /// `loadPictureBytes`). Updates the cache and notifies listeners when a file
  /// turns out to have been deleted externally.
  Future<bool> verifyExists(String filePath) async {
    final bool exists;
    if (_useAsync) {
      exists = await _runAsyncExists(filePath);
    } else {
      exists = _runSyncExists(filePath);
    }
    recordExists(filePath, exists);
    return exists;
  }

  /// Explicitly updates the cached existence state for [filePath].
  void recordExists(String filePath, bool exists, {bool notify = true}) {
    final previous = _existsCache[filePath];
    _putExists(filePath, exists);
    if (!exists) {
      _lengthCache.remove(filePath);
    }
    if (notify && previous != exists) {
      notifyListeners();
    }
  }

  void invalidate(String filePath, {bool notify = true}) {
    _pathEpochs[filePath] = (_pathEpochs[filePath] ?? 0) + 1;
    final hadEntry =
        _existsCache.containsKey(filePath) ||
        _lengthCache.containsKey(filePath);
    _existsCache.remove(filePath);
    _lengthCache.remove(filePath);
    _inFlightExists.remove(filePath);
    _inFlightLength.remove(filePath);
    if (notify && hadEntry) {
      notifyListeners();
    }
  }

  void invalidateAll({bool notify = true}) {
    _globalEpoch++;
    _pathEpochs.clear();
    final hadEntries = _existsCache.isNotEmpty || _lengthCache.isNotEmpty;
    _existsCache.clear();
    _lengthCache.clear();
    _inFlightExists.clear();
    _inFlightLength.clear();
    if (notify && hadEntries) {
      notifyListeners();
    }
  }

  void _scheduleAsyncExists(
    String filePath, {
    required bool optimisticDefault,
  }) {
    if (_inFlightExists.containsKey(filePath)) return;
    final launchGlobalEpoch = _globalEpoch;
    final launchPathEpoch = _pathEpochs[filePath] ?? 0;
    late final Future<bool> future;
    future = _runAsyncExists(filePath).then((actual) {
      if (identical(_inFlightExists[filePath], future)) {
        _inFlightExists.remove(filePath);
      }
      if (launchGlobalEpoch != _globalEpoch ||
          launchPathEpoch != (_pathEpochs[filePath] ?? 0)) {
        return actual;
      }
      final effectivePrevious = _existsCache[filePath] ?? optimisticDefault;
      _putExists(filePath, actual);
      if (!actual) {
        _lengthCache.remove(filePath);
      }
      if (effectivePrevious != actual) {
        notifyListeners();
      }
      return actual;
    });
    _inFlightExists[filePath] = future;
  }

  void _scheduleAsyncLength(String filePath) {
    if (_inFlightLength.containsKey(filePath)) return;
    final launchGlobalEpoch = _globalEpoch;
    final launchPathEpoch = _pathEpochs[filePath] ?? 0;
    late final Future<int?> future;
    future = _runAsyncLength(filePath).then((actual) {
      if (identical(_inFlightLength[filePath], future)) {
        _inFlightLength.remove(filePath);
      }
      if (launchGlobalEpoch != _globalEpoch ||
          launchPathEpoch != (_pathEpochs[filePath] ?? 0)) {
        return actual;
      }
      final hadPrevious = _lengthCache.containsKey(filePath);
      final previous = _lengthCache[filePath];
      _putLength(filePath, actual);
      if (!hadPrevious || previous != actual) {
        notifyListeners();
      }
      return actual;
    });
    _inFlightLength[filePath] = future;
  }

  void _putExists(String filePath, bool value) {
    if (maxEntries <= 0) return;
    _existsCache.remove(filePath);
    _existsCache[filePath] = value;
    while (_existsCache.length > maxEntries) {
      _existsCache.remove(_existsCache.keys.first);
    }
  }

  void _putLength(String filePath, int? value) {
    if (maxEntries <= 0) return;
    _lengthCache.remove(filePath);
    _lengthCache[filePath] = value;
    while (_lengthCache.length > maxEntries) {
      _lengthCache.remove(_lengthCache.keys.first);
    }
  }

  Future<bool> _runAsyncExists(String filePath) async {
    try {
      final probe = _asyncExists;
      return probe != null
          ? await probe(filePath)
          : await File(filePath).exists();
    } catch (_) {
      return false;
    }
  }

  bool _runSyncExists(String filePath) {
    try {
      final probe = _syncExists;
      return probe != null ? probe(filePath) : File(filePath).existsSync();
    } catch (_) {
      return false;
    }
  }

  Future<int?> _runAsyncLength(String filePath) async {
    try {
      final probe = _asyncLength;
      return probe != null
          ? await probe(filePath)
          : await File(filePath).length();
    } catch (_) {
      return null;
    }
  }

  int? _runSyncLength(String filePath) {
    try {
      final probe = _syncLength;
      return probe != null ? probe(filePath) : File(filePath).lengthSync();
    } catch (_) {
      return null;
    }
  }
}
