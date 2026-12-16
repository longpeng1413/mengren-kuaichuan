import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../diagnostics/diagnostic_log_service.dart';
import '../settings/app_settings.dart';
import '../update/app_update_service.dart';
import 'speech_hotwords.dart';

class SpeechException implements Exception {
  const SpeechException(this.message);

  final String message;

  @override
  String toString() => message;
}

class SpeechDownloadCancelled implements Exception {
  const SpeechDownloadCancelled();
}

class _SwitchRouteException implements Exception {
  const _SwitchRouteException(this.reason);

  final String reason;
}

/// Lets the download dialog stop a running download and observe stages.
class SpeechDownloadToken {
  bool _cancelled = false;
  HttpClient? _client;
  final ValueNotifier<String?> stage = ValueNotifier<String?>(null);

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    _client?.close(force: true);
  }

  void dispose() {
    stage.dispose();
  }
}

class SpeechModelFile {
  const SpeechModelFile(this.name, this.size, this.sha256);

  final String name;
  final int size;
  final String sha256;
}

enum SpeechModelOrigin {
  none,
  own,
  qingjian,
  mengrenLearning;

  bool get isReady => this != SpeechModelOrigin.none;
  bool get isExternal =>
      this == SpeechModelOrigin.qingjian ||
      this == SpeechModelOrigin.mengrenLearning;

  String get sourceLabel => switch (this) {
    SpeechModelOrigin.none => '未下载',
    SpeechModelOrigin.own => '本应用已下载',
    SpeechModelOrigin.qingjian => '共用猛人输入法模型',
    SpeechModelOrigin.mengrenLearning => '共用猛人学习模型',
  };
}

class SpeechModelStatus {
  const SpeechModelStatus({
    required this.kind,
    required this.origin,
    required this.activeDirectory,
    required this.ownBytes,
  });

  final SpeechModelKind kind;
  final SpeechModelOrigin origin;
  final Directory? activeDirectory;
  final int ownBytes;

  bool get isReady => origin.isReady && activeDirectory != null;
  bool get isExternal => origin.isExternal;
}

/// Strips the top-level archive folder and rejects any path traversal.
String? stripArchiveRootComponent(String rawName) {
  final norm = rawName.replaceAll('\\', '/').trim();
  final parts = norm
      .split('/')
      .where((part) => part.isNotEmpty && part != '.')
      .toList(growable: false);
  if (parts.length < 2) return null;
  for (final part in parts) {
    if (part == '..' || part.contains(':')) return null;
  }
  return parts.sublist(1).join('/');
}

/// Streams a `.tar.bz2` archive to disk and extracts only [requiredFiles].
Future<void> extractTarBz2RequiredFiles(
  String bz2Path,
  String destDir,
  Set<String> requiredFiles,
) async {
  final tempTarPath = p.join(
    destDir,
    '.extract_${DateTime.now().microsecondsSinceEpoch}.tar.tmp',
  );
  InputFileStream? bz2Input;
  OutputFileStream? tarOutput;
  InputFileStream? tarInput;
  try {
    bz2Input = InputFileStream(bz2Path);
    tarOutput = OutputFileStream(tempTarPath);
    final ok = BZip2Decoder().decodeStream(bz2Input, tarOutput, verify: true);
    await bz2Input.close();
    bz2Input = null;
    await tarOutput.close();
    tarOutput = null;
    if (!ok) {
      throw const SpeechException('模型压缩包损坏，解压失败，请重新下载');
    }

    tarInput = InputFileStream(tempTarPath);
    final archive = TarDecoder().decodeStream(tarInput);
    for (final entry in archive) {
      if (!entry.isFile) continue;
      final rel = stripArchiveRootComponent(entry.name);
      if (rel == null || !requiredFiles.contains(rel)) continue;
      final outPath = p.joinAll([destDir, ...rel.split('/')]);
      await Directory(p.dirname(outPath)).create(recursive: true);
      final out = OutputFileStream(outPath);
      try {
        entry.writeContent(out);
      } finally {
        await out.close();
      }
    }
    await archive.clear();
  } finally {
    try {
      await bz2Input?.close();
    } catch (_) {}
    try {
      await tarOutput?.close();
    } catch (_) {}
    try {
      await tarInput?.close();
    } catch (_) {}
    final tmp = File(tempTarPath);
    if (await tmp.exists()) {
      try {
        await tmp.delete();
      } catch (_) {}
    }
  }
}

