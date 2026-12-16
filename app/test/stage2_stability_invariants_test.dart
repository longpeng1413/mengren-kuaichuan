import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/chat/chat_message.dart';
import 'package:lan_transfer/src/chat/chat_page.dart';
import 'package:lan_transfer/src/discovery/discovered_device.dart';
import 'package:lan_transfer/src/image_view/desktop_viewer_host.dart';
import 'package:lan_transfer/src/image_view/viewer_protocol.dart';
import 'package:lan_transfer/src/transfer/transfer_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('INV-6: ChatHistoryStore queued protection and save coalescing', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    ChatMessage makeMessage({
      required String id,
      required String peerId,
      required DateTime sentAt,
      ChatDeliveryState? deliveryState,
    }) => ChatMessage(
      id: id,
      peerId: peerId,
      peerName: peerId,
      senderId: 'self',
      senderName: '本机',
      kind: ChatMessageKind.text,
      sentAt: sentAt,
      isOutgoing: true,
      text: 'msg-$id',
      deliveryState: deliveryState,
    );

    test(
      'preserves 100% of older queued messages when trimming beyond 1000 items',
      () async {
        final store = ChatHistoryStore();
        final baseTime = DateTime.utc(2026, 1, 1);

        // 20 older queued messages for offline peer A.
        final queuedForA = List<ChatMessage>.generate(
          20,
          (i) => makeMessage(
            id: 'queued-a-$i',
            peerId: 'peer-a',
            sentAt: baseTime.add(Duration(seconds: i)),
            deliveryState: ChatDeliveryState.queued,
          ),
        );

        // 1,200 newer normal messages for online peer B.
        final normalForB = List<ChatMessage>.generate(
          1200,
          (i) => makeMessage(
            id: 'normal-b-$i',
            peerId: 'peer-b',
            sentAt: baseTime.add(Duration(hours: 1, seconds: i)),
          ),
        );

        await store.save([...queuedForA, ...normalForB]);
        final loaded = await store.load();

        expect(loaded.length, 1000);
        final loadedQueued = loaded.where((m) => m.isQueued).toList();
        expect(loadedQueued.length, 20);
        expect(
          loadedQueued.map((m) => m.id).toSet(),
          queuedForA.map((m) => m.id).toSet(),
        );

        // Newest 980 messages from peer B should be kept.
        final loadedNormal = loaded.where((m) => !m.isQueued).toList();
        expect(loadedNormal.length, 980);
        expect(loadedNormal.first.id, 'normal-b-220');
        expect(loadedNormal.last.id, 'normal-b-1199');

        // Ascending order by sentAt is preserved.
        for (var i = 1; i < loaded.length; i++) {
          expect(
            loaded[i].sentAt.isBefore(loaded[i - 1].sentAt),
            isFalse,
          );
        }
      },
    );

    test(
      'coalesces 30 concurrent rapid save() calls and persists the final snapshot',
      () async {
        final store = ChatHistoryStore();
        final baseTime = DateTime.utc(2026, 2, 1);
        final futures = <Future<void>>[];
        final accumulated = <ChatMessage>[];

        for (var i = 0; i < 30; i++) {
          accumulated.add(
            makeMessage(
              id: 'burst-$i',
              peerId: 'peer-burst',
              sentAt: baseTime.add(Duration(seconds: i)),
              deliveryState: i == 0 ? ChatDeliveryState.queued : null,
            ),
          );
          futures.add(store.save(List<ChatMessage>.of(accumulated)));
        }

        await Future.wait(futures);
        final loaded = await store.load();
        expect(loaded.length, 30);
        expect(loaded.first.id, 'burst-0');
        expect(loaded.first.isQueued, isTrue);
        expect(loaded.last.id, 'burst-29');
      },
    );
  });

  group('INV-9: DesktopImageViewerHost bounded retry and clean shutdown', () {
    final sampleCommand = ViewerShowCommand(
      images: [
        ViewerImage(
          id: 'img-1',
          path: r'C:\temp\sample.png',
          name: 'sample.png',
          sentAt: DateTime.utc(2026, 12, 16),
        ),
      ],
      index: 0,
      peerId: 'peer-1',
      peerName: '手机',
    );

    test(
      'retries at most once when child stdin pipe fails continuously',
      () async {
        var starts = 0;
        final host = DesktopImageViewerHost.forTesting(
          startProcess: (_, _) async {
            starts++;
            return _FakeViewerProcess(
              pid: 1000 + starts,
              failOnFlush: true,
            );
          },
        );

        await host.show(sampleCommand);
        expect(starts, 2);
        expect(host.isRunning, isFalse);
      },
    );

    test(
      'shutdown closes stdin and returns cleanly when child exits within grace',
      () async {
        final fake = _FakeViewerProcess(
          pid: 2001,
          exitOnStdinClose: true,
        );
        final host = DesktopImageViewerHost.forTesting(
          startProcess: (_, _) async => fake,
        );

        await host.show(sampleCommand);
        expect(host.isRunning, isTrue);

        await host.shutdown(grace: const Duration(milliseconds: 200));
        expect(host.isRunning, isFalse);
        expect(fake.stdinClosed, isTrue);
        expect(fake.killed, isFalse);
      },
    );

    test(
      'shutdown kills unresponsive child process after grace timeout',
      () async {
        final fake = _FakeViewerProcess(
          pid: 2002,
          exitOnStdinClose: false,
        );
        final host = DesktopImageViewerHost.forTesting(
          startProcess: (_, _) async => fake,
        );

        await host.show(sampleCommand);
        expect(host.isRunning, isTrue);

        await host.shutdown(grace: const Duration(milliseconds: 50));
        expect(host.isRunning, isFalse);
        expect(fake.stdinClosed, isTrue);
        expect(fake.killed, isTrue);
      },
    );
  });

  group('INV-10: IME composing Enter guard', () {
    test('isImeComposing handles TextRange boundary cases accurately', () {
      expect(
        isImeComposing(
          const TextEditingValue(text: 'nihao', composing: TextRange.empty),
        ),
        isFalse,
      );
      expect(
        isImeComposing(
          const TextEditingValue(
            text: 'nihao',
            composing: TextRange.collapsed(3),
          ),
        ),
        isFalse,
      );
      expect(
        isImeComposing(
          const TextEditingValue(
            text: 'nihao',
            composing: TextRange(start: 0, end: 10),
          ),
        ),
        isFalse,
      );
      expect(
        isImeComposing(
          const TextEditingValue(
            text: 'nihao',
            composing: TextRange(start: 0, end: 5),
          ),
        ),
        isTrue,
      );
    });

    testWidgets(
      'Enter does not send during IME composing and sends once composing finishes',
      (tester) async {
        final messages = ValueNotifier<List<ChatMessage>>(const []);
        final incoming = ValueNotifier<TransferProgressUpdate?>(null);
        final sentTexts = <String>[];
        addTearDown(messages.dispose);
        addTearDown(incoming.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: ChatPage(
              device: DiscoveredDevice(
                deviceId: 'phone',
                displayName: '手机',
                platform: 'android',
                address: InternetAddress.loopbackIPv4,
                transferPort: 53318,
                lastSeen: DateTime(2026, 12, 16),
              ),
              messages: messages,
              incomingProgress: incoming,
              onSendText: (text) async => sentTexts.add(text),
              onSendFiles: (_, _, _) async {},
              onClearConversation: (_) async {},
              onRemoveDevice: () async {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final textFieldFinder = find.byType(TextField);
        expect(textFieldFinder, findsOneWidget);
        final textField = tester.widget<TextField>(textFieldFinder);
        final controller = textField.controller!;
        final focusNode = textField.focusNode!;

        await tester.tap(textFieldFinder);
        await tester.pump();
        expect(focusNode.hasFocus, isTrue);

        // Simulate active Chinese IME pinyin composition.
        controller.value = const TextEditingValue(
          text: 'nihao',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        );
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(sentTexts, isEmpty);

        // Finish composition (composing range empty) and press Enter again.
        controller.value = const TextEditingValue(
          text: '你好',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange.empty,
        );
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(sentTexts, ['你好']);
        expect(focusNode.hasFocus, isTrue);
      },
    );
  });
}

class _FakeViewerProcess implements Process {
  _FakeViewerProcess({
    required this.pid,
    this.failOnFlush = false,
    this.exitOnStdinClose = true,
  }) {
    _stdin = _FakeIOSink(
      failOnFlush: failOnFlush,
      onClose: () {
        stdinClosed = true;
        if (exitOnStdinClose && !_exitCode.isCompleted) {
          _exitCode.complete(0);
        }
      },
    );
  }

  @override
  final int pid;

  final bool failOnFlush;
  final bool exitOnStdinClose;
  final Completer<int> _exitCode = Completer<int>();
  late final _FakeIOSink _stdin;
  bool stdinClosed = false;
  bool killed = false;

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  IOSink get stdin => _stdin;

  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!_exitCode.isCompleted) {
      _exitCode.complete(-1);
    }
    return true;
  }
}

class _FakeIOSink implements IOSink {
  _FakeIOSink({required this.failOnFlush, required this.onClose});

  final bool failOnFlush;
  final VoidCallback onClose;
  final Completer<void> _done = Completer<void>();

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {}

  @override
  Future<void> close() async {
    onClose();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> flush() async {
    if (failOnFlush) {
      throw const SocketException('Broken pipe');
    }
  }

  @override
  void write(Object? object) {}

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {}

  @override
  void writeCharCode(int charCode) {}

  @override
  void writeln([Object? object = '']) {}
}
