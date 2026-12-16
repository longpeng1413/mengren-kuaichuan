import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/chat/chat_message.dart';
import 'package:lan_transfer/src/chat/chat_page.dart';
import 'package:lan_transfer/src/chat/local_file_probe_cache.dart';
import 'package:lan_transfer/src/desktop/desktop_tray_service.dart';
import 'package:lan_transfer/src/device/device_identity.dart';
import 'package:lan_transfer/src/discovery/discovered_device.dart';
import 'package:lan_transfer/src/image_edit/edit_model.dart';
import 'package:lan_transfer/src/transfer/transfer_models.dart';
import 'package:lan_transfer/src/ui/device_home_view.dart';

/// Original 4-nested-loop scalar implementation kept as the ground-truth
/// oracle for byte-for-byte property-based equivalence verification.
Uint8List _referencePixelateRgbaBytes(
  Uint8List source,
  int width,
  int height,
  int block,
) {
  final output = Uint8List(width * height * 4);
  for (var by = 0; by < height; by += block) {
    final cy = math.min(height - 1, by + block ~/ 2);
    for (var bx = 0; bx < width; bx += block) {
      final cx = math.min(width - 1, bx + block ~/ 2);
      final c = (cy * width + cx) * 4;
      for (var y = by; y < math.min(height, by + block); y++) {
        for (var x = bx; x < math.min(width, bx + block); x++) {
          final o = (y * width + x) * 4;
          output[o] = source[c];
          output[o + 1] = source[c + 1];
          output[o + 2] = source[c + 2];
          output[o + 3] = source[c + 3];
        }
      }
    }
  }
  return output;
}

const _localIdentity = DeviceIdentity(
  deviceId: 'local-pc-00012345',
  displayName: '书房电脑',
  platform: 'windows',
);

DiscoveredDevice _onlineDevice(String id, String name) => DiscoveredDevice(
  deviceId: id,
  displayName: name,
  platform: 'android',
  address: InternetAddress.loopbackIPv4,
  transferPort: 53318,
  lastSeen: DateTime(2026, 12, 16),
);

DiscoveredDevice _offlineDevice(String id, String name) =>
    DiscoveredDevice.offline(
      deviceId: id,
      displayName: name,
      platform: 'android',
      lastSeen: DateTime(2026, 12, 16),
    );

