import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Text;

import 'app_localizations.dart';
import 'gesture_turn.dart';
import 'theme.dart';

/// 隔空翻页: on or off, which gesture turns which way, and what the camera
/// sees right now, so the reader can try each gesture before picking.
class GestureTurnPage extends StatefulWidget {
  final ReadingSettings settings;

  const GestureTurnPage({super.key, required this.settings});

  @override
  State<GestureTurnPage> createState() => _GestureTurnPageState();
}

class _GestureTurnPageState extends State<GestureTurnPage> {
  String? _error;
  var _started = false;
  Timer? _fade;
  var _showing = false;

  @override
  void initState() {
    super.initState();
    GestureTurn.instance.last.addListener(_onGesture);
    widget.settings.addListener(_onLines);
    unawaited(_start());
  }

  /// A slider moved: the camera counts by it at once.
  void _onLines() {
    if (_started) {
      unawaited(
        GestureTurn.instance.watch(
          widget.settings.gestureLines,
          GestureTurn.names.keys,
        ),
      );
    }
  }

  Future<void> _start() async {
    final failed = await GestureTurn.instance.start(
      widget.settings.gestureLines,
    );
    if (!mounted) {
      if (failed == null) unawaited(GestureTurn.instance.stop());
      return;
    }
    setState(() {
      _error = failed;
      _started = failed == null;
    });
  }

  @override
  void dispose() {
    _fade?.cancel();
    GestureTurn.instance.last.removeListener(_onGesture);
    widget.settings.removeListener(_onLines);
    if (_started) unawaited(GestureTurn.instance.stop());
    super.dispose();
  }

