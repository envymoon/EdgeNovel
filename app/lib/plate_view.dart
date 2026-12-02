import 'dart:io';

import 'package:flutter/material.dart' hide Text;

import 'app_localizations.dart';
import 'theme.dart';

/// 章间立绘 rendering helpers used as a native page at the end of its chapter
/// (slide, curl, and scroll modes).
class PlateView {
  PlateView._();

  /// What the plate shows, in a word, kept beside it as `<chapter>.txt`; a
  /// plate drawn before that has none.
  static String? _word(String path) {
    try {
      final f = File(path.replaceFirst(RegExp(r'\.png$'), '.txt'));
      final word = f.existsSync() ? f.readAsStringSync().trim() : '';
      return word.isEmpty ? null : word;
    } catch (_) {
      return null;
    }
  }

  /// Full-page plate rendered inside `PagedReader` (both slide and curl modes).
  static Widget picture(
    String path,
    ReadingTheme theme, {
    Widget? footer,
  }) {
    final word = _word(path);
    final content = Column(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 10),
            child: Center(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(
                  File(path),
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        ),
        if (word != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: Text(
              word,
              translate: false,
              style: TextStyle(color: theme.muted, fontSize: 13),
            ),
          )
        else
          const SizedBox(height: 20),
      ],
    );
    return ColoredBox(
      color: theme.background,
      child: footer == null
          ? content
          : Stack(
              fit: StackFit.expand,
              children: [
                content,
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: IgnorePointer(child: footer),
                ),
              ],
            ),
    );
  }

  /// Inline plate rendered at the bottom of a chapter in vertical scroll mode.
  static Widget inline(String path, ReadingTheme theme) {
    final word = _word(path);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: AspectRatio(
            aspectRatio: 2 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.file(
                File(path),
                fit: BoxFit.cover,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        ),
        if (word != null) ...[
          const SizedBox(height: 8),
          Text(
            word,
            translate: false,
            style: TextStyle(color: theme.muted, fontSize: 12.5),
          ),
        ],
      ],
    );
  }
}
