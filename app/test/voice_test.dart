import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/chat/chat_message.dart';
import 'package:lan_transfer/src/chat/chat_page.dart';
import 'package:lan_transfer/src/chat/chat_quote.dart';
import 'package:lan_transfer/src/discovery/discovered_device.dart';
import 'package:lan_transfer/src/settings/app_settings.dart';
import 'package:lan_transfer/src/settings/settings_page.dart';
import 'package:lan_transfer/src/transfer/transfer_models.dart';
import 'package:lan_transfer/src/voice/speech_hotwords.dart';
import 'package:lan_transfer/src/voice/speech_service.dart';
import 'package:lan_transfer/src/voice/voice_audio.dart';
import 'package:lan_transfer/src/voice/voice_level.dart';
import 'package:lan_transfer/src/voice/voice_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSpeech implements SpeechEngine {
  _FakeSpeech({this.installed = true});

  bool installed;
  final transcribed = <String>[];

  @override
  Future<bool> isModelInstalled() async => installed;

  @override
  Future<void> downloadModel({
    void Function(int received, int total)? onProgress,
    SpeechDownloadToken? token,
  }) async {}

  @override
  Future<String> transcribe(String wavPath) async {
    transcribed.add(wavPath);
    return '今晚七点开会';
  }
}

class _FakeRecorder implements VoiceRecorder {
  @override
  Future<bool> ensurePermission() async => true;

  @override
  Future<void> start(String path) async {}

  @override
  Future<String?> stop() async => null;

  @override
  Future<void> cancel() async {}
}