void main() {
  group('Stage 3.1 LocalFileProbeCache zero repeated disk I/O', () {
    test(
      '200 consecutive queries invoke underlying async disk probe only once and invalidate refreshes true -> false',
      () async {
        final diskState = <String, bool>{
          r'D:\downloads\photo_01.png': true,
          r'D:\downloads\gone.zip': false,
        };
        final probeCounts = <String, int>{};
        var notifications = 0;

        final cache = LocalFileProbeCache(
          forceAsync: true,
          maxEntries: 500,
          asyncExists: (filePath) async {
            probeCounts[filePath] = (probeCounts[filePath] ?? 0) + 1;
            await Future<void>.delayed(const Duration(milliseconds: 5));
            return diskState[filePath] ?? false;
          },
        )..addListener(() => notifications++);
        addTearDown(cache.dispose);

        const target = r'D:\downloads\photo_01.png';

        // Simulate 100 rapid build frames while the initial async probe is still in-flight.
        for (var i = 0; i < 100; i++) {
          expect(cache.checkExists(target), isTrue);
        }
        expect(
          probeCounts[target],
          1,
          reason: 'In-flight deduplication must coalesce concurrent misses',
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Simulate another 100 scroll/rebuild frames after cache population.
        for (var i = 0; i < 100; i++) {
          expect(cache.checkExists(target), isTrue);
        }
        expect(
          probeCounts[target],
          1,
          reason: '200 queries must hit O(1) memory cache with only 1 disk I/O',
        );

        // External file deletion followed by cache invalidation (e.g. app resumed).
        diskState[target] = false;
        final notificationsBeforeInvalidate = notifications;
        cache.invalidate(target);
        expect(notifications, greaterThan(notificationsBeforeInvalidate));

        // First query after invalidate returns optimistic true while scheduling background check.
        expect(cache.checkExists(target), isTrue);
        expect(probeCounts[target], 2);

        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Once the async probe resolves false, cache notifies listeners and serves false from memory.
        for (var i = 0; i < 50; i++) {
          expect(cache.checkExists(target), isFalse);
        }
        expect(probeCounts[target], 2);
      },
    );

    test(
      'bounded LRU evicts oldest entry and verifyExists updates deleted state immediately',
      () async {
        final diskState = <String, bool>{
          'a.txt': true,
          'b.txt': true,
          'c.txt': true,
          'd.txt': true,
        };
        final counts = <String, int>{};

        final cache = LocalFileProbeCache(
          forceAsync: true,
          maxEntries: 3,
          asyncExists: (path) async {
            counts[path] = (counts[path] ?? 0) + 1;
            return diskState[path] ?? false;
          },
        );
        addTearDown(cache.dispose);

        for (final p in ['a.txt', 'b.txt', 'c.txt']) {
          cache.checkExists(p);
        }
        await Future<void>.delayed(Duration.zero);

        // Touch 'a.txt' so 'b.txt' becomes least-recently-used.
        expect(cache.checkExists('a.txt'), isTrue);
        cache.checkExists('d.txt');
        await Future<void>.delayed(Duration.zero);

        // 'a.txt' is still cached (count stays 1), while 'b.txt' was evicted (re-probed -> 2).
        expect(cache.checkExists('a.txt'), isTrue);
        expect(counts['a.txt'], 1);
        cache.checkExists('b.txt');
        await Future<void>.delayed(Duration.zero);
        expect(counts['b.txt'], 2);

        // Action callback verifyExists detects external deletion and updates cache to false.
        diskState['a.txt'] = false;
        expect(await cache.verifyExists('a.txt'), isFalse);
        expect(cache.checkExists('a.txt'), isFalse);
      },
    );
  });

  group('Stage 3.2 pixelateRgbaBytes byte-level equivalence & throughput', () {
    test(
      'matches scalar reference 100% byte-for-byte across >=18 boundary/odd/random sizes and unaligned views',
      () {
        final rng = math.Random(20261216);
        final dimensions = <(int, int)>[
          (1, 1),
          (1, 9),
          (9, 1),
          (7, 13),
          (8, 8),
          (15, 17),
          (16, 24),
          (31, 33),
          (64, 64),
          (70, 70),
          (71, 69),
          (137, 89),
          (200, 151),
          (255, 127),
          (333, 222),
          (513, 385),
          for (var i = 0; i < 4; i++)
            (1 + rng.nextInt(420), 1 + rng.nextInt(420)),
        ];

        expect(dimensions.length, greaterThanOrEqualTo(15));

        for (var idx = 0; idx < dimensions.length; idx++) {
          final (w, h) = dimensions[idx];
          final block = math.max(8, (math.max(w, h) / 70).round());
          final byteLen = w * h * 4;

          // Test both 4-byte aligned buffers and unaligned sublist views (offsets 1, 2, 3).
          final misalignOffset = idx % 4;
          final backing = Uint8List(byteLen + misalignOffset);
          for (var i = 0; i < byteLen; i++) {
            backing[misalignOffset + i] = rng.nextInt(256);
          }
          final source = misalignOffset == 0
              ? Uint8List.fromList(backing)
              : Uint8List.sublistView(
                  backing,
                  misalignOffset,
                  misalignOffset + byteLen,
                );

          final expected = _referencePixelateRgbaBytes(source, w, h, block);
          final actual = pixelateRgbaBytes(source, w, h, block);

          expect(
            actual.length,
            expected.length,
            reason: 'Length mismatch on ${w}x$h (offset=$misalignOffset)',
          );
          var mismatchAt = -1;
          for (var b = 0; b < expected.length; b++) {
            if (actual[b] != expected[b]) {
              mismatchAt = b;
              break;
            }
          }
          expect(
            mismatchAt,
            -1,
            reason:
                'Byte mismatch at index $mismatchAt for ${w}x$h '
                '(block=$block, offset=$misalignOffset)',
          );
        }
      },
    );

    test(
      'processes a 2000x1500 (3 MP) RGBA buffer in well under 80ms',
      () {
        const width = 2000;
        const height = 1500;
        final block = math.max(8, (math.max(width, height) / 70).round());
        final source = Uint8List(width * height * 4);
        for (var i = 0; i < source.length; i += 4096) {
          source[i] = (i >> 12) & 0xFF;
        }

        // Single warm-up pass for Dart VM JIT compilation.
        pixelateRgbaBytes(source, width, height, block);

        final sw = Stopwatch()..start();
        final output = pixelateRgbaBytes(source, width, height, block);
        sw.stop();

        expect(output.length, source.length);
        expect(
          sw.elapsedMilliseconds,
          lessThan(80),
          reason:
              '2000x1500 mosaic took ${sw.elapsedMilliseconds}ms (limit < 80ms)',
        );
      },
    );
  });

  group('Stage 3.3 & 3.4 WeChat-style peer UI and tray wakeup throttle', () {
    testWidgets(
      'DeviceHomeView renders offline peers with zero Opacity widgets and switches probing / ready subtitles',
      (tester) async {
        // 1. Offline known peer during fast-reconnect probing.
        await tester.pumpWidget(
          MaterialApp(
            home: DeviceHomeView(
              identity: _localIdentity,
              devices: [
                _onlineDevice('peer-online', '客厅手机'),
                _offlineDevice('peer-known', '华为手机'),
              ],
              reconnectingDeviceIds: const {'peer-known'},
              queuedCounts: const {'peer-known': 1},
              onRename: () {},
              onOpenDevice: (_) {},
              onPair: () {},
              onRefresh: () {},
              onOpenSettings: () {},
            ),
          ),
        );

        expect(
          find.byType(Opacity),
          findsNothing,
          reason: 'Offline cards must not wrap in GPU-expensive Opacity(0.6)',
        );
        expect(find.text('常用与附近设备'), findsOneWidget);
        expect(find.text('1'), findsOneWidget);
        expect(find.text('正在连接 · 现在即可直接发送'), findsOneWidget);
        expect(find.text('随时可发 · 对方上线后自动送达'), findsNothing);

        // 2. Probing completes while peer remains offline -> calm WeChat-style copy.
        await tester.pumpWidget(
          MaterialApp(
            home: DeviceHomeView(
              identity: _localIdentity,
              devices: [
                _onlineDevice('peer-online', '客厅手机'),
                _offlineDevice('peer-known', '华为手机'),
              ],
              reconnectingDeviceIds: const {},
              queuedCounts: const {'peer-known': 1},
              onRename: () {},
              onOpenDevice: (_) {},
              onPair: () {},
              onRefresh: () {},
              onOpenSettings: () {},
            ),
          ),
        );

        expect(find.byType(Opacity), findsNothing);
        expect(find.text('正在连接 · 现在即可直接发送'), findsNothing);
        expect(find.text('随时可发 · 对方上线后自动送达'), findsOneWidget);

        // 3. Only live nearby devices -> section title stays '附近设备'.
        await tester.pumpWidget(
          MaterialApp(
            home: DeviceHomeView(
              identity: _localIdentity,
              devices: [_onlineDevice('peer-online', '客厅手机')],
              onRename: () {},
              onOpenDevice: (_) {},
              onPair: () {},
              onRefresh: () {},
              onOpenSettings: () {},
            ),
          ),
        );
        expect(find.text('附近设备'), findsOneWidget);
      },
    );

    testWidgets(
      'ChatPage header reflects probing state and switches cleanly to ready-to-send subtitle',
      (tester) async {
        final isReconnecting = ValueNotifier<bool>(true);
        addTearDown(isReconnecting.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: ChatPage(
              device: _offlineDevice('peer-known', '华为手机'),
              isReconnecting: isReconnecting,
              messages: ValueNotifier<List<ChatMessage>>(const []),
              incomingProgress: ValueNotifier<TransferProgressUpdate?>(null),
              onSendText: (_) async {},
              onSendFiles: (_, _, _) async {},
              onClearConversation: (_) async {},
              onRemoveDevice: () async {},
            ),
          ),
        );

        expect(find.text('正在连接 · 现在即可直接发送'), findsOneWidget);

        isReconnecting.value = false;
        await tester.pump();
        expect(find.text('正在连接 · 现在即可直接发送'), findsNothing);
        expect(find.text('随时可发 · 对方上线后自动送达'), findsOneWidget);
      },
    );

    test(
      'DesktopTrayService throttles window wakeup/restore/focus pulse to 1500ms',
      () async {
        var now = DateTime(2026, 12, 16, 12, 0, 0);
        final tray = DesktopTrayService.forTesting(clock: () => now);
        var pulses = 0;
        tray.onWindowActivated = () => pulses++;

        // Wakeup burst (showWindow + OS restore + OS focus within milliseconds) fires once.
        await tray.showWindow();
        tray.onWindowRestore();
        tray.onWindowFocus();
        expect(pulses, 1);

        // Repeated focus jitter within 1500ms is suppressed.
        now = now.add(const Duration(milliseconds: 400));
        tray.onWindowFocus();
        now = now.add(const Duration(milliseconds: 1099));
        tray.onWindowRestore();
        expect(pulses, 1);

        // At >= 1500ms, the next tray/shortcut wakeup triggers a fresh pulse.
        now = now.add(const Duration(milliseconds: 1));
        tray.onWindowFocus();
        expect(pulses, 2);
      },
    );
  });
}
