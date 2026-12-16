import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/chat/chat_message.dart';
import 'package:lan_transfer/src/chat/chat_read_store.dart';
import 'package:lan_transfer/src/pairing/pairing_endpoint.dart';
import 'package:lan_transfer/src/remote/remote_access_settings.dart';
import 'package:lan_transfer/src/settings/app_settings.dart';
import 'package:lan_transfer/src/settings/settings_page.dart';
import 'package:lan_transfer/src/voice/speech_hotwords.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('chat read marks survive a restart and never invent unread', () async {
    final store = ChatReadStore();
    expect(await store.load(), isEmpty);

    final seenAt = DateTime.utc(2026, 12, 1, 8, 44);
    await store.save({'phone': seenAt});
    final reloaded = await ChatReadStore().load();
    expect(reloaded['phone']?.toUtc(), seenAt);

    // A conversation that was never opened has no mark, so the chat shows no
    // "N 条新消息" bar for the whole existing history.
    expect(reloaded.containsKey('laptop'), isFalse);
  });

  test('remote access requires encrypted WSS and strong secrets', () {
    const insecure = RemoteAccessSettings(
      enabled: true,
      relayUrl: 'ws://relay.example.com/v1/relay',
      accessToken: '123456789012345678901234',
      familySecret: 'family-secret',
    );
    expect(insecure.validate, throwsFormatException);

    const secure = RemoteAccessSettings(
      enabled: true,
      relayUrl: 'wss://relay.example.com/v1/relay',
      accessToken: '123456789012345678901234',
      familySecret: 'family-secret',
    );
    expect(secure.validate, returnsNormally);
    expect(
      const RemoteAccessSettings(
        enabled: true,
        relayUrl: 'wss://relay.example.com/v1/relay',
        accessToken: ' 123456789012345678901234',
        familySecret: 'family-secret',
      ).validate,
      throwsFormatException,
    );
    expect(
      familySecretCheckCode('family-secret'),
      familySecretCheckCode(' family-secret '),
    );
  });

  test('family secret check code ignores surrounding whitespace', () {
    expect(
      familySecretCheckCode('same-family-secret'),
      familySecretCheckCode('  same-family-secret  '),
    );
    expect(
      familySecretCheckCode('same-family-secret'),
      isNot(familySecretCheckCode('different-family-secret')),
    );
  });

  testWidgets('remote secrets can be revealed and compared by check code', (
    tester,
  ) async {
    const remote = RemoteAccessSettings(
      enabled: true,
      relayUrl: 'wss://relay.example.com/v1/relay',
      accessToken: '123456789012345678901234',
      familySecret: 'same-family-secret',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          initialSettings: const AppSettings(),
          saveSettings: (_) async {},
          initialRemoteSettings: remote,
          saveRemoteSettings: (_) async {},
        ),
      ),
    );

    await tester.scrollUntilVisible(
      find.text('已启用 VPS 中转'),
      250,
      scrollable: find.byType(Scrollable),
    );
    await tester.ensureVisible(find.text('已启用 VPS 中转'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('已启用 VPS 中转'));
    await tester.pumpAndSettle();

    final tokenField = find.byKey(const Key('remote_access_token_field'));
    final secretField = find.byKey(const Key('remote_family_secret_field'));
    expect(tester.widget<TextField>(tokenField).obscureText, isTrue);
    expect(tester.widget<TextField>(secretField).obscureText, isTrue);
    expect(
      find.textContaining(familySecretCheckCode(remote.familySecret)),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('remote_access_token_visibility')));
    await tester.tap(find.byKey(const Key('remote_family_secret_visibility')));
    await tester.pump();
    expect(tester.widget<TextField>(tokenField).obscureText, isFalse);
    expect(tester.widget<TextField>(secretField).obscureText, isFalse);
  });

  test('persists theme and custom receive locations', () async {
    final store = AppSettingsStore();
    const expected = AppSettings(
      themeColor: AppThemeColor.purple,
      themeMode: AppThemeMode.dark,
      launchAtStartup: true,
      windowsSaveDirectory: r'D:\猛人快传',
      androidTreeUri: 'content://tree/downloads',
      androidSaveLabel: '我的接收文件',
      speechModel: SpeechModelKind.qwen3Asr,
      speechHotwords: '猛人快传,Qwen3-ASR',
      useQingjianHotwords: false,
    );

    await store.save(expected);
    final loaded = await store.load();

    expect(loaded.themeColor, AppThemeColor.purple);
    expect(loaded.themeMode, AppThemeMode.dark);
    expect(loaded.launchAtStartup, isTrue);
    expect(loaded.windowsSaveDirectory, r'D:\猛人快传');
    expect(loaded.androidTreeUri, 'content://tree/downloads');
    expect(loaded.androidSaveLabel, '我的接收文件');
    expect(loaded.speechModel, SpeechModelKind.qwen3Asr);
    expect(loaded.speechHotwords, '猛人快传,Qwen3-ASR');
    expect(loaded.useQingjianHotwords, isFalse);
  });

  test('persists system file URI without treating it as cache', () async {
    final store = ChatHistoryStore();
    final message = ChatMessage(
      id: 'message-1',
      peerId: 'phone-1',
      peerName: '测试手机',
      senderId: 'phone-1',
      senderName: '测试手机',
      kind: ChatMessageKind.file,
      sentAt: DateTime.utc(2026, 8, 22),
      isOutgoing: false,
      fileName: '视频.mp4',
      contentUri: 'content://downloads/video',
      displayLocation: '系统下载/猛人快传/视频.mp4',
      fileSize: 1024,
    );

    await store.save([message]);
    final loaded = (await store.load()).single;

    expect(loaded.contentUri, message.contentUri);
    expect(loaded.displayLocation, message.displayLocation);
    expect(loaded.isCache, isFalse);
  });


  test('chat timestamps are saved as UTC so a timezone change keeps them', () {
    // 08:44 local on this computer, exactly what used to be written as "08:44"
    // without a zone and later read as 08:44 in another country.
    final local = DateTime(2026, 12, 1, 8, 44, 30, 643);
    final message = ChatMessage(
      id: 'm-time',
      peerId: 'phone-1',
      peerName: '测试手机',
      senderId: 'phone-1',
      senderName: '测试手机',
      kind: ChatMessageKind.file,
      sentAt: local,
      isOutgoing: false,
      fileName: 'S61201-08290520.png',
      filePath: r'C:\Users\me\Downloads\S61201-08290520.png',
      fileSize: 285019,
    );

    final json = message.toJson();
    expect(json['sentAt'], endsWith('Z'));

    final restored = ChatMessage.tryFromJson(jsonDecode(jsonEncode(json)));
    expect(restored, isNotNull);
    expect(restored!.sentAt.isUtc, isTrue);
    expect(restored.sentAt.isAtSameMomentAs(local), isTrue);
  });

  test('legacy wall-clock values that landed in the future no longer do', () {
    // Written before v1.12.2: local wall clock, no zone. Re-reading it on a
    // computer that changed timezone used to put old pictures at the newest
    // end of the chat.
    final future = DateTime.now().add(const Duration(hours: 12));
    final raw = <String, Object?>{
      'id': 'legacy-future',
      'peerId': 'phone-1',
      'peerName': '测试手机',
      'senderId': 'phone-1',
      'senderName': '测试手机',
      'kind': 'file',
      'sentAt': future.toIso8601String(),
      'isOutgoing': false,
      'fileName': 'S61201-08290520.png',
      'filePath': '',
      'fileSize': 1,
    };

    final message = ChatMessage.tryFromJson(raw);
    expect(message, isNotNull);
    expect(message!.sentAt.isBefore(DateTime.now()), isTrue);
    // It keeps the wall-clock time and moves back a whole day at most.
    expect(
      DateTime.now().difference(message.sentAt).inHours,
      lessThan(48),
    );
  });

  test('legacy wall-clock values in the past keep their local time', () {
    final past = DateTime(2026, 11, 5, 10, 54, 31);
    final raw = <String, Object?>{
      'id': 'legacy-past',
      'peerId': 'phone-1',
      'peerName': '测试手机',
      'senderId': 'phone-1',
      'senderName': '测试手机',
      'kind': 'file',
      'sentAt': past.toIso8601String(),
      'isOutgoing': false,
      'fileName': 'old.png',
      'filePath': '',
      'fileSize': 1,
    };

    final message = ChatMessage.tryFromJson(raw);
    expect(message!.sentAt.isAtSameMomentAs(past), isTrue);
  });

  test('persists removed device IDs', () async {
    final store = RemovedDeviceStore();
    await store.save({'phone-1', 'laptop-2'});
    expect(await store.load(), {'phone-1', 'laptop-2'});

    await store.saveEntries(const [
      RemovedDeviceEntry(deviceId: 'phone-1', displayName: '测试手机'),
    ]);
    final entry = (await store.loadEntries()).single;
    expect(entry.deviceId, 'phone-1');
    expect(entry.displayName, '测试手机');
  });

  testWidgets('settings lists and restores removed devices', (tester) async {
    String? restoredDeviceId;
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          initialSettings: const AppSettings(),
          saveSettings: (_) async {},
          removedDevices: const [
            RemovedDeviceEntry(
              deviceId: 'phone-removed-0123456789',
              displayName: '已移除测试手机',
            ),
          ],
          restoreRemovedDevice: (deviceId) async {
            restoredDeviceId = deviceId;
          },
          restoreAllRemovedDevices: () async {},
        ),
      ),
    );

    final row = find.byKey(
      const Key('removed_device_phone-removed-0123456789'),
    );
    await tester.scrollUntilVisible(
      row,
      220,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('已移除测试手机'), findsOneWidget);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: row, matching: find.text('恢复')));
    await tester.pumpAndSettle();

    expect(restoredDeviceId, 'phone-removed-0123456789');
    await tester.scrollUntilVisible(
      find.byKey(const Key('removed_devices_summary')),
      -220,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('没有已移除设备；移除后可在这里恢复'), findsOneWidget);
  });

  testWidgets('settings explains hotspot connection and 5 GHz speed', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          initialSettings: const AppSettings(),
          saveSettings: (_) async {},
        ),
      ),
    );

    if (Platform.isWindows) {
      await tester.scrollUntilVisible(
        find.byKey(const Key('diagnostics_section')),
        220,
        scrollable: find.byType(Scrollable),
      );
      expect(find.text('导出诊断日志'), findsOneWidget);
      expect(find.text('清除诊断日志'), findsOneWidget);
    }

    await tester.scrollUntilVisible(
      find.text('公网远程传输'),
      220,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('公网远程传输'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('传输时始终显示实际网络路线'),
      180,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('传输时始终显示实际网络路线'), findsOneWidget);
    // Help entries start collapsed and open on tap.
    expect(find.textContaining('并不表示本次扫描了二维码'), findsNothing);
    // It may stop at the bottom edge; bring it fully on screen before tapping.
    await tester.ensureVisible(find.text('传输时始终显示实际网络路线'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('传输时始终显示实际网络路线'));
    await tester.pumpAndSettle();
    expect(find.textContaining('并不表示本次扫描了二维码'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('连接注意事项'),
      260,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('使用帮助'), findsOneWidget);
    expect(find.text('手机热点互传'), findsOneWidget);

    // Public relay setup is explained step by step with a link to the guide.
    final remoteHelp = find.byKey(const Key('remote_setup_help'));
    await tester.ensureVisible(remoteHelp);
    await tester.pumpAndSettle();
    await tester.tap(find.text('公网远程传输怎么配置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('wss://你的域名/v1/relay'), findsOneWidget);
    expect(find.textContaining('家庭口令校验码'), findsOneWidget);
    expect(find.text('查看完整部署指南'), findsOneWidget);

    expect(find.text('大文件请使用 5 GHz 热点'), findsOneWidget);
    expect(find.text('连接注意事项'), findsOneWidget);

    // The author and project page sit at the very top (moved there by user
    // request), so scroll back up to them.
    await tester.scrollUntilVisible(
      find.byKey(const Key('about_github')),
      -300,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('作者 longpeng1413'), findsOneWidget);
    expect(
      find.text('github.com/longpeng1413/mengren-kuaichuan'),
      findsOneWidget,
    );
    expect(find.text('默认纯局域网传输，不经过公网服务器'), findsNothing);
  });
}
