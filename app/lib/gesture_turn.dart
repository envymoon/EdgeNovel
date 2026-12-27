import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Real-time eye-gaze projection & physical screen distance (Face ID iPhone).
class GazeStatus {
  final bool face;
  final bool depthSupported;
  final bool tracking;
  final double x;
  final double y;
  final double rawY;
  final double progress;
  final bool armed;
  final double? distanceCm;

  const GazeStatus({
    this.face = false,
    this.depthSupported = false,
    this.tracking = false,
    this.x = 0.5,
    this.y = 0.5,
    this.rawY = 0.5,
    this.progress = 0.0,
    this.armed = true,
    this.distanceCm,
  });
}

/// 视线翻页 / 阅读距离提醒: TrueDepth infrared tracking on Face ID iPhones
/// (AppDelegate.swift, GestureWatch). Uses named owners (`reader`, `test`) so
/// overlapping lifecycles never leak or prematurely pause the session.
class GestureTurn {
  GestureTurn._() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'gesture':
          last.value = DateTime.now();
          for (final f in [..._listeners]) {
            f();
          }
        case 'seen':
          final m = Map<String, dynamic>.from(call.arguments as Map);
          final face = m['face'] == true;
          final depth = m['depth'] == true;
          final hasGaze = face && m['gazeX'] != null && m['gazeY'] != null;
          gaze.value = GazeStatus(
            face: face,
            depthSupported: depth,
            tracking: hasGaze,
            x: (m['gazeX'] as num? ?? 0.5).toDouble(),
            y: (m['gazeY'] as num? ?? 0.5).toDouble(),
            rawY: (m['gazeRawY'] as num? ?? 0.5).toDouble(),
            progress: (m['gazeProgress'] as num? ?? 0.0).toDouble(),
            armed: m['gazeArmed'] != false,
            distanceCm: face ? (m['distanceCm'] as num?)?.toDouble() : null,
          );
      }
    });
  }

  static final instance = GestureTurn._();
  static const _channel = MethodChannel('novel/gesture');

  /// Face ID iPhones only.
  static bool get available =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  final _listeners = <VoidCallback>{};
  final _owners = <String>{};

  /// Timestamp of the latest bottom-gaze page-turn trigger.
  final last = ValueNotifier<DateTime?>(null);

  /// Latest eye-gaze projection & eye-to-screen distance.
  final gaze = ValueNotifier<GazeStatus>(const GazeStatus());

  /// Start tracking for [owner] with [config]; returns an error reason or null.
  Future<String?> start(String owner, Map<String, int> config) async {
    if (!available) return '此设备暂不支持';
    final wasEmpty = _owners.isEmpty;
    _owners.add(owner);
    try {
      await _channel.invokeMethod('start', config);
      return null;
    } on PlatformException catch (e) {
      if (wasEmpty) _owners.remove(owner);
      return e.message ?? '相机打不开';
    }
  }

  /// Push updated calibration / threshold settings to the running tracker.
  Future<void> watch(Map<String, int> config) async {
    if (_owners.isEmpty) return;
    try {
      await _channel.invokeMethod('watch', config);
    } on PlatformException {
      // Stopped meanwhile.
    }
  }

  /// Release [owner]; the TrueDepth session stops when no owners remain.
  Future<void> stop(String owner) async {
    if (!_owners.remove(owner)) return;
    if (_owners.isNotEmpty) return;
    gaze.value = const GazeStatus();
    try {
      await _channel.invokeMethod('stop');
    } on PlatformException {
      // Already stopped.
    }
  }

  VoidCallback listen(VoidCallback f) {
    _listeners.add(f);
    return () => _listeners.remove(f);
  }
}
