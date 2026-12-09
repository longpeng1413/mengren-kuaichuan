import 'dart:io';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer/src/chat/chat_camera_page.dart';

const _front = CameraDescription(
  name: 'front',
  lensDirection: CameraLensDirection.front,
  sensorOrientation: 270,
);
const _rear = CameraDescription(
  name: 'rear',
  lensDirection: CameraLensDirection.back,
  sensorOrientation: 90,
);

class _FakeCamera extends CameraPlatform {
  _FakeCamera(this.cameras);

  final List<CameraDescription> cameras;
  final List<CameraDescription> opened = [];
  final List<int> released = [];
  final List<String> recordings = [];

  @override
  Future<List<CameraDescription>> availableCameras() async => cameras;

  @override
  Future<int> createCameraWithSettings(
    CameraDescription cameraDescription,
    MediaSettings mediaSettings,
  ) async {
    opened.add(cameraDescription);
    return opened.length - 1;
  }

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {}

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      Stream.value(
        CameraInitializedEvent(
          cameraId,
          640,
          480,
          ExposureMode.auto,
          false,
          FocusMode.auto,
          false,
        ),
      );

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => Stream.multi((_) {});

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  Widget buildPreview(int cameraId) => Text(opened[cameraId].name);

  @override
  Future<void> startVideoCapturing(VideoCaptureOptions options) async {
    recordings.add(opened[options.cameraId].name);
  }

  @override
  Future<XFile> stopVideoRecording(int cameraId) async =>
      XFile('${Directory.systemTemp.path}/unused-camera-test-${DateTime.now().microsecondsSinceEpoch}.mp4');

  @override
  Future<void> dispose(int cameraId) async => released.add(cameraId);
}

void main() {
  _FakeCamera useCameras(List<CameraDescription> cameras) {
    final previous = CameraPlatform.instance;
    final fake = _FakeCamera(cameras);
    CameraPlatform.instance = fake;
    addTearDown(() => CameraPlatform.instance = previous);
    return fake;
  }

  testWidgets('photo preview switches rear to front and back', (tester) async {
    final fake = useCameras([_front, _rear]);
    await tester.pumpWidget(
      const MaterialApp(home: ChatCameraPage(video: false)),
    );
    await tester.pumpAndSettle();
    expect(find.text('rear'), findsOneWidget);
    final flip = find.byTooltip('切换前后摄像头');
    await tester.tap(flip);
    await tester.pumpAndSettle();
    expect(find.text('front'), findsOneWidget);
    await tester.tap(flip);
    await tester.pumpAndSettle();
    expect(find.text('rear'), findsOneWidget);
    expect(fake.opened, [_rear, _front, _rear]);
    expect(fake.released, [0, 1]);
  });

  testWidgets('records from the selected front camera and waits for Send', (
    tester,
  ) async {
    final fake = useCameras([_rear, _front]);
    await tester.pumpWidget(
      const MaterialApp(home: ChatCameraPage(video: true)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('切换前后摄像头'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始录像'));
    await tester.pumpAndSettle();
    expect(fake.recordings, ['front']);
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.cameraswitch_outlined),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('停止录像'));
    await tester.pumpAndSettle();
    expect(find.text('录像已完成'), findsOneWidget);
    expect(find.text('发送'), findsOneWidget);
  });

  testWidgets('a single front camera stays usable', (tester) async {
    useCameras([_front]);
    await tester.pumpWidget(
      const MaterialApp(home: ChatCameraPage(video: false)),
    );
    await tester.pumpAndSettle();
    expect(find.text('front'), findsOneWidget);
    expect(find.byTooltip('切换前后摄像头'), findsNothing);
    expect(find.text('拍照'), findsNWidgets(2));
  });
}