/// Manages dual offline ASR models (`Qwen3-ASR 0.6B int8` & `SenseVoice Small`),
/// cross-app read-only sharing on Windows, mirror fallback with speed-check
/// resume, and archive verification.
class SpeechModel {
  SpeechModel._()
    : _fixedRoot = null,
      _downloadClient = null,
      _baseUrl = _releaseBase,
      files = defaultFiles,
      _fixedKind = null,
      _archiveUrl = qwenArchiveUrl,
      _archiveSize = qwenArchiveSize,
      _archiveSha256 = qwenArchiveSha256,
      _qwenRequiredMinSizes = qwenDefaultRequiredMinSizes,
      _externalRootsOverride = null,
      _mirrorPrefixesOverride = null,
      _slowCheckWindow = const Duration(seconds: 10),
      _minMirrorSpeedBytesPerSec = 200 * 1024;

  /// Tests: fixed folder, custom HTTP client, and optional Qwen3 / sharing overrides.
  SpeechModel.forTesting(
    Directory root, {
    required Future<HttpClient> Function() client,
    Uri? baseUrl,
    this.files = defaultFiles,
    SpeechModelKind kind = SpeechModelKind.senseVoice,
    Uri? archiveUrl,
    int? archiveSize,
    String? archiveSha256,
    Map<String, int>? requiredMinSizes,
    List<(SpeechModelOrigin, Directory)> externalRoots = const [],
    List<String> mirrorPrefixes = const [],
    this._slowCheckWindow = const Duration(seconds: 10),
    this._minMirrorSpeedBytesPerSec = 200 * 1024,
  }) : _fixedRoot = root,
       _downloadClient = client,
       _baseUrl = baseUrl ?? _releaseBase,
       _fixedKind = kind,
       _currentKind = kind,
       _archiveUrl = archiveUrl ?? qwenArchiveUrl,
       _archiveSize = archiveSize ?? qwenArchiveSize,
       _archiveSha256 = archiveSha256 ?? qwenArchiveSha256,
       _qwenRequiredMinSizes = requiredMinSizes ?? qwenDefaultRequiredMinSizes,
       _externalRootsOverride = externalRoots,
       _mirrorPrefixesOverride = mirrorPrefixes;

  static final SpeechModel instance = SpeechModel._();

  static const releaseTag = 'asr-model-sensevoice-2024-07-17';
  static final Uri _releaseBase = Uri.parse(
    'https://github.com/longpeng1413/mengren-kuaichuan/releases/download/'
    '$releaseTag/',
  );
  static const folderName = 'sensevoice-int8-2024-07-17';
  static const qwenFolderName = 'qwen3-asr-0.6b-int8-2026-03-25';
  static const qwenArchiveName =
      'sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2';
  static final Uri qwenArchiveUrl = Uri.parse(
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/'
    '$qwenArchiveName',
  );
  static const int qwenArchiveSize = 878702423;
  static const String qwenArchiveSha256 =
      '393f8a14e2f5fb96746aaab342997a40641001fbd5bf9592a080a8329178ee96';

  static const qwenDefaultRequiredMinSizes = <String, int>{
    'conv_frontend.onnx': 100 * 1024,
    'encoder.int8.onnx': 50 * 1024 * 1024,
    'decoder.int8.onnx': 100 * 1024 * 1024,
    'tokenizer/vocab.json': 100 * 1024,
    'tokenizer/merges.txt': 100 * 1024,
    'tokenizer/tokenizer_config.json': 256,
  };

  static const githubMirrors = <String>[
    'https://cdn.gh-proxy.org/',
    'https://gh-proxy.org/',
    'https://hk.gh-proxy.org/',
    'https://edgeone.gh-proxy.org/',
  ];

  static const _verifiedMarker = '.verified';

  /// A partial download older than this is not resumed but removed.
  static const partialRetention = Duration(days: 7);

  static const defaultFiles = [
    SpeechModelFile(
      'model.int8.onnx',
      239233841,
      'c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51',
    ),
    SpeechModelFile(
      'tokens.txt',
      315894,
      'f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc',
    ),
  ];

  /// Download size of the currently selected model.
  static int get totalBytes => instance.downloadBytesFor(instance.currentKind);

  final List<SpeechModelFile> files;
  final Directory? _fixedRoot;
  final Future<HttpClient> Function()? _downloadClient;
  final Uri _baseUrl;
  final SpeechModelKind? _fixedKind;
  final Uri _archiveUrl;
  final int _archiveSize;
  final String _archiveSha256;
  final Map<String, int> _qwenRequiredMinSizes;
  final List<(SpeechModelOrigin, Directory)>? _externalRootsOverride;
  final List<String>? _mirrorPrefixesOverride;
  final Duration _slowCheckWindow;
  final int _minMirrorSpeedBytesPerSec;

