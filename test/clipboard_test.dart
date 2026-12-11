import 'package:bluetooth_communicator/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_permission_handler.dart';

const _controlChannel = MethodChannel(
  'com.rouddy.bluetooth_communicator/bluetooth_control',
);
const _eventsChannel = EventChannel(
  'com.rouddy.bluetooth_communicator/bluetooth_events',
);

void main() {
  late List<MethodCall> nativeCalls;

  Future<BleAppController> openDevicePage(WidgetTester tester, {bool connected = true}) async {
    nativeCalls = [];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_controlChannel, (call) async {
      nativeCalls.add(call);
      return null;
    });
    messenger.setMockStreamHandler(
      _eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(_controlChannel, null);
      messenger.setMockStreamHandler(_eventsChannel, null);
    });
    PermissionHandlerPlatform.instance = FakePermissionHandler();
    SharedPreferences.setMockInitialValues({});
    final controller = BleAppController();
    await tester.pumpWidget(MyApp(controller: controller));
    await controller.initialize();
    await nativeEvent(tester, {
      'type': 'peers',
      'peers': [
        {'deviceId': 'AA:AA', 'name': 'Peer', 'peerId': 'pa', 'state': 'paired', 'connected': connected},
      ],
    });
    await tester.tap(find.text('Peer'));
    await tester.pumpAndSettle();
    return controller;
  }

  Future<void> clipboardEvent(WidgetTester tester, Map<String, dynamic> event) =>
      nativeEvent(tester, {'type': 'clipboard', 'deviceId': 'AA:AA', ...event});

  testWidgets('sends the local clipboard and reports immediate delivery', (tester) async {
    await openDevicePage(tester);
    expect(find.text('이 기기의 클립보드를 상대 기기에 보냅니다'), findsOneWidget);

    await tester.tap(find.text('클립보드 보내기'));
    await tester.pump();
    expect(nativeCalls.last.method, 'sendClipboard');
    expect(nativeCalls.last.arguments, {'deviceId': 'AA:AA'});
    expect(find.text('보내는 중…'), findsOneWidget);

    await clipboardEvent(tester, {'result': 'finished', 'status': 0});
    expect(find.text('Peer에 클립보드를 보냈습니다.'), findsOneWidget);
    expect(find.text('보내는 중…'), findsNothing);
  });

  testWidgets('queues a send to a disconnected peer and tracks its peer ID across reconnect', (tester) async {
    final controller = await openDevicePage(tester, connected: false);
    await tester.tap(find.text('클립보드 보내기'));
    await tester.pump();
    expect(nativeCalls.last.method, 'sendClipboard');
    await clipboardEvent(tester, {'result': 'queued', 'peerId': 'pa'});
    expect(controller.clipboardTransferFor('AA:AA'), ClipboardSendState.queued);
    expect(find.textContaining('대기 중인 내용을 바꿀 수 있습니다'), findsOneWidget);

    await nativeEvent(tester, {
      'type': 'clipboard', 'deviceId': 'BB:BB', 'peerId': 'pa', 'result': 'finished', 'status': 7,
    });
    expect(controller.clipboardTransferFor('AA:AA'), isNull);
    expect(find.textContaining('앱을 열면 받은 텍스트가 클립보드에 복사됩니다.'), findsOneWidget);
  });

  testWidgets('reports an unsupported peer and local clipboard errors', (tester) async {
    await openDevicePage(tester);
    await tester.tap(find.text('클립보드 보내기'));
    await tester.pump();
    await clipboardEvent(tester, {'result': 'empty'});
    expect(find.text('이 기기의 클립보드가 비어 있습니다.'), findsOneWidget);
    await tester.tap(find.text('클립보드 보내기'));
    await tester.pump();
    await clipboardEvent(tester, {'result': 'finished', 'status': 2});
    expect(find.text('Peer의 앱을 업데이트해야 클립보드를 보낼 수 있습니다.'), findsOneWidget);
  });

  testWidgets('sharing can be turned off in the settings, and stays off', (tester) async {
    final controller = await openDevicePage(tester);
    expect(nativeCalls.firstWhere((call) => call.method == 'setClipboardSharing').arguments, {'enabled': true});
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings));
    await tester.pumpAndSettle();

    await tester.tap(find.text('클립보드 받기'));
    await tester.pumpAndSettle();

    expect(controller.clipboardSharing, isFalse);
    expect(nativeCalls.last.method, 'setClipboardSharing');
    expect(nativeCalls.last.arguments, {'enabled': false});
    final restarted = BleAppController();
    nativeCalls.clear();
    await restarted.initialize();
    expect(nativeCalls.firstWhere((call) => call.method == 'setClipboardSharing').arguments, {'enabled': false});
  });
}

Future<void> nativeEvent(WidgetTester tester, Map<String, dynamic> event) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'com.rouddy.bluetooth_communicator/bluetooth_events',
    const StandardMethodCodec().encodeSuccessEnvelope(event),
    (_) {},
  );
  await tester.pump();
}
