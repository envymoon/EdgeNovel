import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel/gesture_turn.dart';
import 'package:novel/gesture_turn_page.dart';
import 'package:novel/theme.dart';

const _channel = MethodChannel('novel/gesture');

/// What the phone would say over the channel.
Future<void> _say(String method, Object? arguments) => TestDefaultBinaryMessengerBinding
    .instance
    .defaultBinaryMessenger
    .handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );

void main() {
  testWidgets('the gaze test page runs TrueDepth, shows triggers, and saves settings', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      calls.add(call.method);
      return null;
    });
    GestureTurn.instance; // installs its handler
    final settings = ReadingSettings();
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(home: GestureTurnPage(settings: settings)),
    );
    await tester.pump();
    expect(calls, ['start']);

    await _say('seen', {
      'face': true,
      'depth': true,
      'gazeX': 0.55,
      'gazeY': 0.88,
      'gazeRawY': 0.65,
      'gazeProgress': 0.5,
      'gazeArmed': true,
    });
    await _say('gesture', 'gazeBottom');
    await tester.pump();
    expect(find.text('已触发翻页（第 1 次）'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已触发翻页（第 1 次）'), findsNothing);

    await tester.tap(find.byType(Switch).first);
    await tester.pump();
    expect(settings.gestureTurn, isTrue);

    await tester.pumpWidget(const SizedBox());
    expect(calls.toSet(), {'start', 'watch', 'stop'});
    expect(calls.first, 'start');
    expect(calls.last, 'stop');
    debugDefaultTargetPlatformOverride = null;
  });
}
