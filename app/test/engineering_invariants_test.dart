import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/app_version.dart';
import 'package:lan_transfer/src/update/windows_update_script.dart';
import 'package:lan_transfer/src/voice/voice_store.dart';
import 'package:path/path.dart' as p;

Directory _resolveAppRoot() {
  final current = Directory.current.absolute;
  if (File(p.join(current.path, 'pubspec.yaml')).existsSync() &&
      Directory(p.join(current.path, 'windows', 'runner')).existsSync()) {
    return current;
  }
  final childApp = Directory(p.join(current.path, 'app'));
  if (File(p.join(childApp.path, 'pubspec.yaml')).existsSync() &&
      Directory(p.join(childApp.path, 'windows', 'runner')).existsSync()) {
    return childApp;
  }
  throw StateError('Unable to locate app/ root from ${current.path}');
}

Directory _resolveRepoRoot(Directory appRoot) => appRoot.parent;

String _unescapeCppWideString(String raw) {
  return raw.replaceAllMapped(
    RegExp(r'\\u([0-9a-fA-F]{4})|\\U([0-9a-fA-F]{8})|\\\\|\\"|\\n|\\r|\\t'),
    (match) {
      final hex4 = match.group(1);
      if (hex4 != null) {
        return String.fromCharCode(int.parse(hex4, radix: 16));
      }
      final hex8 = match.group(2);
      if (hex8 != null) {
        return String.fromCharCode(int.parse(hex8, radix: 16));
      }
      return switch (match.group(0)) {
        r'\\' => r'\',
        r'\"' => '"',
        r'\n' => '\n',
        r'\r' => '\r',
        r'\t' => '\t',
        final other => other!,
      };
    },
  );
}

String _extractCppWideConstant(String mainCppSource, String name) {
  final pattern = RegExp(
    'constexpr\\s+wchar_t\\s+${RegExp.escape(name)}\\s*\\[\\s*\\]\\s*=\\s*L"([^"]*)"\\s*;',
    multiLine: true,
  );
  final match = pattern.firstMatch(mainCppSource);
  if (match == null) {
    throw StateError('Missing constexpr wchar_t $name[] in main.cpp');
  }
  return _unescapeCppWideString(match.group(1)!);
}

