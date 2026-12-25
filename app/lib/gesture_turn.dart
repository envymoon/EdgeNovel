import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Real-time eye-gaze ray projection onto the portrait screen (Face ID only).
class GazeStatus {
  final bool depthSupported;
  final bool tracking;
  final double x;
  final double y;
  final double rawY;
  final double progress;
  final bool armed;

  const GazeStatus({
    this.depthSupported = false,
    this.tracking = false,
    this.x = 0.5,
    this.y = 0.5,
    this.rawY = 0.5,
    this.progress = 0.0,
    this.armed = true,
  });
}

/// 隔空翻页: the front camera watched by the phone's own face and hand
/// recognition (AppDelegate.swift, GestureWatch). Nothing is downloaded and
/// nothing is kept; the camera runs only while a reader or the settings page
/// asks for it.
class GestureTurn {
  GestureTurn._() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'gesture':
          final name = call.arguments as String;
          last.value = (name, DateTime.now());
          for (final f in [..._listeners]) {
            f(name);
          }
        case 'seen':
          final m = Map<String, dynamic>.from(call.arguments as Map);
          seen.value = (m['face'] == true, m['hand'] == true);
          angles.value = (
            (m['turn'] as num? ?? 0).toDouble(),
            (m['nod'] as num? ?? 0).toDouble(),
          );
          final depth = m['depth'] == true;
          final hasGaze = m['gazeX'] != null && m['gazeY'] != null;
          gaze.value = GazeStatus(
            depthSupported: depth,
            tracking: hasGaze,
            x: (m['gazeX'] as num? ?? 0.5).toDouble(),
            y: (m['gazeY'] as num? ?? 0.5).toDouble(),
            rawY: (m['gazeRawY'] as num? ?? 0.5).toDouble(),
            progress: (m['gazeProgress'] as num? ?? 0.0).toDouble(),
            armed: m['gazeArmed'] != false,
          );
      }
    });
  }

  static final instance = GestureTurn._();
  static const _channel = MethodChannel('novel/gesture');

  /// iPhone only for now.
  static bool get available =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  /// What each name is called, in the order they are offered.
  static const names = <String, String>{
    'gazeBottom': '视线到页底（实验）',
    'turnLeft': '向左转头',
    'turnRight': '向右转头',
    'nod': '点头',
    'winkLeft': '眨左眼',
    'winkRight': '眨右眼',
    'blink': '闭眼一下',
    'swipeLeft': '向左挥手',
    'swipeRight': '向右挥手',
  };

  final _listeners = <void Function(String)>{};

  /// The last gesture seen, and when.
  final last = ValueNotifier<(String, DateTime)?>(null);

  /// Whether a face and a hand are in view, said twice a second.
  final seen = ValueNotifier<(bool, bool)>((false, false));

  /// How far the head is turned and dropped right now, in degrees.
  final angles = ValueNotifier<(double, double)>((0, 0));

  /// Latest eye-gaze projection onto the portrait screen (Face ID only).
  final gaze = ValueNotifier<GazeStatus>(const GazeStatus());

  var _users = 0;

  /// Start the camera for one more user, looking for [gestures] only (all
  /// when null); the reason it would not, or null.
  Future<String?> start(
    Map<String, int> lines, [
    Iterable<String>? gestures,
  ]) async {
    if (!available) return '此设备暂不支持';
    _users++;
    try {
      await _channel.invokeMethod('start', {
        'gestures': [...(gestures ?? names.keys)],
        ...lines,
      });
      return null;
    } on PlatformException catch (e) {
      _users--;
      return e.message ?? '相机打不开';
    }
  }

  /// Look for these gestures from now on.
  Future<void> watch(Map<String, int> lines, Iterable<String> gestures) async {
    if (_users == 0) return;
    try {
      await _channel.invokeMethod('watch', {
        'gestures': [...gestures],
        ...lines,
      });
    } on PlatformException {
      // Stopped meanwhile.
    }
  }

  /// One user is done; the camera stops when none is left.
  Future<void> stop() async {
    if (_users == 0) return;
    _users--;
    if (_users > 0) return;
    seen.value = (false, false);
    gaze.value = const GazeStatus();
    try {
      await _channel.invokeMethod('stop');
    } on PlatformException {
      // Already stopped.
    }
  }

  void Function() listen(void Function(String) f) {
    _listeners.add(f);
    return () => _listeners.remove(f);
  }
}
