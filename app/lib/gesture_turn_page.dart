import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';

import 'app_localizations.dart';
import 'gesture_turn.dart';
import 'theme.dart';

/// 视线翻页（实验）: full-screen live gaze dot overlay + bottom-anchored test &
/// calibration zone so the reader sees live trigger feedback right where they
/// are looking at the bottom of the screen.
class GestureTurnPage extends StatefulWidget {
  final ReadingSettings settings;

  const GestureTurnPage({super.key, required this.settings});

  @override
  State<GestureTurnPage> createState() => _GestureTurnPageState();
}

class _GestureTurnPageState extends State<GestureTurnPage> {
  String? _error;
  var _started = false;
  var _triggerCount = 0;
  var _flash = false;
  Timer? _flashTimer;

  @override
  void initState() {
    super.initState();
    GestureTurn.instance.last.addListener(_onTrigger);
    widget.settings.addListener(_onConfigChanged);
    unawaited(_start());
  }

  void _onConfigChanged() {
    if (_started) {
      unawaited(GestureTurn.instance.watch(widget.settings.gazeConfig));
    }
  }

  Future<void> _start() async {
    final failed = await GestureTurn.instance.start(widget.settings.gazeConfig);
    if (!mounted) {
      if (failed == null) unawaited(GestureTurn.instance.stop());
      return;
    }
    setState(() {
      _error = failed;
      _started = failed == null;
    });
  }

  void _onTrigger() {
    if (!mounted) return;
    HapticFeedback.lightImpact();
    _flashTimer?.cancel();
    setState(() {
      _triggerCount++;
      _flash = true;
    });
    _flashTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _flash = false);
    });
  }

  void _calibrateTop(GazeStatus g) {
    final s = widget.settings;
    final top = (g.rawY * 1000).round();
    final bottom = s.gestureGazeBottom <= top + 180
        ? top + 550
        : s.gestureGazeBottom;
    s.setGazeConfig(gazeTop: top, gazeBottom: bottom);
    HapticFeedback.selectionClick();
  }

  void _calibrateBottom(GazeStatus g) {
    final s = widget.settings;
    final bottom = (g.rawY * 1000).round();
    final top = bottom <= s.gestureGazeTop + 180
        ? bottom - 550
        : s.gestureGazeTop;
    s.setGazeConfig(gazeTop: top, gazeBottom: bottom);
    HapticFeedback.selectionClick();
  }

  void _resetCalibration() {
    widget.settings.setGazeConfig(
      gazeTop: ReadingSettings.defaultGazeTop,
      gazeBottom: ReadingSettings.defaultGazeBottom,
    );
  }

  @override
  void dispose() {
    _flashTimer?.cancel();
    GestureTurn.instance.last.removeListener(_onTrigger);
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
                  if (s.gazeCalibrated)
                    TextButton(
                      onPressed: _resetCalibration,
                      child: const Text('重置校准'),
                    ),
                ],
              ),
              body: Column(
                children: [
                  // Top calibration target physically near the top edge.
                  ValueListenableBuilder<GazeStatus>(
                    valueListenable: GestureTurn.instance.gaze,
                    builder: (context, g, _) => Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: t.surface,
                          border: Border.all(color: t.outline),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.adjust_rounded,
                              size: 18,
                              color: accent,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '抬头盯住此处后点右侧按钮',
                                style: TextStyle(color: t.muted, fontSize: 12),
                              ),
                            ),
                            FilledButton.tonal(
                              onPressed: g.tracking
                                  ? () => _calibrateTop(g)
                                  : null,
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                              ),
                              child: const Text(
                                '校准顶部',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  // Middle controls.
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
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
                                '底部 ${100 - s.gestureGazeLine}%',
                                s.gestureGazeLine,
                                55,
                                95,
                                (v) => s.setGazeConfig(gazeLine: v),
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
                  // Bottom-pinned real test & result panel: physically sits at
                  // the bottom of the screen so looking down shows the result
                  // directly in view.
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
                      muted: t.muted,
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
        } else if (!g.armed) {
          headline = '已触发 · 抬眼看上方重新就绪';
        } else if (g.progress > 0.04) {
          headline = '命中页底 · 正在充能翻页…';
        } else {
          headline = '盯住这里测试页底翻页';
        }

        return Container(
          margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: _flash
                ? accent.withValues(alpha: 0.16)
                : t.surface.withValues(alpha: 0.94),
            border: Border.all(
              color: _flash ? accent : accent.withValues(alpha: 0.45),
              width: _flash ? 1.8 : 1.2,
            ),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          headline,
                          style: TextStyle(
                            color: _flash ? accent : t.text,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          g.tracking
                              ? '落点 Y $pctY% · X $pctX%  ·  触发 $_triggerCount 次'
                              : '先点顶部「校准顶部」，再看这里点「校准底部」',
                          style: TextStyle(color: t.muted, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: g.tracking ? () => _calibrateBottom(g) : null,
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                    ),
                    child: const Text('校准底部', style: TextStyle(fontSize: 12)),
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
  final Color muted;
  final bool flashing;

  const _FullScreenGazePainter({
    required this.gaze,
    required this.line,
    required this.cornerOnly,
    required this.accent,
    required this.muted,
    required this.flashing,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // Subtle shaded bottom trigger area matching the real screen threshold.
    final topY = (line * size.height).clamp(0.0, size.height);
    final leftX = cornerOnly ? size.width * 0.52 : 0.0;
    final zoneRect = Rect.fromLTRB(leftX, topY, size.width, size.height);
    canvas.drawRect(
      zoneRect,
      Paint()
        ..color = accent.withValues(
          alpha: flashing ? 0.14 : (gaze.armed ? 0.07 : 0.03),
        ),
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
    final dotColor = gaze.armed ? accent : muted;

    // Soft halo so the dot is easy to spot in peripheral vision.
    canvas.drawCircle(
      center,
      18,
      Paint()..color = dotColor.withValues(alpha: 0.16),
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

    canvas.drawCircle(center, 7, Paint()..color = dotColor);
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
      oldDelegate.muted != muted ||
      oldDelegate.flashing != flashing;
}