void main() {
  late Directory appRoot;
  late Directory repoRoot;

  setUpAll(() {
    appRoot = _resolveAppRoot();
    repoRoot = _resolveRepoRoot(appRoot);
  });

  group('1. ASCII-only C++ runner & PowerShell update script invariants', () {
    test(
      'every .cpp and .h file under app/windows/runner/ is pure ASCII (< 128)',
      () {
        final runnerDir = Directory(p.join(appRoot.path, 'windows', 'runner'));
        expect(runnerDir.existsSync(), isTrue);

        final sourceFiles = runnerDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) {
              final ext = p.extension(file.path).toLowerCase();
              return ext == '.cpp' || ext == '.h';
            })
            .toList();

        expect(
          sourceFiles.length,
          greaterThanOrEqualTo(10),
          reason: 'Expected C++ runner sources under app/windows/runner/',
        );

        final violations = <String>[];
        for (final file in sourceFiles) {
          final bytes = file.readAsBytesSync();
          for (var i = 0; i < bytes.length; i++) {
            if (bytes[i] >= 128) {
              final rel = p.relative(file.path, from: appRoot.path);
              violations.add('$rel byteOffset=$i value=0x${bytes[i].toRadixString(16)}');
              break;
            }
          }
        }
        expect(
          violations,
          isEmpty,
          reason:
              'MSVC /W4 /WX without /utf-8 fails with C4819 on non-ASCII bytes: $violations',
        );
      },
    );

    test(
      'windowsUpdateScript is pure ASCII (< 128) and update/*.dart has 0 ProcessStartMode.detached',
      () {
        expect(windowsUpdateScript, isNotEmpty);
        for (var i = 0; i < windowsUpdateScript.codeUnits.length; i++) {
          final unit = windowsUpdateScript.codeUnits[i];
          expect(
            unit,
            lessThan(128),
            reason:
                'PowerShell 5.1 reads non-BOM script using system codepage; non-ASCII codeUnit $unit at $i',
          );
        }

        final scriptFile = File(
          p.join(appRoot.path, 'lib', 'src', 'update', 'windows_update_script.dart'),
        );
        final scriptFileBytes = scriptFile.readAsBytesSync();
        for (var i = 0; i < scriptFileBytes.length; i++) {
          expect(
            scriptFileBytes[i],
            lessThan(128),
            reason: 'windows_update_script.dart must remain pure ASCII at byte $i',
          );
        }

        final updateDir = Directory(
          p.join(appRoot.path, 'lib', 'src', 'update'),
        );
        final dartFiles = updateDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => p.extension(file.path).toLowerCase() == '.dart')
            .toList();
        expect(dartFiles.length, greaterThanOrEqualTo(4));

        final detachedHits = <String>[];
        for (final file in dartFiles) {
          final content = file.readAsStringSync();
          if (content.contains('ProcessStartMode.detached')) {
            detachedHits.add(p.relative(file.path, from: appRoot.path));
          }
        }
        expect(
          detachedHits,
          isEmpty,
          reason:
              'PowerShell 5.1 exits immediately without console in detached mode: $detachedHits',
        );
      },
    );
  });

  group('2. Version triad consistency & Windows single-instance window contract', () {
    test(
      'pubspec.yaml, app_version.dart, and main.cpp window constants strictly align',
      () {
        final pubspecText = File(
          p.join(appRoot.path, 'pubspec.yaml'),
        ).readAsStringSync();
        final pubspecMatch = RegExp(
          r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$',
          multiLine: true,
        ).firstMatch(pubspecText);
        expect(
          pubspecMatch,
          isNotNull,
          reason: 'pubspec.yaml must declare version: X.Y.Z+N',
        );
        final pubspecVersion = pubspecMatch!.group(1)!;
        final pubspecBuild = int.parse(pubspecMatch.group(2)!);

        final appVersionSource = File(
          p.join(appRoot.path, 'lib', 'src', 'app_version.dart'),
        ).readAsStringSync();
        final sourceVersionMatch = RegExp(
          r"const\s+appVersion\s*=\s*'([^']+)'\s*;",
        ).firstMatch(appVersionSource);
        final sourceBuildMatch = RegExp(
          r'const\s+appBuildNumber\s*=\s*(\d+)\s*;',
        ).firstMatch(appVersionSource);
        expect(sourceVersionMatch?.group(1), pubspecVersion);
        expect(int.parse(sourceBuildMatch!.group(1)!), pubspecBuild);

        expect(appVersion, pubspecVersion);
        expect(appBuildNumber, pubspecBuild);

        final mainCpp = File(
          p.join(appRoot.path, 'windows', 'runner', 'main.cpp'),
        ).readAsStringSync();
        final windowTitle = _extractCppWideConstant(mainCpp, 'kWindowTitle');
        final windowTitlePrefix = _extractCppWideConstant(
          mainCpp,
          'kWindowTitlePrefix',
        );
        final viewerTitle = _extractCppWideConstant(mainCpp, 'kViewerTitle');
        final singleInstanceMutex = _extractCppWideConstant(
          mainCpp,
          'kSingleInstanceMutex',
        );
        final flutterWindowClassName = _extractCppWideConstant(
          mainCpp,
          'kFlutterWindowClassName',
        );

        expect(windowTitlePrefix, '猛人快传 v');
        expect(windowTitle, '猛人快传 v$appVersion');
        expect(windowTitle.startsWith(windowTitlePrefix), isTrue);
        expect(
          viewerTitle.startsWith(windowTitlePrefix),
          isFalse,
          reason:
              'Picture viewer child window must never match kWindowTitlePrefix ($viewerTitle)',
        );
        expect(singleInstanceMutex, r'Local\MengrenLanTransfer.SingleInstance');
        expect(flutterWindowClassName, 'FLUTTER_RUNNER_WIN32_WINDOW');
      },
    );
  });

  group('3. Windows storage identity immutability contract', () {
    test('Runner.rc preserves CompanyName and ProductName used by path_provider', () {
      final runnerRc = File(
        p.join(appRoot.path, 'windows', 'runner', 'Runner.rc'),
      ).readAsStringSync();
      expect(
        runnerRc,
        contains('VALUE "CompanyName", "com.personal.lantransfer"'),
      );
      expect(runnerRc, contains('VALUE "ProductName", "lan_transfer"'));
    });
  });

  group('4. Android APK size guard & non-exported component security contract', () {
    test(
      'build.gradle.kts preserves applicationId and excludes x86/x86_64 jniLibs',
      () {
        final gradleKts = File(
          p.join(appRoot.path, 'android', 'app', 'build.gradle.kts'),
        ).readAsStringSync();
        expect(
          gradleKts,
          contains('applicationId = "com.personal.lantransfer.lan_transfer"'),
        );

        final jniLibsBlock = RegExp(
          r'jniLibs\s*\{([\s\S]*?)\}',
        ).firstMatch(gradleKts);
        expect(
          jniLibsBlock,
          isNotNull,
          reason: 'packaging.jniLibs block must exist in build.gradle.kts',
        );
        final jniBody = jniLibsBlock!.group(1)!;
        expect(jniBody, contains('"lib/x86_64/**"'));
        expect(jniBody, contains('"lib/x86/**"'));
      },
    );

    test(
      'AndroidManifest.xml explicitly marks internal receiver, provider, and service exported="false"',
      () {
        final manifest = File(
          p.join(
            appRoot.path,
            'android',
            'app',
            'src',
            'main',
            'AndroidManifest.xml',
          ),
        ).readAsStringSync();

        void expectNotExported(String tagName, String androidName) {
          final tagPattern = RegExp(
            '<$tagName\\b[^>]*android:name="${RegExp.escape(androidName)}"[^>]*>',
            multiLine: true,
          );
          final match = tagPattern.firstMatch(manifest);
          expect(
            match,
            isNotNull,
            reason: 'Expected <$tagName android:name="$androidName"> in AndroidManifest.xml',
          );
          expect(
            match!.group(0)!,
            contains('android:exported="false"'),
            reason: '$androidName must explicitly declare android:exported="false"',
          );
        }

        expectNotExported('receiver', '.UpdateInstallReceiver');
        expectNotExported('provider', '.ClipboardFileProvider');
        expectNotExported('service', '.BackgroundReceiveService');
      },
    );
  });

  group('5. Voice .wav recording extension & zero sync disk I/O in UI hot paths', () {
    test(
      'temporary and finalized voice recording paths always use .wav extension',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'mengren_invariant_voice_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final store = VoiceStore.forDirectory(tempDir);
        final startedAt = DateTime.utc(2026, 12, 16, 8, 30, 0);
        final recordingFile = await store.newRecordingFile(startedAt);
        expect(p.extension(recordingFile.path).toLowerCase(), '.wav');
        expect(recordingFile.path.endsWith('.recording'), isFalse);
        expect(p.extension(voiceFileName(startedAt, 12)).toLowerCase(), '.wav');

        final voiceStoreSource = File(
          p.join(appRoot.path, 'lib', 'src', 'voice', 'voice_store.dart'),
        ).readAsStringSync();
        expect(
          voiceStoreSource,
          contains(r"'$recordingPrefix$stamp.wav'"),
          reason:
              'Windows Media Foundation fails with 0xC00D36D5 if recording temp path does not end with .wav',
        );
      },
    );

    test(
      'chat/, ui/, and image_edit/ (except local_file_probe_cache.dart) have 0 .existsSync( or .lengthSync( calls',
      () {
        final targetDirs = ['chat', 'ui', 'image_edit']
            .map((dir) => Directory(p.join(appRoot.path, 'lib', 'src', dir)))
            .toList();

        var scannedFiles = 0;
        final violations = <String>[];
        final syncIoPattern = RegExp(r'\.(existsSync|lengthSync)\s*\(');

        for (final dir in targetDirs) {
          expect(dir.existsSync(), isTrue, reason: 'Missing ${dir.path}');
          final files = dir
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => p.extension(file.path).toLowerCase() == '.dart');
          for (final file in files) {
            if (p.basename(file.path) == 'local_file_probe_cache.dart') {
              continue;
            }
            scannedFiles++;
            final lines = file.readAsLinesSync();
            for (var i = 0; i < lines.length; i++) {
              final trimmed = lines[i].trimLeft();
              if (trimmed.startsWith('//')) continue;
              if (syncIoPattern.hasMatch(lines[i])) {
                final rel = p.relative(file.path, from: appRoot.path);
                violations.add('$rel:${i + 1}: ${lines[i].trim()}');
              }
            }
          }
        }

        expect(scannedFiles, greaterThanOrEqualTo(15));
        expect(
          violations,
          isEmpty,
          reason:
              'Synchronous disk I/O in UI hot paths causes frame drops; use LocalFileProbeCache: $violations',
        );
      },
    );
  });

  group('6. AI context anti-bloat byte budget contract', () {
    test('root AGENTS.md <= 6000 bytes and AI_HANDOFF.md <= 2500 bytes (UTF-8)', () {
      final agentsFile = File(p.join(repoRoot.path, 'AGENTS.md'));
      final handoffFile = File(p.join(repoRoot.path, 'AI_HANDOFF.md'));
      expect(agentsFile.existsSync(), isTrue);
      expect(handoffFile.existsSync(), isTrue);

      final agentsBytes = agentsFile.readAsBytesSync().length;
      final handoffBytes = handoffFile.readAsBytesSync().length;

      expect(agentsBytes, greaterThan(500));
      expect(
        agentsBytes,
        lessThanOrEqualTo(6000),
        reason:
            'AGENTS.md is $agentsBytes bytes (budget <= 6000). Move release history to CHANGELOG.md / docs/archive/.',
      );

      expect(handoffBytes, greaterThan(300));
      expect(
        handoffBytes,
        lessThanOrEqualTo(2500),
        reason:
            'AI_HANDOFF.md is $handoffBytes bytes (budget <= 2500). Keep only active entry pointers and architecture constraints.',
      );
    });
  });
}
