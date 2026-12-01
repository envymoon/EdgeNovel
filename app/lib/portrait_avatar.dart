import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'src/rust/api/image.dart';

/// Computes the source square rect in image pixels for a normalized [PortraitHeadCrop].
Rect headSrcRect(ui.Image image, PortraitHeadCrop head) {
  final w = image.width.toDouble();
  final h = image.height.toDouble();
  final side = (head.size * w).clamp(16.0, math.min(w, h)).toDouble();
  final left = (head.cx * w - side / 2).clamp(0.0, math.max(0.0, w - side)).toDouble();
  final top = (head.cy * h - side / 2).clamp(0.0, math.max(0.0, h - side)).toDouble();
  return Rect.fromLTWH(left, top, side, side);
}

/// Decodes a local PNG portrait file into a [ui.Image].
Future<ui.Image?> decodePortraitImage(String path) async {
  try {
    final bytes = await File(path).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    codec.dispose();
    return frame.image;
  } catch (_) {
    return null;
  }
}

/// Circular head-only avatar cropped from a character portrait using [head].
class PortraitHeadAvatar extends StatefulWidget {
  final String path;
  final PortraitHeadCrop head;
  final double radius;
  final Color? borderColor;
  final double borderWidth;
  final int version;

  const PortraitHeadAvatar({
    super.key,
    required this.path,
    required this.head,
    required this.radius,
    this.borderColor,
    this.borderWidth = 1.5,
    this.version = 0,
  });

  @override
  State<PortraitHeadAvatar> createState() => _PortraitHeadAvatarState();
}

class _PortraitHeadAvatarState extends State<PortraitHeadAvatar> {
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PortraitHeadAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path || oldWidget.version != widget.version) {
      _load();
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final img = await decodePortraitImage(widget.path);
    if (!mounted) {
      img?.dispose();
      return;
    }
    final prev = _image;
    setState(() => _image = img);
    prev?.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.radius * 2;
    return SizedBox(
      width: d,
      height: d,
      child: CustomPaint(
        painter: _AvatarPainter(
          image: _image,
          head: widget.head,
          borderColor: widget.borderColor,
          borderWidth: widget.borderWidth,
        ),
      ),
    );
  }
}

class _AvatarPainter extends CustomPainter {
  final ui.Image? image;
  final PortraitHeadCrop head;
  final Color? borderColor;
  final double borderWidth;

  _AvatarPainter({
    required this.image,
    required this.head,
    required this.borderColor,
    required this.borderWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final r = math.min(size.width, size.height) / 2;
    final center = Offset(size.width / 2, size.height / 2);
    final dst = Rect.fromCircle(center: center, radius: r);
    final img = image;
    if (img != null) {
      canvas.save();
      canvas.clipPath(Path()..addOval(dst));
      canvas.drawImageRect(
        img,
        headSrcRect(img, head),
        dst,
        Paint()..filterQuality = FilterQuality.medium,
      );
      canvas.restore();
    } else {
      canvas.drawCircle(
        center,
        r,
        Paint()..color = (borderColor ?? Colors.grey).withValues(alpha: 0.14),
      );
    }
    if (borderColor != null && borderWidth > 0) {
      canvas.drawCircle(
        center,
        r - borderWidth / 2,
        Paint()
          ..color = borderColor!
          ..style = PaintingStyle.stroke
          ..strokeWidth = borderWidth,
      );
    }
  }

  @override
  bool shouldRepaint(_AvatarPainter old) =>
      old.image != image ||
      old.head.cx != head.cx ||
      old.head.cy != head.cy ||
      old.head.size != head.size ||
      old.borderColor != borderColor ||
      old.borderWidth != borderWidth;
}
