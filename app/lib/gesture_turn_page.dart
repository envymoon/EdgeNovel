import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';

import 'app_localizations.dart';
import 'gesture_turn.dart';
import 'theme.dart';

/// 视线翻页（实验）: full-screen live gaze dot overlay + bottom-anchored test &
/// one-button calibration panel.
class GestureTurnPage extends StatefulWidget {
  final ReadingSettings settings;

  const GestureTurnPage({super.key, required this.settings});

  @override
  State<GestureTurnPage> createState() => _GestureTurnPageState();
}

class _GestureTurnPageState extends State<GestureTurnPage> {
  static const int _defaultSpan = 650;
  static const int _maxSamples = 90;

  String? _error;
  var _started = false;
  var _calibrating = false;
  var _triggerCount = 0;
  var _flash = false;
  Timer? _flashTimer;

  // Rolling rawY samples collected while calibrating (bottom-only anchor).
  final List<double> _samples = [];
  int? _pendingBottom;
  DateTime _lastCalPush = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    GestureTurn.instance.last.addListener(_onTrigger);
    GestureTurn.instance.gaze.addListener(_onGazeSample);
    widget.settings.addListener(_onConfigChanged);
    unawaited(_start());
  }

  void _onConfigChanged() {
    if (_started) {
      unawaited(GestureTurn.instance.watch(_effectiveConfig()));
    }
  }

  Map<String, int> _effectiveConfig() {
    final cfg = Map<String, int>.from(widget.settings.gazeConfig);
    if (_calibrating && _pendingBottom != null) {
      cfg['gazeBottom'] = _pendingBottom!;
      cfg['gazeTop'] = _pendingBottom! - _defaultSpan;
    }
    return cfg;
  }

  Future<void> _start() async {
    final failed = await GestureTurn.instance.start(_effectiveConfig());
    if (!mounted) {
      if (failed == null) unawaited(GestureTurn.instance.stop());
      return;
    }
    setState(() {
      _error = failed;
      _started = failed == null;
    });
  }

  void _onGazeSample() {
    if (!_calibrating || !_started) return;
    final g = GestureTurn.instance.gaze.value;
    if (!g.tracking) return;
    _samples.add(g.rawY);
    if (_samples.length > _maxSamples) {
      _samples.removeAt(0);
    }
    if (_samples.length < 5) return;
    final now = DateTime.now();
    if (now.difference(_lastCalPush).inMilliseconds < 180) return;
    _lastCalPush = now;

    // Use the 80th percentile so brief glances away or single outliers do not
    // skew the reader's true bottom-of-page gaze anchor.
    final sorted = List<double>.of(_samples)..sort();
    final idx = ((sorted.length - 1) * 0.80).round().clamp(0, sorted.length - 1);
    final bottom = (sorted[idx] * 1000).round().clamp(-1500, 2500);
    if (_pendingBottom == null || (bottom - _pendingBottom!).abs() >= 6) {
      _pendingBottom = bottom;
      unawaited(GestureTurn.instance.watch(_effectiveConfig()));
    }
  }

  void _startCalibration() {
    HapticFeedback.selectionClick();
    _samples.clear();
    _pendingBottom = null;
    setState(() {
      _calibrating = true;
      _triggerCount = 0;
      _flash = false;
    });
  }

  void _finishCalibration() {
    HapticFeedback.mediumImpact();
    final bottom = _pendingBottom;
    setState(() {
      _calibrating = false;
    });
    if (bottom != null) {
      widget.settings.setGazeConfig(
        gazeBottom: bottom,
        gazeTop: bottom - _defaultSpan,
      );
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('校准已完成并保存')));
    }
  }

  void _resetCalibration() {
    _samples.clear();
    _pendingBottom = null;
    setState(() => _calibrating = false);
    widget.settings.setGazeConfig(
      gazeTop: ReadingSettings.defaultGazeTop,
      gazeBottom: ReadingSettings.defaultGazeBottom,
    );
  }

  void _onTrigger() {
    if (!mounted) return;
    HapticFeedback.lightImpact();
    _flashTimer?.cancel();
    setState(() {
      _triggerCount++;
      _flash = true;
    });
    _flashTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _flash = false);
    });
  }

  @override
  void dispose() {
    _flashTimer?.cancel();
    GestureTurn.instance.last.removeListener(_onTrigger);
    GestureTurn.instance.gaze.removeListener(_onGazeSample);
    widget.settings.removeListener(_onConfigChanged);
    if (_started) unawaited(GestureTurn.instance.stop());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final t = s.theme;
        final accent = Theme.of(context).colorScheme.primary;
        final bottomPct = (100 - s.gestureGazeLine).clamp(5, 55);
        return Stack(
          children: [
            Scaffold(
              backgroundColor: t.background,
              appBar: AppBar(
                backgroundColor: t.background,
                surfaceTintColor: Colors.transparent,
                iconTheme: IconThemeData(color: t.muted),
                title: Text(
                  '视线翻页（实验）',
                  style: TextStyle(color: t.text, fontSize: 17),
                ),
                actions: [
                  if (s.gazeCalibrated && !_calibrating)
                    TextButton(
                      onPressed: _resetCalibration,
                      child: const Text('重置校准'),
                    ),
                ],
              ),
              body: Column(
                children: [
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                      children: [
                        if (_error != null)
                          Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: t.surface,
                              border: Border.all(
                                color: const Color(0xFFB3574D)
                                    .withValues(alpha: 0.45),
                              ),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Text(
                              _error!,
                              style: const TextStyle(
                                color: Color(0xFFB3574D),
                                fontSize: 13,
                              ),
                            ),
                          ),
                        Material(
                          clipBehavior: Clip.antiAlias,
                          color: t.surface,
                          shape: RoundedRectangleBorder(
                            side: BorderSide(color: t.outline),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Column(
                            children: [
                              SwitchListTile(
                                title: Text(
                                  '在阅读时开启',
                                  style: TextStyle(color: t.text, fontSize: 14),
                                ),
                                subtitle: Text(
                                  '看到页底并停留片刻自动翻到下一页',
                                  style: TextStyle(
                                    color: t.muted,
                                    fontSize: 12,
                                  ),
                                ),
                                value: s.gestureTurn,
                                onChanged: s.setGestureTurn,
                              ),
                              Divider(height: 1, color: t.outline),
                              SwitchListTile(
                                title: Text(
                                  '仅右下角触发',
                                  style: TextStyle(color: t.text, fontSize: 14),
                                ),
                                subtitle: Text(
                                  '开启后需看向页底偏右区域才触发',
                                  style: TextStyle(
                                    color: t.muted,
                                    fontSize: 12,
                                  ),
                                ),
                                value: s.gestureGazeCorner,
                                onChanged: (v) =>
                                    s.setGazeConfig(gazeCorner: v),
                              ),
                              Divider(height: 1, color: t.outline),
                              _slider(
                                t,
                                '页底触发区',
                                '底部 $bottomPct%',
                                bottomPct,
                                5,
                                55,
                                (v) => s.setGazeConfig(gazeLine: 100 - v),
                              ),
                              Divider(height: 1, color: t.outline),
                              _slider(
                                t,
                                '页底停留时长',
                                '${(s.gestureGazeHold / 1000).toStringAsFixed(2)} 秒',
                                s.gestureGazeHold ~/ 50,
                                5,
                                30,
                                (v) => s.setGazeConfig(gazeHold: v * 50),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  _bottomTestPanel(t, s, accent),
                ],
              ),
            ),
            // Full-screen live gaze dot + bottom trigger zone overlay.
            Positioned.fill(
              child: IgnorePointer(
                child: ValueListenableBuilder<GazeStatus>(
                  valueListenable: GestureTurn.instance.gaze,
                  builder: (context, g, _) => CustomPaint(
                    painter: _FullScreenGazePainter(
                      gaze: g,
                      line: s.gestureGazeLine / 100.0,
                      cornerOnly: s.gestureGazeCorner,
                      accent: accent,
                      flashing: _flash,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _bottomTestPanel(
    ReadingTheme t,
    ReadingSettings s,
    Color accent,
  ) => SafeArea(
    top: false,
    child: ValueListenableBuilder<GazeStatus>(
      valueListenable: GestureTurn.instance.gaze,
      builder: (context, g, _) {
        final pctX = (g.x * 100).round().clamp(0, 100);
        final pctY = (g.y * 100).round().clamp(0, 100);
        final String headline;
        if (_flash) {
          headline = '已触发翻页（第 $_triggerCount 次）';
        } else if (!_started) {
          headline = '正在启动面容追踪…';
        } else if (!g.face) {
          headline = '请正对屏幕以追踪视线';
        } else if (g.progress > 0.04) {
          headline = '命中页底 · 正在充能翻页…';
        } else if (_calibrating) {
          headline = '校准中 · 盯住下方尝试触发几次翻页';
        } else {
          headline = '页底测试区';
        }

        final String subtitle = _calibrating
            ? '确认能顺利触发几次后，点击「校准完毕」（当前 Y $pctY% · X $pctX%）'
            : g.tracking
                ? '点击「开始校准」，盯住这里尝试触发几次翻页后再点「校准完毕」（Y $pctY% · X $pctX%）'
                : '点击「开始校准」，盯住下方测试区尝试触发几次翻页后再点「校准完毕」';

        return Container(
          margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: _flash
                ? accent.withValues(alpha: 0.16)
                : t.surface.withValues(alpha: 0.94),
            border: Border.all(
              color: _flash || _calibrating
                  ? accent
                  : accent.withValues(alpha: 0.45),
              width: _flash || _calibrating ? 1.8 : 1.2,
            ),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '“他合上书卷，目光落在这一页的最后一行字上。”',
                style: TextStyle(
                  color: t.text.withValues(alpha: 0.85),
                  fontSize: 13.5,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          headline,
                          style: TextStyle(
                            color: _flash || _calibrating ? accent : t.text,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          subtitle,
                          style: TextStyle(
                            color: t.muted,
                            fontSize: 11.5,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  _calibrating
                      ? FilledButton(
                          onPressed: _finishCalibration,
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                          ),
                          child: const Text(
                            '校准完毕',
                            style: TextStyle(fontSize: 12),
                          ),
                        )
                      : FilledButton.tonal(
                          onPressed: _started ? _startCalibration : null,
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                          ),
                          child: Text(
                            s.gazeCalibrated ? '重新校准' : '开始校准',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  minHeight: 6,
                  value: _flash ? 1.0 : g.progress.clamp(0.0, 1.0),
                  backgroundColor: t.muted.withValues(alpha: 0.15),
                  valueColor: AlwaysStoppedAnimation(accent),
                ),
              ),
            ],
          ),
        );
      },
    ),
  );

  Widget _slider(
    ReadingTheme t,
    String title,
    String value,
    int at,
    int min,
    int max,
    ValueChanged<int> onChanged,
  ) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(title, style: TextStyle(color: t.text, fontSize: 14)),
            ),
            Text(value, style: TextStyle(color: t.muted, fontSize: 13)),
          ],
        ),
        Slider(
          value: at.clamp(min, max).toDouble(),
          min: min.toDouble(),
          max: max.toDouble(),
          divisions: max - min,
          onChanged: (v) => onChanged(v.round()),
        ),
      ],
    ),
  );
}

class _FullScreenGazePainter extends CustomPainter {
  final GazeStatus gaze;
  final double line;
  final bool cornerOnly;
  final Color accent;
  final bool flashing;

  const _FullScreenGazePainter({
    required this.gaze,
    required this.line,
    required this.cornerOnly,
    required this.accent,
    required this.flashing,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final topY = (line * size.height).clamp(0.0, size.height);
    final leftX = cornerOnly ? size.width * 0.52 : 0.0;
    final zoneRect = Rect.fromLTRB(leftX, topY, size.width, size.height);
    canvas.drawRect(
      zoneRect,
      Paint()..color = accent.withValues(alpha: flashing ? 0.14 : 0.07),
    );
    canvas.drawLine(
      Offset(leftX, topY),
      Offset(size.width, topY),
      Paint()
        ..color = accent.withValues(alpha: 0.55)
        ..strokeWidth = 1.4,
    );
    if (cornerOnly) {
      canvas.drawLine(
        Offset(leftX, topY),
        Offset(leftX, size.height),
        Paint()
          ..color = accent.withValues(alpha: 0.55)
          ..strokeWidth = 1.4,
      );
    }

    if (!gaze.tracking) return;

    final dx = gaze.x.clamp(0.02, 0.98) * size.width;
    final dy = gaze.y.clamp(0.02, 0.98) * size.height;
    final center = Offset(dx, dy);

    canvas.drawCircle(
      center,
      18,
      Paint()..color = accent.withValues(alpha: 0.16),
    );

    if (gaze.progress > 0.02) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: 18),
        -math.pi / 2,
        2 * math.pi * gaze.progress.clamp(0.0, 1.0),
        false,
        Paint()
          ..color = accent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.2
          ..strokeCap = StrokeCap.round,
      );
    }

    canvas.drawCircle(center, 7, Paint()..color = accent);
    canvas.drawCircle(
      center,
      2.5,
      Paint()..color = Colors.white.withValues(alpha: 0.9),
    );
  }

  @override
  bool shouldRepaint(_FullScreenGazePainter oldDelegate) =>
      oldDelegate.gaze != gaze ||
      oldDelegate.line != line ||
      oldDelegate.cornerOnly != cornerOnly ||
      oldDelegate.accent != accent ||
      oldDelegate.flashing != flashing;
}