  SpeechModelKind _currentKind = SpeechModelKind.defaultForPlatform();
  String _userHotwords = '';
  bool _useQingjianHotwords = true;
  bool _downloading = false;
  final Map<String, bool> _verifiedExternalCache = {};

  SpeechModelKind get currentKind => _fixedKind ?? _currentKind;
  String get userHotwords => _userHotwords;
  bool get useQingjianHotwords => _useQingjianHotwords;
  bool get isDownloading => _downloading;

  void applySettings(AppSettings settings) {
    final nextKind = settings.effectiveSpeechModel;
    final kindChanged = _currentKind != nextKind;
    _currentKind = nextKind;
    _userHotwords = settings.speechHotwords;
    _useQingjianHotwords = settings.useQingjianHotwords;
    if (kindChanged) {
      unawaited(SpeechRecognizerService.instance.switchModelIfNeeded(nextKind));
    }
  }

  int downloadBytesFor(SpeechModelKind kind) {
    return switch (kind) {
      SpeechModelKind.qwen3Asr => _archiveSize,
      SpeechModelKind.senseVoice =>
        files.fold<int>(0, (sum, file) => sum + file.size),
    };
  }

  Future<Directory> _root() async {
    final fixed = _fixedRoot;
    if (fixed != null) return fixed;
    final base = await getApplicationSupportDirectory();
    return Directory(p.join(base.path, 'asr_model'));
  }

  Future<Directory> ownDirectoryFor([SpeechModelKind? kind]) async {
    final target = kind ?? currentKind;
    return Directory(p.join((await _root()).path, target.folderName));
  }

  /// Backward-compatible directory getter (creates own folder if needed).
  Future<Directory> directory([SpeechModelKind? kind]) async {
    final dir = await ownDirectoryFor(kind);
    await dir.create(recursive: true);
    return dir;
  }

  Future<String> modelPath() async =>
      p.join((await directory(SpeechModelKind.senseVoice)).path, files[0].name);

  Future<String> tokensPath() async =>
      p.join((await directory(SpeechModelKind.senseVoice)).path, files[1].name);