void main() {
  group('voice file names', () {
    test('carry the length and survive a receiver renaming them', () {
      final name = voiceFileName(DateTime(2026, 11, 9, 10, 30, 12), 12);
      expect(name, '语音消息_20261109_103012_12s.wav');
      expect(voiceSecondsFromName(name), 12);
      expect(voiceSecondsFromName(r'C:\x\语音消息_20261109_103012_12s (1).wav'), 12);
      expect(isVoiceFileName('录音.wav'), isFalse);
      expect(isVoiceFileName('语音消息_20261109_103012_12s.mp3'), isFalse);
      expect(voiceFileName(DateTime(2026), 200), endsWith('_60s.wav'));
    });

    test('quotes show [语音] and the length', () {
      final message = ChatMessage(
        id: 'v',
        peerId: 'p',
        peerName: 'p',
        senderId: 'p',
        senderName: '华为手机',
        kind: ChatMessageKind.file,
        sentAt: DateTime(2026),
        isOutgoing: false,
        fileName: '语音消息_20261109_103012_8s.wav',
      );
      expect(quoteSnippetFor(message), '[语音] 8″');
    });

    test('transcripts are stored and old records still load', () {
      final message = ChatMessage(
        id: 'v',
        peerId: 'p',
        peerName: 'p',
        senderId: 'p',
        senderName: 'p',
        kind: ChatMessageKind.file,
        sentAt: DateTime(2026),
        isOutgoing: false,
      ).withTranscript('你好');
      final json = jsonDecode(jsonEncode(message.toJson()));
      expect(ChatMessage.tryFromJson(json)!.transcript, '你好');
      (json as Map<String, dynamic>).remove('transcript');
      expect(ChatMessage.tryFromJson(json)!.transcript, isNull);
      expect(message.withDelivery(null).transcript, '你好');
    });
  });

  group('voice volume', () {
    /// A 16 kHz mono 16-bit WAV with a JUNK chunk before "fmt ", like the
    /// files Windows' recorder writes, holding a sine of [amplitude].
    /// [spike]: one loud sample, so the peak sits far above the average
    /// like real speech (a pure tone's peak is only 3 dB above it).
    Uint8List wav(
      int amplitude, {
      int seconds = 2,
      int bits = 16,
      int spike = 0,
    }) {
      final samples = 16000 * seconds;
      final data = BytesBuilder();
      final pcm = ByteData(samples * 2);
      for (var i = 0; i < samples; i++) {
        final value = (amplitude * math.sin(2 * math.pi * 440 * i / 16000))
            .round();
        pcm.setInt16(i * 2, value, Endian.little);
      }
      if (spike > 0) pcm.setInt16(samples, spike, Endian.little);
      ByteData u32(int v) => ByteData(4)..setUint32(0, v, Endian.little);
      ByteData u16(int v) => ByteData(2)..setUint16(0, v, Endian.little);
      void put(ByteData d) => data.add(d.buffer.asUint8List());
      final body = pcm.buffer.asUint8List();
      data.add('RIFF'.codeUnits);
      put(u32(4 + 36 + 16 + 8 + body.length));
      data.add('WAVE'.codeUnits);
      data.add('JUNK'.codeUnits);
      put(u32(28));
      data.add(Uint8List(28));
      data.add('fmt '.codeUnits);
      put(u32(16));
      put(u16(1));
      put(u16(1));
      put(u32(16000));
      put(u32(32000));
      put(u16(2));
      put(u16(bits));
      data.add('data'.codeUnits);
      put(u32(body.length));
      data.add(body);
      return data.toBytes();
    }

    test('a quiet recording is raised to normal speech level', () {
      // Average about -37 dBFS, like the quiet laptop recordings.
      final quiet = wav(650);
      final before = measureVoiceLevel(quiet)!;
      expect(before.rmsDb, closeTo(-37, 1));
      final louder = normalizeVoiceBytes(quiet)!;
      final after = measureVoiceLevel(louder)!;
      expect(after.rmsDb, closeTo(-20, 0.3));
      expect(after.peakDb, lessThanOrEqualTo(-1));
      expect(louder.length, quiet.length);
    });

    test('boost is capped at 24 dB so a near-silent recording stays low', () {
      final faint = wav(100); // average -53 dBFS
      final before = measureVoiceLevel(faint)!;
      final after = measureVoiceLevel(normalizeVoiceBytes(faint)!)!;
      expect(after.rmsDb - before.rmsDb, closeTo(24, 0.3));
    });

    test('the peak limits the boost and loud recordings stay untouched', () {
      // Speech-like: quiet on average (-44 dBFS) with a peak at -12 dBFS.
      final speech = wav(300, spike: 8000);
      final after = measureVoiceLevel(normalizeVoiceBytes(speech)!)!;
      expect(after.peakDb, closeTo(-1, 0.2), reason: '不能削波失真');
      expect(normalizeVoiceBytes(wav(30000)), isNull);
      expect(normalizeVoiceBytes(wav(0)), isNull, reason: '全是静音');
      expect(normalizeVoiceBytes(wav(650, bits: 8)), isNull);
      expect(normalizeVoiceBytes(Uint8List.fromList(utf8.encode('不是 wav'))),
          isNull);
    });

    test('normalizes a file in place', () async {
      final dir = Directory.systemTemp.createTempSync('mengren_lvl_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File(p.join(dir.path, '语音消息_20261109_103012_2s.wav'))
        ..writeAsBytesSync(wav(1200));
      final gain = await normalizeVoiceFile(file);
      expect(gain, closeTo(11.7, 0.5));
      expect(measureVoiceLevel(file.readAsBytesSync())!.peakDb,
          lessThanOrEqualTo(-1));
    });
  });

  group('voice store', () {
    late Directory directory;

    setUp(() => directory = Directory.systemTemp.createTempSync('mengren_v_'));
    tearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });

    test('names finished recordings and adopts received ones', () async {
      final store = VoiceStore.forDirectory(directory);
      final startedAt = DateTime(2026, 11, 9, 8, 0, 1);
      final recording = await store.newRecordingFile(startedAt);
      // Windows picks the recording format from the extension.
      expect(p.extension(recording.path), '.wav');
      expect(isVoiceFileName(recording.path), isFalse);
      await recording.writeAsBytes([1, 2, 3]);
      final voice = await store.finishRecording(recording, startedAt, 5);
      expect(p.basename(voice.path), '语音消息_20261109_080001_5s.wav');
      expect(store.contains(voice.path), isTrue);

      final download = Directory.systemTemp.createTempSync('mengren_dl_');
      addTearDown(() => download.deleteSync(recursive: true));
      final received = File(p.join(download.path, p.basename(voice.path)))
        ..writeAsBytesSync([4]);
      final adopted = await store.adoptReceived(received);
      expect(p.basename(adopted.path), '语音消息_20261109_080001_5s (1).wav');
      expect(received.existsSync(), isFalse);
    });

    test('cleans crash leftovers, old voice and the oldest over the cap',
        () async {
      final now = DateTime(2026, 11, 9, 12);
      File write(String name, int bytes, Duration age) {
        final file = File(p.join(directory.path, name))
          ..writeAsBytesSync(List.filled(bytes, 1));
        file.setLastModifiedSync(now.subtract(age));
        return file;
      }

      final leftover = write('recording_1.wav', 10, Duration.zero);
      final oldLeftover = write('rec_2.wav.recording', 5, Duration.zero);
      final old = write('a.wav', 10, const Duration(days: 31));
      final older = write('b.wav', 40, const Duration(days: 2));
      final newer = write('c.wav', 40, const Duration(days: 1));
      final store = VoiceStore.forDirectory(directory);
      expect(await store.cleanup(now: now, byteLimit: 50), 65);
      expect(leftover.existsSync(), isFalse);
      expect(oldLeftover.existsSync(), isFalse);
      expect(old.existsSync(), isFalse);
      expect(older.existsSync(), isFalse);
      expect(newer.existsSync(), isTrue);
      expect(await store.clear(), 40);
    });
  });

  group('speech model download', () {
    late Directory directory;
    late HttpServer server;
    final content = {
      'model.int8.onnx': utf8.encode('模型' * 4000),
      'tokens.txt': utf8.encode('tokens'),
    };
    var corrupt = false;
    final ranges = <String?>[];

    List<SpeechModelFile> files() => [
      for (final entry in content.entries)
        SpeechModelFile(
          entry.key,
          entry.value.length,
          sha256.convert(entry.value).toString(),
        ),
    ];

    HttpOverrides? previousOverrides;

    setUp(() async {
      // The widget-test binding answers every HttpClient request with 400;
      // these tests talk to a real local server.
      previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      directory = Directory.systemTemp.createTempSync('mengren_asr_');
      corrupt = false;
      ranges.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final name = request.uri.pathSegments.last;
        List<int> bytes = content[name]!;
        if (corrupt) bytes = List<int>.filled(bytes.length, 0);
        final range = request.headers.value(HttpHeaders.rangeHeader);
        ranges.add(range);
        if (range != null) {
          final start = int.parse(range.substring(6, range.length - 1));
          request.response.statusCode = HttpStatus.partialContent;
          request.response.add(bytes.sublist(start));
        } else {
          request.response.add(bytes);
        }
        await request.response.close();
      });
    });
    tearDown(() async {
      HttpOverrides.global = previousOverrides;
      await server.close(force: true);
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });

    SpeechModel model() => SpeechModel.forTesting(
      directory,
      client: () async => HttpClient(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/files/'),
      files: files(),
    );

    test('downloads, verifies and reports progress', () async {
      final speech = model();
      expect(await speech.isInstalled(), isFalse);
      var last = 0;
      await speech.download(onProgress: (received, total) => last = received);
      expect(await speech.isInstalled(), isTrue);
      expect(last, content.values.fold<int>(0, (s, v) => s + v.length));
      expect(await speech.size(), greaterThanOrEqualTo(last));
      await speech.delete();
      expect(await speech.isInstalled(), isFalse);
    });

    test('resumes a partial download from where it stopped', () async {
      final speech = model();
      final folder = await speech.directory();
      final bytes = content['model.int8.onnx']!;
      File(p.join(folder.path, 'model.int8.onnx.part'))
          .writeAsBytesSync(bytes.sublist(0, 1000));
      await speech.download();
      expect(ranges.first, 'bytes=1000-');
      expect(await speech.isInstalled(), isTrue);
    });

    test('a file that fails the checksum is removed', () async {
      corrupt = true;
      final speech = model();
      await expectLater(speech.download(), throwsA(isA<SpeechException>()));
      expect(await speech.isInstalled(), isFalse);
      final folder = await speech.directory();
      expect(
        folder.listSync().whereType<File>().where(
          (file) => file.path.endsWith('.part'),
        ),
        isEmpty,
      );
    });
  });

  group('chat page voice', () {
    late Directory directory;
    late ValueNotifier<List<ChatMessage>> messages;
    late ValueNotifier<TransferProgressUpdate?> incoming;

    setUp(() {
      directory = Directory.systemTemp.createTempSync('mengren_vc_');
      messages = ValueNotifier(const []);
      incoming = ValueNotifier(null);
    });
    tearDown(() {
      messages.dispose();
      incoming.dispose();
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });

    Future<List<(String, String?)>> show(
      WidgetTester tester,
      _FakeSpeech speech,
    ) async {
      final saved = <(String, String?)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: ChatPage(
            device: DiscoveredDevice(
              deviceId: 'phone',
              displayName: '手机',
              platform: 'android',
              address: InternetAddress.loopbackIPv4,
              transferPort: 53318,
              lastSeen: DateTime(2026, 11, 9),
            ),
            messages: messages,
            incomingProgress: incoming,
            onSendText: (_) async {},
            onSendFiles: (_, _, _) async {},
            onClearConversation: (_) async {},
            onRemoveDevice: () async {},
            onTranscribed: (message, text) async {
              saved.add((message.id, text));
              messages.value = [
                for (final item in messages.value)
                  item.id == message.id ? item.withTranscript(text) : item,
              ];
            },
            speech: speech,
            voiceRecorder: _FakeRecorder(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return saved;
    }

    ChatMessage voice(String path) => ChatMessage(
      id: 'voice-1',
      peerId: 'phone',
      peerName: '手机',
      senderId: 'phone',
      senderName: '华为手机',
      kind: ChatMessageKind.file,
      sentAt: DateTime.now(),
      isOutgoing: false,
      fileName: p.basename(path),
      filePath: path,
      isCache: true,
    );

    testWidgets('a voice message is a ▶ 12″ bar and can be transcribed', (
      tester,
    ) async {
      final file = File(
        p.join(directory.path, '语音消息_20261109_103012_12s.wav'),
      )..writeAsBytesSync([0]);
      messages.value = [voice(file.path)];
      final speech = _FakeSpeech();
      final saved = await show(tester, speech);

      expect(find.byKey(const Key('voice_voice-1')), findsOneWidget);
      expect(find.text('12″'), findsOneWidget);
      expect(find.textContaining('语音消息_'), findsNothing);

      await tester.longPress(find.byKey(const ValueKey('bubble_voice-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('转文字'));
      await tester.pumpAndSettle();
      expect(speech.transcribed, [file.path]);
      expect(saved, [('voice-1', '今晚七点开会')]);
      expect(find.byKey(const Key('transcript_block')), findsOneWidget);
      expect(find.text('今晚七点开会'), findsOneWidget);

      await tester.longPress(find.byKey(const ValueKey('bubble_voice-1')));
      await tester.pumpAndSettle();
      expect(find.text('转文字'), findsNothing);
      await tester.tap(find.text('隐藏文字'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('transcript_block')), findsNothing);
    });

    testWidgets('a deleted voice file shows as expired', (tester) async {
      messages.value = [
        voice(p.join(directory.path, '语音消息_20261109_103012_3s.wav')),
      ];
      await show(tester, _FakeSpeech());
      expect(find.text('3″ 已过期'), findsOneWidget);
    });

    testWidgets('dictation asks to download the model first', (tester) async {
      await show(tester, _FakeSpeech(installed: false));
      await tester.tap(find.byKey(const Key('mic_button')));
      await tester.pumpAndSettle();
      expect(find.text('下载语音识别模型'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('recording_bar')), findsNothing);
    });
  });

  test('voice player and services are wired', () {
    expect(VoicePlayer.instance.playingId.value, isNull);
    expect(SpeechModel.totalBytes, greaterThan(200 * 1024 * 1024));
    expect(HapticFeedback.mediumImpact, isNotNull);
  });

  group('qwen3-asr model, sharing and hotwords', () {
    Uint8List buildMiniQwenTarBz2(Map<String, List<int>> entries) {
      final archive = Archive();
      for (final item in entries.entries) {
        archive.add(
          ArchiveFile(item.key, item.value.length, item.value),
        );
      }
      final tarBytes = TarEncoder().encode(archive);
      return Uint8List.fromList(BZip2Encoder().encode(tarBytes));
    }

    Map<String, int> miniMinSizes() => const {
      'conv_frontend.onnx': 4,
      'encoder.int8.onnx': 4,
      'decoder.int8.onnx': 4,
      'tokenizer/vocab.json': 4,
      'tokenizer/merges.txt': 4,
      'tokenizer/tokenizer_config.json': 4,
    };

    void populateMiniQwenDir(Directory dir) {
      for (final rel in miniMinSizes().keys) {
        final file = File(p.joinAll([dir.path, ...rel.split('/')]));
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(utf8.encode('data-$rel'));
      }
    }

    test('downloads, verifies and extracts qwen3 tar.bz2 blocking traversal', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      final dir = Directory.systemTemp.createTempSync('mengren_qwen_dl_');
      addTearDown(() {
        HttpOverrides.global = previous;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final archiveBytes = buildMiniQwenTarBz2({
        'qwen-root/conv_frontend.onnx': utf8.encode('conv1234'),
        'qwen-root/encoder.int8.onnx': utf8.encode('enc12345'),
        'qwen-root/decoder.int8.onnx': utf8.encode('dec12345'),
        'qwen-root/tokenizer/vocab.json': utf8.encode('vocab123'),
        'qwen-root/tokenizer/merges.txt': utf8.encode('merge123'),
        'qwen-root/tokenizer/tokenizer_config.json': utf8.encode('{"ok":1}'),
        'qwen-root/../evil.txt': utf8.encode('pwned'),
      });
      final archiveSha = sha256.convert(archiveBytes).toString();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.add(archiveBytes);
        await req.response.close();
      });

      final model = SpeechModel.forTesting(
        dir,
        client: () async => HttpClient(),
        kind: SpeechModelKind.qwen3Asr,
        archiveUrl: Uri.parse(
          'http://127.0.0.1:${server.port}/${SpeechModel.qwenArchiveName}',
        ),
        archiveSize: archiveBytes.length,
        archiveSha256: archiveSha,
        requiredMinSizes: miniMinSizes(),
      );

      await model.download(kind: SpeechModelKind.qwen3Asr);
      expect(await model.isInstalled(SpeechModelKind.qwen3Asr), isTrue);
      final qwenDir = await model.ownDirectoryFor(SpeechModelKind.qwen3Asr);
      expect(
        File(p.join(qwenDir.path, 'tokenizer', 'vocab.json')).existsSync(),
        isTrue,
      );
      expect(File(p.join(dir.path, 'evil.txt')).existsSync(), isFalse);
      expect(
        File(p.join(qwenDir.path, '${SpeechModel.qwenArchiveName}.part'))
            .existsSync(),
        isFalse,
      );

      // Corrupted checksum removes .part and throws.
      final badDir = Directory.systemTemp.createTempSync('mengren_qwen_bad_');
      addTearDown(() {
        if (badDir.existsSync()) badDir.deleteSync(recursive: true);
      });
      final badModel = SpeechModel.forTesting(
        badDir,
        client: () async => HttpClient(),
        kind: SpeechModelKind.qwen3Asr,
        archiveUrl: Uri.parse(
          'http://127.0.0.1:${server.port}/${SpeechModel.qwenArchiveName}',
        ),
        archiveSize: archiveBytes.length,
        archiveSha256: '0' * 64,
        requiredMinSizes: miniMinSizes(),
      );
      await expectLater(
        badModel.download(kind: SpeechModelKind.qwen3Asr),
        throwsA(isA<SpeechException>()),
      );
      expect(await badModel.isInstalled(SpeechModelKind.qwen3Asr), isFalse);
    });

    test('switches to fast mirror and resumes via Range when slow', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      final dir = Directory.systemTemp.createTempSync('mengren_mirror_');
      addTearDown(() {
        HttpOverrides.global = previous;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final payload = utf8.encode('M' * 4096);
      final payloadSha = sha256.convert(payload).toString();
      final slowServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final fastServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await slowServer.close(force: true);
        await fastServer.close(force: true);
      });

      slowServer.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.add(payload.sublist(0, 1024));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        req.response.add(payload.sublist(1024, 1025));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        try {
          await req.response.close();
        } catch (_) {}
      });

      String? fastRange;
      fastServer.listen((req) async {
        fastRange = req.headers.value(HttpHeaders.rangeHeader);
        final start = fastRange != null
            ? int.parse(fastRange!.substring(6, fastRange!.length - 1))
            : 0;
        req.response.statusCode =
            start > 0 ? HttpStatus.partialContent : HttpStatus.ok;
        req.response.add(payload.sublist(start));
        await req.response.close();
      });

      final model = SpeechModel.forTesting(
        dir,
        client: () async => HttpClient(),
        baseUrl: Uri.parse('http://127.0.0.1:${fastServer.port}/'),
        files: [SpeechModelFile('model.int8.onnx', payload.length, payloadSha)],
        mirrorPrefixes: ['http://127.0.0.1:${slowServer.port}/mirror/'],
        slowCheckWindow: const Duration(milliseconds: 100),
        minMirrorSpeedBytesPerSec: 1024 * 1024,
      );

      await model.download(kind: SpeechModelKind.senseVoice);
      expect(fastRange, isNotNull);
      expect(fastRange, startsWith('bytes='));
      expect(await model.isInstalled(SpeechModelKind.senseVoice), isTrue);
    });

    test('shares external qingjian/mengren-learning models read-only without deleting them', () async {
      final root = Directory.systemTemp.createTempSync('mengren_share_');
      addTearDown(() => root.deleteSync(recursive: true));
      final ownRoot = Directory(p.join(root.path, 'own'));
      final qingjianRoot = Directory(p.join(root.path, 'qingjian'));
      final learningRoot = Directory(p.join(root.path, 'learning'));

      final qjQwen = Directory(
        p.join(qingjianRoot.path, SpeechModelKind.qwen3Asr.folderName),
      );
      final mlQwen = Directory(
        p.join(learningRoot.path, SpeechModelKind.qwen3Asr.folderName),
      );
      populateMiniQwenDir(qjQwen);
      populateMiniQwenDir(mlQwen);

      final model = SpeechModel.forTesting(
        ownRoot,
        client: () async => HttpClient(),
        kind: SpeechModelKind.qwen3Asr,
        requiredMinSizes: miniMinSizes(),
        externalRoots: [
          (SpeechModelOrigin.qingjian, qingjianRoot),
          (SpeechModelOrigin.mengrenLearning, learningRoot),
        ],
      );

      var status = await model.statusFor(SpeechModelKind.qwen3Asr);
      expect(status.origin, SpeechModelOrigin.qingjian);
      expect(status.activeDirectory?.path, qjQwen.path);
      expect(status.ownBytes, 0);
      expect(File(p.join(qjQwen.path, '.verified')).existsSync(), isFalse);

      // Delete & cleanup must never touch external directories.
      await model.delete(SpeechModelKind.qwen3Asr);
      await model.cleanup();
      expect(qjQwen.existsSync(), isTrue);

      // Remove qingjian -> falls back to mengren-learning.
      qjQwen.deleteSync(recursive: true);
      status = await model.statusFor(SpeechModelKind.qwen3Asr);
      expect(status.origin, SpeechModelOrigin.mengrenLearning);
      expect(status.activeDirectory?.path, mlQwen.path);
    });

    test('preserves both model tiers on cleanup and deletes only selected own tier', () async {
      final root = Directory.systemTemp.createTempSync('mengren_dual_');
      addTearDown(() => root.deleteSync(recursive: true));

      final qwenOwn = Directory(
        p.join(root.path, SpeechModelKind.qwen3Asr.folderName),
      );
      final senseOwn = Directory(
        p.join(root.path, SpeechModelKind.senseVoice.folderName),
      );
      populateMiniQwenDir(qwenOwn);
      File(p.join(qwenOwn.path, '.verified')).writeAsStringSync('ok');

      senseOwn.createSync(recursive: true);
      File(p.join(senseOwn.path, 'model.int8.onnx')).writeAsBytesSync([1, 2]);
      File(p.join(senseOwn.path, 'tokens.txt')).writeAsBytesSync([3, 4]);
      File(p.join(senseOwn.path, '.verified')).writeAsStringSync('ok');

      final legacyDir = Directory(p.join(root.path, 'legacy-model-v0'))
        ..createSync(recursive: true);
      final stalePart = File(p.join(qwenOwn.path, 'stale.part'))
        ..writeAsBytesSync([9]);
      stalePart.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 8)),
      );

      final model = SpeechModel.forTesting(
        root,
        client: () async => HttpClient(),
        files: const [
          SpeechModelFile(
            'model.int8.onnx',
            2,
            'a',
          ),
          SpeechModelFile(
            'tokens.txt',
            2,
            'b',
          ),
        ],
        requiredMinSizes: miniMinSizes(),
      );

      await model.cleanup();
      expect(legacyDir.existsSync(), isFalse);
      expect(stalePart.existsSync(), isFalse);
      expect(await model.isInstalled(SpeechModelKind.qwen3Asr), isTrue);
      expect(await model.isInstalled(SpeechModelKind.senseVoice), isTrue);

      await model.delete(SpeechModelKind.qwen3Asr);
      expect(await model.isInstalled(SpeechModelKind.qwen3Asr), isFalse);
      expect(await model.isInstalled(SpeechModelKind.senseVoice), isTrue);
    });

    test('reads Qingjian lexicon read-only, detects silence and blocks hotword echo', () async {
      final qjDir = Directory.systemTemp.createTempSync('mengren_qj_lex_');
      addTearDown(() => qjDir.deleteSync(recursive: true));

      File(p.join(qjDir.path, 'voice-lexicon.txt')).writeAsStringSync('''
# 注释
猛仁 => 猛人快传
OpenClaw
的测试
''');
      File(p.join(qjDir.path, 'voice-learned.tsv')).writeAsStringSync('''
# header
快船\t快传\t3\t20000
''');
      File(p.join(qjDir.path, 'phrase-sync-v2.json')).writeAsStringSync(
        jsonEncode([
          {
            'id': 'a',
            'text': '青简输入法',
            'group': '语音校准',
            'code': '',
            'weight': 10,
            'enabled': true,
            'updated_at': 10,
            'deleted': false,
          },
          {
            'id': 'b',
            'text': '已删除词',
            'group': '语音校准',
            'code': '',
            'weight': 10,
            'enabled': true,
            'updated_at': 10,
            'deleted': true,
          },
        ]),
      );
      File(p.join(qjDir.path, 'user-words.tsv'))
          .writeAsStringSync('猛人学习\tmeng ren xue xi\t100\n');
      File(p.join(qjDir.path, 'user.tsv')).writeAsStringSync('猛人学习\t25\n');
      File(p.join(qjDir.path, 'user-english.tsv'))
          .writeAsStringSync('Qwen3ASR\t5\nlow\t99\n');

      final reader = QingjianLexiconReader(directoryOverride: qjDir);
      final snapshot = await reader.load();
      expect(snapshot.available, isTrue);
      expect(snapshot.hotwords, containsAll(['猛人快传', 'OpenClaw', '青简输入法', '猛人学习', 'Qwen3ASR']));
      expect(snapshot.hotwords, isNot(contains('的测试')));
      expect(snapshot.hotwords, isNot(contains('已删除词')));

      final merged = prepareHotwords(
        userHotwords: '自定义词, OpenClaw\n12345\n错词 => 专属名词',
        extraHotwords: snapshot.hotwords,
      );
      expect(merged.first, '自定义词');
      expect(merged, contains('专属名词'));
      expect(merged, isNot(contains('12345')));
      expect(
        merged.where((w) => w.toLowerCase() == 'openclaw').length,
        1,
      );

      // Silence / click rejection vs quiet speech acceptance.
      expect(hasSpeechSamples(Float32List(16000), 16000), isFalse);
      final click = Float32List(16000);
      for (var i = 0; i < 160; i++) {
        click[i] = 0.2; // 10ms click
      }
      expect(hasSpeechSamples(click, 16000), isFalse);
      final quietSpeech = Float32List(16000);
      for (var i = 0; i < 3200; i++) {
        quietSpeech[i] = 0.006;
      }
      expect(hasSpeechSamples(quietSpeech, 16000), isTrue);

      // Hotword echo guard.
      final hotwords = ['中证1000股指期货', '币安', 'OKX', 'UU远程', '猛人交易', 'GitHub', 'Claude'];
      const echo = '中证1000股指期货 币安 OKX UU远程 猛人交易 GitHub Claude。';
      expect(isHotwordEcho(echo, 1.0, hotwords), isTrue);
      const normal = '我在用UU远程测试币安和OKX的行情软件。';
      expect(isHotwordEcho(normal, 4.0, hotwords), isFalse);
    });

    testWidgets('settings shows shared model source, switches tier and saves hotwords', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final root = Directory.systemTemp.createTempSync('mengren_set_ui_');
      addTearDown(() => root.deleteSync(recursive: true));
      final qjModelRoot = Directory(p.join(root.path, 'qj_models'));
      final qjLexDir = Directory(p.join(root.path, 'qj_lex'))..createSync();
      populateMiniQwenDir(
        Directory(
          p.join(qjModelRoot.path, SpeechModelKind.qwen3Asr.folderName),
        ),
      );
      File(p.join(qjLexDir.path, 'voice-lexicon.txt'))
          .writeAsStringSync('猛人快传\n');

      final model = SpeechModel.forTesting(
        Directory(p.join(root.path, 'own')),
        client: () async => HttpClient(),
        kind: SpeechModelKind.qwen3Asr,
        requiredMinSizes: miniMinSizes(),
        externalRoots: [(SpeechModelOrigin.qingjian, qjModelRoot)],
      );
      final reader = QingjianLexiconReader(directoryOverride: qjLexDir);
      AppSettings? saved;

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(
            initialSettings: const AppSettings(
              speechModel: SpeechModelKind.qwen3Asr,
            ),
            saveSettings: (s) async => saved = s,
            speechModel: model,
            qingjianReader: reader,
          ),
        ),
      );
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('speech_model')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.byKey(const Key('speech_model')));
      await tester.pumpAndSettle();
      expect(find.textContaining('共用猛人输入法模型'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('speech_hotwords')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.byKey(const Key('speech_hotwords')));
      await tester.pumpAndSettle();
      expect(find.textContaining('猛人输入法词库'), findsOneWidget);

      // Configure hotwords.
      await tester.tap(find.byKey(const Key('speech_hotwords')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('speech_hotwords_field')),
        '新热词',
      );
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(saved?.speechHotwords, '新热词');

      // Switch to SenseVoice.
      await tester.scrollUntilVisible(
        find.byKey(const Key('speech_model')),
        -120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.byKey(const Key('speech_model')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('speech_model')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('speech_model_sensevoice')));
      await tester.pumpAndSettle();
      expect(saved?.speechModel, SpeechModelKind.senseVoice);
      expect(find.textContaining('当前轻量模型不支持热词'), findsOneWidget);
    });

    test(
      'live local Qwen3-ASR 0.6B recognizes speech with hotwords and skips silence',
      () async {
        final appData = Platform.environment['APPDATA'] ?? '';
        final qwenDir = Directory(
          p.join(appData, 'Qingjian', 'voice-model', SpeechModel.qwenFolderName),
        );
        final releaseDir = Directory(
          p.join(
            Directory.current.path,
            'build',
            'windows',
            'x64',
            'runner',
            'Release',
          ),
        );
        final testWav = File(
          p.join(qwenDir.path, 'test_wavs', 'codeswitch.wav'),
        );
        expect(qwenDir.existsSync(), isTrue);
        expect(testWav.existsSync(), isTrue);

        final root = Directory.systemTemp.createTempSync('mengren_qwen_live_');
        addTearDown(() => root.deleteSync(recursive: true));
        final model = SpeechModel.forTesting(
          root,
          client: () async => HttpClient(),
          kind: SpeechModelKind.qwen3Asr,
          externalRoots: [
            (
              SpeechModelOrigin.qingjian,
              Directory(p.join(appData, 'Qingjian', 'voice-model')),
            ),
          ],
        )..applySettings(
            const AppSettings(
              speechModel: SpeechModelKind.qwen3Asr,
              speechHotwords: '猛人快传,Qwen3',
              useQingjianHotwords: true,
            ),
          );

        final service = SpeechRecognizerService(
          model: model,
          libraryDirectory: releaseDir.path,
          lexiconReader: QingjianLexiconReader(
            directoryOverride: Directory(p.join(appData, 'Qingjian')),
          ),
        );
        addTearDown(() => service.shutdown());

        final text = await service.transcribe(testWav.path);
        expect(text, isNotEmpty);

        // Pure silence WAV should produce empty text without hotword echo.
        final silenceWav = File(p.join(root.path, 'silence.wav'));
        final samples = 16000;
        final builder = BytesBuilder();
        ByteData u32(int v) => ByteData(4)..setUint32(0, v, Endian.little);
        ByteData u16(int v) => ByteData(2)..setUint16(0, v, Endian.little);
        builder.add('RIFF'.codeUnits);
        builder.add(u32(36 + samples * 2).buffer.asUint8List());
        builder.add('WAVE'.codeUnits);
        builder.add('fmt '.codeUnits);
        builder.add(u32(16).buffer.asUint8List());
        builder.add(u16(1).buffer.asUint8List());
        builder.add(u16(1).buffer.asUint8List());
        builder.add(u32(16000).buffer.asUint8List());
        builder.add(u32(32000).buffer.asUint8List());
        builder.add(u16(2).buffer.asUint8List());
        builder.add(u16(16).buffer.asUint8List());
        builder.add('data'.codeUnits);
        builder.add(u32(samples * 2).buffer.asUint8List());
        builder.add(Uint8List(samples * 2));
        silenceWav.writeAsBytesSync(builder.toBytes());

        final silentText = await service.transcribe(silenceWav.path);
        expect(silentText, isEmpty);
      },
      skip: Platform.environment['MENGREN_LOCAL_QWEN_TEST'] != '1'
          ? 'Set MENGREN_LOCAL_QWEN_TEST=1 to run with local Qwen3-ASR model'
          : false,
    );
  });
}