  /// A gesture shows for two seconds.
  void _onGesture() {
    _fade?.cancel();
    _fade = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _showing = false);
    });
    if (mounted) setState(() => _showing = true);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final t = s.theme;
    final last = GestureTurn.instance.last.value;
    final fresh = _showing && last != null;
    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        backgroundColor: t.background,
        surfaceTintColor: Colors.transparent,
        iconTheme: IconThemeData(color: t.muted),
        title: Text('隔空翻页', style: TextStyle(color: t.text, fontSize: 17)),
      ),
      body: ListenableBuilder(
        listenable: s,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            Container(
              height: 120,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: t.surface,
                border: Border.all(color: t.outline),
                borderRadius: BorderRadius.circular(14),
              ),
              child: _error != null
                  ? Text(
                      _error!,
                      style: const TextStyle(
                        color: Color(0xFFB3574D),
                        fontSize: 14,
                      ),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          fresh ? GestureTurn.names[last.$1] ?? last.$1 : '—',
                          style: TextStyle(
                            color: t.text,
                            fontSize: 22,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 10),
                        ValueListenableBuilder(
                          valueListenable: GestureTurn.instance.seen,
                          builder: (context, seen, _) => Text(
                            '脸 ${seen.$1 ? '✓' : '—'}   手 ${seen.$2 ? '✓' : '—'}',
                            style: TextStyle(color: t.muted, fontSize: 12),
                          ),
                        ),
                        const SizedBox(height: 4),
                        ValueListenableBuilder(
                          valueListenable: GestureTurn.instance.angles,
                          builder: (context, a, _) => Text(
                            '转头 ${a.$1.round()}°   低头 ${a.$2.round()}°',
                            style: TextStyle(color: t.muted, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
            ),
            const SizedBox(height: 16),
            _gazeCard(t, s),
            const SizedBox(height: 16),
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
                    value: s.gestureTurn,
                    onChanged: s.setGestureTurn,
                  ),
                  for (final name in GestureTurn.names.keys) ...[
                    Divider(height: 1, color: t.outline),
                    _gesture(t, s, name),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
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
                      '仅右下角触发',
                      style: TextStyle(color: t.text, fontSize: 14),
                    ),
                    subtitle: Text(
                      '开启后需看向页底偏右区域才触发',
                      style: TextStyle(color: t.muted, fontSize: 12),
                    ),
                    value: s.gestureGazeCorner,
                    onChanged: (v) => s.setGestureLines(gazeCorner: v),
                  ),
                  Divider(height: 1, color: t.outline),
                  _slider(
                    t,
                    '页底触发区',
                    '底部 ${100 - s.gestureGazeLine}%',
                    s.gestureGazeLine,
                    55,
                    95,
                    (v) => s.setGestureLines(gazeLine: v),
                  ),
                  Divider(height: 1, color: t.outline),
                  _slider(
                    t,
                    '页底停留时长',
                    '${(s.gestureGazeHold / 1000).toStringAsFixed(2)} 秒',
                    s.gestureGazeHold ~/ 50,
                    6,
                    30,
                    (v) => s.setGestureLines(gazeHold: v * 50),
                  ),
                  Divider(height: 1, color: t.outline),
                  _slider(
                    t,
                    '转头角度',
                    '${s.gestureTurnAngle}°',
                    s.gestureTurnAngle,
                    8,
                    40,
                    (v) => s.setGestureLines(turn: v),
                  ),
                  Divider(height: 1, color: t.outline),
                  _slider(
                    t,
                    '点头角度',
                    '${s.gestureNodAngle}°',
                    s.gestureNodAngle,
                    5,
                    30,
                    (v) => s.setGestureLines(nod: v),
                  ),
                  Divider(height: 1, color: t.outline),
                  _slider(
                    t,
                    '闭眼时长',
                    '${(s.gestureEyeHold / 1000).toStringAsFixed(2)} 秒',
                    s.gestureEyeHold ~/ 50,
                    4,
                    30,
                    (v) => s.setGestureLines(hold: v * 50),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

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

  Widget _gazeCard(ReadingTheme t, ReadingSettings s) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: t.surface,
      border: Border.all(color: t.outline),
      borderRadius: BorderRadius.circular(14),
    ),
    child: ValueListenableBuilder<GazeStatus>(
      valueListenable: GestureTurn.instance.gaze,
      builder: (context, g, _) {
        final pctX = (g.x * 100).round();
        final pctY = (g.y * 100).round();
        final offsetLabel = s.gestureGazeOffset == 0
            ? '未偏移'
            : '${s.gestureGazeOffset > 0 ? '+' : ''}${s.gestureGazeOffset}%';
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 78,
              height: 146,
              child: CustomPaint(
                painter: _GazeRadarPainter(
                  gaze: g,
                  line: s.gestureGazeLine / 100.0,
                  cornerOnly: s.gestureGazeCorner,
                  theme: t,
                  accent: Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '视线页底测试（实验）',
                    style: TextStyle(
                      color: t.text,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    !_started
                        ? '正在启动前置相机…'
                        : !g.depthSupported
                            ? '当前设备不支持面容 ID 深度追踪'
                            : g.tracking
                                ? '视线 X $pctX% · Y $pctY%（校准 $offsetLabel）'
                                : '请正对屏幕以追踪视线',
                    style: TextStyle(color: t.muted, fontSize: 12),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    g.armed
                        ? '先看屏幕上方，再看到页底停留即可触发翻页。'
                        : '已触发，请将视线抬回屏幕上方重新就绪。',
                    style: TextStyle(color: t.muted, fontSize: 12, height: 1.4),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      FilledButton.tonal(
                        onPressed: g.depthSupported && g.tracking
                            ? () {
                                final offset = ((0.88 - g.rawY) * 100)
                                    .round()
                                    .clamp(-35, 35);
                                s.setGestureLines(gazeOffset: offset);
                                ScaffoldMessenger.of(context)
                                  ..hideCurrentSnackBar()
                                  ..showSnackBar(
                                    const SnackBar(content: Text('已校准页底视线')),
                                  );
                              }
                            : null,
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                        ),
                        child: const Text('盯住底部校准', style: TextStyle(fontSize: 12)),
                      ),
                      if (s.gestureGazeOffset != 0)
                        TextButton(
                          onPressed: () => s.setGestureLines(gazeOffset: 0),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text('重置', style: TextStyle(fontSize: 12)),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    ),
  );

  /// One gesture: on or off, and when on, which way it turns.
  Widget _gesture(ReadingTheme t, ReadingSettings s, String name) {
    final way = s.gestureActions[name];
    Widget choice(String label, int value) => ChoiceChip(
      label: Text(label, style: const TextStyle(fontSize: 12)),
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      selected: way == value,
      onSelected: (_) => s.setGestureAction(name, value),
    );
    return ListTile(
      title: Text(
        GestureTurn.names[name]!,
        style: TextStyle(color: t.text, fontSize: 14),
      ),
      subtitle: way == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                spacing: 8,
                children: [choice('下一页', 1), choice('上一页', -1)],
              ),
            ),
      trailing: Switch(
        value: way != null,
        onChanged: (on) => s.setGestureAction(name, on ? 1 : 0),
      ),
    );
  }
}

class _GazeRadarPainter extends CustomPainter {
  final GazeStatus gaze;
  final double line;
  final bool cornerOnly;
  final ReadingTheme theme;
  final Color accent;

  const _GazeRadarPainter({
    required this.gaze,
    required this.line,
    required this.cornerOnly,
    required this.theme,
    required this.accent,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      const Radius.circular(12),
    );
    canvas.save();
    canvas.clipRRect(rrect);

    // Phone screen background.
    canvas.drawRect(Offset.zero & size, Paint()..color = theme.background);

    // Trigger zone at bottom (or bottom-right).
    final topY = (line * size.height).clamp(0.0, size.height);
    final leftX = cornerOnly ? size.width * 0.52 : 0.0;
    final zoneRect = Rect.fromLTRB(leftX, topY, size.width, size.height);
    canvas.drawRect(
      zoneRect,
      Paint()..color = accent.withValues(alpha: gaze.armed ? 0.18 : 0.07),
    );

    // Trigger threshold line.
    canvas.drawLine(
      Offset(leftX, topY),
      Offset(size.width, topY),
      Paint()
        ..color = accent.withValues(alpha: 0.65)
        ..strokeWidth = 1.2,
    );
    if (cornerOnly) {
      canvas.drawLine(
        Offset(leftX, topY),
        Offset(leftX, size.height),
        Paint()
          ..color = accent.withValues(alpha: 0.65)
          ..strokeWidth = 1.2,
      );
    }

    // Live gaze dot + dwell progress ring.
    if (gaze.tracking) {
      final dx = gaze.x.clamp(0.04, 0.96) * size.width;
      final dy = gaze.y.clamp(0.03, 0.97) * size.height;
      final center = Offset(dx, dy);
      if (gaze.progress > 0.02) {
        canvas.drawArc(
          Rect.fromCircle(center: center, radius: 11),
          -math.pi / 2,
          2 * math.pi * gaze.progress.clamp(0.0, 1.0),
          false,
          Paint()
            ..color = accent
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.4
            ..strokeCap = StrokeCap.round,
        );
      }
      canvas.drawCircle(
        center,
        4.5,
        Paint()..color = gaze.armed ? accent : theme.muted,
      );
    }

    canvas.restore();

    // Phone outline border.
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = theme.outline
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
  }

  @override
  bool shouldRepaint(_GazeRadarPainter oldDelegate) =>
      oldDelegate.gaze != gaze ||
      oldDelegate.line != line ||
      oldDelegate.cornerOnly != cornerOnly ||
      oldDelegate.accent != accent ||
      oldDelegate.theme != theme;
}