  List<(SpeechModelOrigin, Directory)> _externalModelRoots() {
    final override = _externalRootsOverride;
    if (override != null) return override;
    if (!Platform.isWindows || Platform.environment.containsKey('FLUTTER_TEST')) {
      return const [];
    }
    final roots = <(SpeechModelOrigin, Directory)>[];
    final appData = Platform.environment['APPDATA'];
    if (appData != null && appData.trim().isNotEmpty) {
      roots.add((
        SpeechModelOrigin.qingjian,
        Directory(p.join(appData, 'Qingjian', 'voice-model')),
      ));
    }
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.trim().isNotEmpty) {
      roots.add((
        SpeechModelOrigin.mengrenLearning,
        Directory(p.join(localAppData, '猛人学习', '本机识别模型')),
      ));
    }
    return roots;
  }

  Future<bool> _isOwnDirValid(Directory folder, SpeechModelKind kind) async {
    try {
      if (!await folder.exists()) return false;
      if (!await File(p.join(folder.path, _verifiedMarker)).exists()) {
        return false;
      }
      return await switch (kind) {
        SpeechModelKind.senseVoice => _checkSenseVoiceFiles(folder),
        SpeechModelKind.qwen3Asr => _checkQwenFiles(folder),
      };
    } catch (_) {
      return false;
    }
  }

  Future<bool> _isExternalDirValid(
    Directory folder,
    SpeechModelKind kind,
  ) async {
    try {
      if (!await folder.exists()) return false;
      if (kind == SpeechModelKind.qwen3Asr) {
        return await _checkQwenFiles(folder);
      }
      if (!await _checkSenseVoiceFiles(folder)) {
        _verifiedExternalCache.remove(folder.path);
        return false;
      }
      if (_verifiedExternalCache[folder.path] == true) return true;
      if (await File(p.join(folder.path, _verifiedMarker)).exists()) {
        _verifiedExternalCache[folder.path] = true;
        return true;
      }
      // Read-only SHA-256 verification for external SenseVoice without writing .verified.
      for (final file in files) {
        final local = File(p.join(folder.path, file.name));
        final digest = await sha256.bind(local.openRead()).first;
        if (digest.toString() != file.sha256) {
          _verifiedExternalCache[folder.path] = false;
          return false;
        }
      }
      _verifiedExternalCache[folder.path] = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _checkSenseVoiceFiles(Directory folder) async {
    for (final file in files) {
      final local = File(p.join(folder.path, file.name));
      if (!await local.exists() || await local.length() != file.size) {
        return false;
      }
    }
    return true;
  }

  Future<bool> _checkQwenFiles(Directory folder) async {
    for (final entry in _qwenRequiredMinSizes.entries) {
      final local = File(p.joinAll([folder.path, ...entry.key.split('/')]));
      if (!await local.exists() || await local.length() < entry.value) {
        return false;
      }
    }
    return true;
  }

  Future<int> _dirBytes(Directory dir) async {
    if (!await dir.exists()) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(recursive: true)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  Future<SpeechModelStatus> statusFor([SpeechModelKind? kind]) async {
    final target = kind ?? currentKind;
    final ownDir = await ownDirectoryFor(target);
    final ownBytes = await _dirBytes(ownDir);
    if (await _isOwnDirValid(ownDir, target)) {
      return SpeechModelStatus(
        kind: target,
        origin: SpeechModelOrigin.own,
        activeDirectory: ownDir,
        ownBytes: ownBytes,
      );
    }
    for (final (origin, extRoot) in _externalModelRoots()) {
      final candidate = Directory(p.join(extRoot.path, target.folderName));
      if (await _isExternalDirValid(candidate, target)) {
        return SpeechModelStatus(
          kind: target,
          origin: origin,
          activeDirectory: candidate,
          ownBytes: ownBytes,
        );
      }
    }
    return SpeechModelStatus(
      kind: target,
      origin: SpeechModelOrigin.none,
      activeDirectory: null,
      ownBytes: ownBytes,
    );
  }

  Future<bool> isInstalled([SpeechModelKind? kind]) async {
    final status = await statusFor(kind);
    return status.isReady;
  }

  /// Bytes on disk in this app's own `asr_model` directory (never counts external shared models).
  Future<int> size([SpeechModelKind? kind]) async {
    if (kind != null) {
      return _dirBytes(await ownDirectoryFor(kind));
    }
    final root = await _root();
    return _dirBytes(root);
  }

  /// Deletes only this app's own copy of [kind] (never touches the other tier or external dirs).
  Future<void> delete([SpeechModelKind? kind]) async {
    if (_downloading) throw const SpeechException('模型正在下载，请先取消下载');
    final target = kind ?? currentKind;
    final dir = await ownDirectoryFor(target);
    if (!await dir.exists()) return;
    if (SpeechRecognizerService.instance.isUsingDirectory(dir.path)) {
      await SpeechRecognizerService.instance.shutdown();
      // The worker may still hold the files open for a moment on Windows.
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await dir.delete(recursive: true);
    final root = await _root();
    if (await root.exists()) {
      try {
        if (await root.list().isEmpty) await root.delete();
      } catch (_) {}
    }
  }

  /// At startup: drops stale partial downloads and unknown legacy folders.
  /// Both Qwen3-ASR and SenseVoice folders are preserved.
  Future<void> cleanup({DateTime? now}) async {
    if (_downloading) return;
    final root = await _root();
    if (!await root.exists()) return;
    final cutoff = (now ?? DateTime.now()).subtract(partialRetention);
    final knownFolders = {
      for (final kind in SpeechModelKind.values) kind.folderName,
    };
    await for (final entity in root.list()) {
      try {
        if (entity is Directory &&
            !knownFolders.contains(p.basename(entity.path))) {
          await entity.delete(recursive: true);
        }
      } catch (_) {}
    }
    for (final folderName in knownFolders) {
      final folder = Directory(p.join(root.path, folderName));
      if (!await folder.exists()) continue;
      await for (final entity in folder.list()) {
        if (entity is! File) continue;
        final isStaleTemp =
            entity.path.endsWith('.part') || entity.path.endsWith('.tar.tmp');
        if (!isStaleTemp) continue;
        try {
          if ((await entity.stat()).modified.isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    }
  }

  /// Downloads missing files for [kind] (resuming partials and auto-switching
  /// mirrors on slow routes), verifies SHA-256, and marks ready.
  Future<void> download({
    SpeechModelKind? kind,
    void Function(int received, int total)? onProgress,
    SpeechDownloadToken? token,
  }) async {
    if (_downloading) throw const SpeechException('模型已经在下载');
    final targetKind = kind ?? currentKind;
    _downloading = true;
    final diagnostics = DiagnosticLogService.instance;
    try {
      if (await isInstalled(targetKind)) return;
      final folder = await directory(targetKind);
      final marker = File(p.join(folder.path, _verifiedMarker));
      if (await marker.exists()) await marker.delete();
      await diagnostics.log(
        'speech_model_download_started model=${targetKind.id}',
      );

      if (targetKind == SpeechModelKind.qwen3Asr) {
        await _downloadAndExtractQwen(
          folder,
          onProgress: onProgress,
          token: token,
        );
      } else {
        await _downloadSenseVoice(
          folder,
          onProgress: onProgress,
          token: token,
        );
      }

      await File(p.join(folder.path, _verifiedMarker)).writeAsString('ok');
      await diagnostics.log(
        'speech_model_download_verified model=${targetKind.id}',
      );
    } on SpeechDownloadCancelled {
      await diagnostics.log('speech_model_download_cancelled');
      rethrow;
    } catch (error) {
      await diagnostics.log('speech_model_download_failed', error: error);
      rethrow;
    } finally {
      _downloading = false;
    }
  }

  Future<void> _downloadSenseVoice(
    Directory folder, {
    void Function(int received, int total)? onProgress,
    SpeechDownloadToken? token,
  }) async {
    final total = downloadBytesFor(SpeechModelKind.senseVoice);
    var done = 0;
    for (final file in files) {
      final target = File(p.join(folder.path, file.name));
      if (await target.exists() && await target.length() == file.size) {
        done += file.size;
        onProgress?.call(done, total);
        continue;
      }
      final base = done;
      await _downloadFileWithMirrors(
        _baseUrl.resolve(file.name),
        file.size,
        file.sha256,
        target,
        token: token,
        onBytes: (bytes) => onProgress?.call(base + bytes, total),
      );
      done += file.size;
    }
  }

  Future<void> _downloadAndExtractQwen(
    Directory folder, {
    void Function(int received, int total)? onProgress,
    SpeechDownloadToken? token,
  }) async {
    final archiveTarget = File(p.join(folder.path, qwenArchiveName));
    await _downloadFileWithMirrors(
      _archiveUrl,
      _archiveSize,
      _archiveSha256,
      archiveTarget,
      token: token,
      onBytes: (bytes) => onProgress?.call(bytes, _archiveSize),
    );
    if (token?.isCancelled ?? false) throw const SpeechDownloadCancelled();
    token?.stage.value = '正在解压模型文件，请稍候…';
    final requiredKeys = _qwenRequiredMinSizes.keys.toSet();
    final destPath = folder.path;
    final archivePath = archiveTarget.path;
    try {
      await Isolate.run(
        () => extractTarBz2RequiredFiles(archivePath, destPath, requiredKeys),
      );
      if (!await _checkQwenFiles(folder)) {
        throw const SpeechException('解压后的模型文件不完整，请重试');
      }
    } finally {
      if (await archiveTarget.exists()) {
        try {
          await archiveTarget.delete();
        } catch (_) {}
      }
      token?.stage.value = null;
    }
  }

  Future<List<({Uri uri, Future<HttpClient> Function() makeClient})>>
  _buildRoutes(Uri originalUrl) async {
    final customClient = _downloadClient;
    if (customClient != null) {
      final prefixes = _mirrorPrefixesOverride ?? const [];
      if (prefixes.isNotEmpty) {
        return [
          for (final prefix in prefixes)
            (uri: Uri.parse('$prefix$originalUrl'), makeClient: customClient),
          (uri: originalUrl, makeClient: customClient),
        ];
      }
      return [(uri: originalUrl, makeClient: customClient)];
    }

    final updateSvc = AppUpdateService.instance;
    final proxy = await updateSvc.detectSystemProxy();
    final routes = <({Uri uri, Future<HttpClient> Function() makeClient})>[];
    if (proxy != null && proxy.isNotEmpty) {
      routes.add((
        uri: originalUrl,
        makeClient: updateSvc.createDownloadClient,
      ));
    }
    if (originalUrl.toString().startsWith('https://github.com/')) {
      for (final mirror in githubMirrors) {
        routes.add((
          uri: Uri.parse('$mirror$originalUrl'),
          makeClient: updateSvc.createDirectDownloadClient,
        ));
      }
    }
    routes.add((
      uri: originalUrl,
      makeClient: updateSvc.createDirectDownloadClient,
    ));
    return routes;
  }

  Future<void> _downloadFileWithMirrors(
    Uri url,
    int expectedSize,
    String expectedSha256,
    File target, {
    required void Function(int bytes) onBytes,
    SpeechDownloadToken? token,
  }) async {
    final partial = File('${target.path}.part');
    if (await partial.exists() && await partial.length() > expectedSize) {
      await partial.delete();
    }
    final routes = await _buildRoutes(url);
    Object? lastError;

    for (var i = 0; i < routes.length; i++) {
      if (token?.isCancelled ?? false) throw const SpeechDownloadCancelled();
      final currentLen = await partial.exists() ? await partial.length() : 0;
      if (currentLen == expectedSize) break;
      final route = routes[i];
      final allowSlowSwitch = i + 1 < routes.length;
      try {
        await _downloadRouteOnce(
          route.uri,
          route.makeClient,
          expectedSize,
          partial,
          onBytes: onBytes,
          token: token,
          allowSlowSwitch: allowSlowSwitch,
        );
        lastError = null;
        break;
      } on SpeechDownloadCancelled {
        rethrow;
      } on _SwitchRouteException catch (e) {
        lastError = SpeechException(e.reason);
        await DiagnosticLogService.instance.log(
          'speech_model_route_slow_switch host=${route.uri.host}',
        );
      } on SocketException catch (e) {
        if (token?.isCancelled ?? false) throw const SpeechDownloadCancelled();
        lastError = SpeechException(
          '无法连接下载源（${e.message}）；国内网络可稍后重试或检查代理',
        );
      } on HttpException catch (e) {
        if (token?.isCancelled ?? false) throw const SpeechDownloadCancelled();
        lastError = SpeechException('下载中断（${e.message}）；再试一次会从断点继续');
      } catch (e) {
        if (token?.isCancelled ?? false) throw const SpeechDownloadCancelled();
        lastError = e;
      }
    }

    final finalLen = await partial.exists() ? await partial.length() : 0;
    if (finalLen != expectedSize) {
      if (lastError is SpeechException) throw lastError;
      if (lastError != null) throw SpeechException('下载未完成：$lastError');
      throw const SpeechException('下载不完整，请重试（会从断点继续）');
    }

    token?.stage.value = '正在核对模型完整性…';
    final digest = await sha256.bind(partial.openRead()).first;
    token?.stage.value = null;
    if (digest.toString() != expectedSha256) {
      await partial.delete();
      throw const SpeechException('模型文件校验失败，已删除，请重新下载');
    }
    if (await target.exists()) await target.delete();
    await partial.rename(target.path);
  }

  Future<void> _downloadRouteOnce(
    Uri uri,
    Future<HttpClient> Function() makeClient,
    int expectedSize,
    File partial, {
    required void Function(int bytes) onBytes,
    SpeechDownloadToken? token,
    required bool allowSlowSwitch,
  }) async {
    var offset = await partial.exists() ? await partial.length() : 0;
    if (offset > expectedSize) {
      await partial.delete();
      offset = 0;
    }
    if (offset == expectedSize) {
      onBytes(offset);
      return;
    }
    final client = await makeClient();
    token?._client = client;
    try {
      if (token?.isCancelled ?? false) throw const SpeechDownloadCancelled();
      final request = await client.getUrl(uri);
      if (offset > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      }
      final response = await request.close();
      if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          offset == expectedSize) {
        await response.drain<void>();
        onBytes(offset);
        return;
      }
      if (response.statusCode == HttpStatus.ok) {
        offset = 0; // Server ignored Range: start over cleanly.
      } else if (response.statusCode != HttpStatus.partialContent) {
        await response.drain<void>();
        throw SpeechException('下载失败（HTTP ${response.statusCode}）');
      }

      final sink = partial.openWrite(
        mode: offset == 0 ? FileMode.writeOnly : FileMode.append,
      );
      var received = offset;
      var windowBytes = 0;
      var windowStarted = DateTime.now();
      onBytes(received);
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 30),
          onTimeout: (events) => events.addError(
            const SpeechException('下载 30 秒没有进展，正在尝试切换线路或请检查网络'),
          ),
        )) {
          if (token?.isCancelled ?? false) {
            throw const SpeechDownloadCancelled();
          }
          if (received + chunk.length > expectedSize) {
            throw const SpeechException('下载数据超过预期大小，已停止');
          }
          sink.add(chunk);
          received += chunk.length;
          windowBytes += chunk.length;
          onBytes(received);

          if (allowSlowSwitch) {
            final elapsedMs = DateTime.now()
                .difference(windowStarted)
                .inMilliseconds;
            if (elapsedMs >= _slowCheckWindow.inMilliseconds) {
              final speedBps = (windowBytes * 1000 / elapsedMs).round();
              windowStarted = DateTime.now();
              windowBytes = 0;
              if (speedBps < _minMirrorSpeedBytesPerSec) {
                throw _SwitchRouteException(
                  '当前镜像较慢（${(speedBps / 1024).round()} KB/s），已切换线路',
                );
              }
            }
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } finally {
      token?._client = null;
      client.close(force: true);
    }
  }
}

/// Runs the recognizer in a background isolate so the UI stays smooth. The
/// model is loaded once and released after [idleTimeout].
class SpeechRecognizerService {
  SpeechRecognizerService({
    SpeechModel? model,
    this.libraryDirectory,
    QingjianLexiconReader? lexiconReader,
  }) : _model = model, // ignore: prefer_initializing_formals
       _lexiconReader = lexiconReader ?? const QingjianLexiconReader();

  static final SpeechRecognizerService instance = SpeechRecognizerService();

  final SpeechModel? _model;
  final QingjianLexiconReader _lexiconReader;

  /// Tests only: where sherpa-onnx-c-api.dll / onnxruntime.dll live. The app
  /// itself loads them from its own folder.
  final String? libraryDirectory;

  SpeechModel get model => _model ?? SpeechModel.instance;
  static const idleTimeout = Duration(minutes: 3);

  Isolate? _isolate;
  SendPort? _worker;
  Future<void>? _starting;
  Timer? _idle;
  Future<void> _queue = Future.value();
  SpeechModelKind? _loadedKind;
  String? _loadedDir;

  bool isUsingDirectory(String dirPath) =>
      _worker != null && _loadedDir == dirPath;

  Future<void> switchModelIfNeeded(SpeechModelKind nextKind) async {
    if (_worker != null && _loadedKind != nextKind) {
      await shutdown();
    }
  }

  Future<String> transcribe(String wavPath) {
    final result = _queue.then((_) => _transcribe(wavPath));
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<String> _transcribe(String wavPath) async {
    _idle?.cancel();
    final targetKind = model.currentKind;
    final status = await model.statusFor(targetKind);
    if (!status.isReady || status.activeDirectory == null) {
      throw SpeechException('还没有下载 ${targetKind.shortLabel} 语音识别模型');
    }
    final activeDir = status.activeDirectory!.path;
    if (_worker != null &&
        (_loadedKind != targetKind || _loadedDir != activeDir)) {
      await shutdown();
    }
    await (_starting ??= _start(targetKind, activeDir));

    var hotwords = const <String>[];
    if (targetKind.supportsHotwords) {
      var qingjianWords = const <String>[];
      if (model.useQingjianHotwords) {
        final snapshot = await _lexiconReader.load();
        qingjianWords = snapshot.hotwords;
      }
      hotwords = prepareHotwords(
        userHotwords: model.userHotwords,
        extraHotwords: qingjianWords,
      );
      if (hotwords.isNotEmpty) {
        unawaited(
          DiagnosticLogService.instance.log(
            'speech_hotwords_applied count=${hotwords.length}',
          ),
        );
      }
    }

    final reply = ReceivePort();
    _worker!.send([wavPath, hotwords, reply.sendPort]);
    final result = await reply.first;
    reply.close();
    _idle = Timer(idleTimeout, () => unawaited(shutdown()));
    if (result is String) return result.trim();
    throw SpeechException('识别失败：$result');
  }

  Future<void> _start(SpeechModelKind kind, String modelDir) async {
    final ready = ReceivePort();
    final procs = Platform.numberOfProcessors;
    final threads = kind == SpeechModelKind.qwen3Asr
        ? (procs >= 8 ? (procs ~/ 2).clamp(1, 6) : procs.clamp(1, 4))
        : procs.clamp(1, 4);
    try {
      _isolate = await Isolate.spawn(_speechWorker, [
        ready.sendPort,
        kind.id,
        modelDir,
        threads,
        libraryDirectory,
      ], debugName: 'speech-recognizer');
      final first = await ready.first.timeout(const Duration(seconds: 90));
      if (first is! SendPort) {
        throw SpeechException('识别引擎启动失败：$first');
      }
      _worker = first;
      _loadedKind = kind;
      _loadedDir = modelDir;
      await DiagnosticLogService.instance.log(
        'speech_worker_started model=${kind.id} threads=$threads',
      );
    } catch (error) {
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      _starting = null;
      _loadedKind = null;
      _loadedDir = null;
      await DiagnosticLogService.instance.log(
        'speech_worker_start_failed',
        error: error,
      );
      rethrow;
    } finally {
      ready.close();
    }
  }

  Future<void> shutdown() async {
    _idle?.cancel();
    _worker?.send('stop');
    _worker = null;
    _loadedKind = null;
    _loadedDir = null;
    final isolate = _isolate;
    _isolate = null;
    _starting = null;
    if (isolate != null) {
      // The worker frees the recognizer on 'stop'; give it a moment.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      isolate.kill();
    }
  }
}

void _speechWorker(List<Object?> arguments) {
  final main = arguments[0]! as SendPort;
  final kindId = arguments[1]! as String;
  final modelDir = arguments[2]! as String;
  final threads = arguments[3]! as int;
  final library = arguments.length > 4 ? arguments[4] as String? : null;
  final isQwen = kindId == SpeechModelKind.qwen3Asr.id;

  final sherpa.OfflineRecognizer recognizer;
  try {
    if (Platform.isWindows) {
      // Windows 11 ships an older onnxruntime.dll in System32; make sure the
      // one next to the program (or the given test folder) is used.
      final folder = library ?? p.dirname(Platform.resolvedExecutable);
      final bundled = File(p.join(folder, 'onnxruntime.dll'));
      if (bundled.existsSync()) DynamicLibrary.open(bundled.path);
    }
    sherpa.initBindings(library);

    if (isQwen) {
      recognizer = sherpa.OfflineRecognizer(
        sherpa.OfflineRecognizerConfig(
          model: sherpa.OfflineModelConfig(
            qwen3Asr: sherpa.OfflineQwen3AsrModelConfig(
              convFrontend: p.join(modelDir, 'conv_frontend.onnx'),
              encoder: p.join(modelDir, 'encoder.int8.onnx'),
              decoder: p.join(modelDir, 'decoder.int8.onnx'),
              tokenizer: p.join(modelDir, 'tokenizer'),
              maxTotalLen: 1024,
              maxNewTokens: 256,
              temperature: 1e-6,
              topP: 0.8,
              seed: 42,
            ),
            tokens: '',
            numThreads: threads,
            provider: 'cpu',
            debug: false,
          ),
        ),
      );
    } else {
      recognizer = sherpa.OfflineRecognizer(
        sherpa.OfflineRecognizerConfig(
          model: sherpa.OfflineModelConfig(
            senseVoice: sherpa.OfflineSenseVoiceModelConfig(
              model: p.join(modelDir, 'model.int8.onnx'),
              useInverseTextNormalization: true,
            ),
            tokens: p.join(modelDir, 'tokens.txt'),
            numThreads: threads,
            debug: false,
          ),
        ),
      );
    }
  } catch (error) {
    main.send('$error');
    return;
  }

  final port = ReceivePort();
  main.send(port.sendPort);
  port.listen((message) {
    if (message == 'stop') {
      recognizer.free();
      port.close();
      return;
    }
    final request = message as List<Object?>;
    final wavPath = request[0]! as String;
    final hotwords = (request[1]! as List).cast<String>();
    final reply = request[2]! as SendPort;
    try {
      final wave = sherpa.readWave(wavPath);
      if (wave.samples.isEmpty || wave.sampleRate <= 0) {
        reply.send('');
        return;
      }
      final segments = splitAudioOnQuietPoints(
        wave.samples,
        wave.sampleRate,
        minCutSeconds: isQwen ? 6 : 10,
        maxSegmentSeconds: isQwen ? 15 : 20,
      );
      final hotwordsCsv = hotwords.join(',');
      var combined = '';
      for (final seg in segments) {
        if (isQwen && !hasSpeechSamples(seg, wave.sampleRate)) {
          continue;
        }
        final inputSamples =
            isQwen ? normalizeLowGainSamples(seg) : seg;
        final stream = recognizer.createStream();
        String segText;
        try {
          if (isQwen && hotwordsCsv.isNotEmpty) {
            stream.setOption(key: 'hotwords', value: hotwordsCsv);
          }
          stream.acceptWaveform(
            samples: inputSamples,
            sampleRate: wave.sampleRate,
          );
          recognizer.decode(stream);
          segText = recognizer.getResult(stream).text.trim();
        } finally {
          stream.free();
        }
        if (isQwen &&
            hotwords.isNotEmpty &&
            isHotwordEcho(segText, seg.length / wave.sampleRate, hotwords)) {
          continue;
        }
        combined = joinRecognizedSegments(combined, segText);
      }
      reply.send(combined);
    } catch (error) {
      reply.send(['$error']);
    }
  });
}

/// What the chat page needs from speech recognition; tests pass a fake.
abstract class SpeechEngine {
  Future<bool> isModelInstalled();

  Future<void> downloadModel({
    void Function(int received, int total)? onProgress,
    SpeechDownloadToken? token,
  });

  Future<String> transcribe(String wavPath);
}

class PlatformSpeechEngine implements SpeechEngine {
  const PlatformSpeechEngine();

  @override
  Future<bool> isModelInstalled() => SpeechModel.instance.isInstalled();

  @override
  Future<void> downloadModel({
    void Function(int received, int total)? onProgress,
    SpeechDownloadToken? token,
  }) => SpeechModel.instance.download(onProgress: onProgress, token: token);

  @override
  Future<String> transcribe(String wavPath) =>
      SpeechRecognizerService.instance.transcribe(wavPath);
}
