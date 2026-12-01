import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Text;

import 'analysis_run_card.dart';
import 'app_localizations.dart';
import 'cover_generator.dart';
import 'platform_support.dart';
import 'reader_state.dart';
import 'src/rust/api/book.dart';
import 'src/rust/api/image.dart';
import 'theme.dart';

/// 章间立绘: the reader picks how far apart and presses 生成; the pictures are
/// drawn once, in the background queue, and shown between chapters. All drawn
/// plates are collected below the generator card with their subject and
/// placement chapter; unread chapters stay face-down until tapped to avoid
/// spoilers.
class PlatePage extends StatefulWidget {
  const PlatePage({
    super.key,
    required this.book,
    required this.reader,
    required this.settings,
    this.chapters = const [],
    this.lastReadChapter,
    this.completedChapters = const {},
    this.onOpenChapter,
  });

  final ShelfItem book;
  final ReaderState reader;
  final ReadingSettings settings;
  final List<ChapterInfo> chapters;

  /// Current 0-based reading chapter index, or null if the book has not been opened.
  final int? lastReadChapter;

  /// Explicitly completed 0-based chapter indices.
  final Set<int> completedChapters;
  final Future<void> Function(int? chapter, int? offset)? onOpenChapter;

  static const choices = [5, 10, 20, 50];

  @override
  State<PlatePage> createState() => _PlatePageState();
}

class _PlatePageState extends State<PlatePage> {
  late int _every = widget.reader.plateEveryFor(widget.book.id) ?? 10;
  List<PlateItem> _plates = const [];
  final Set<int> _revealed = {};
  int _seen = -1;

  @override
  void initState() {
    super.initState();
    widget.reader.addListener(_onReader);
    _loadPlates();
  }

  @override
  void dispose() {
    widget.reader.removeListener(_onReader);
    super.dispose();
  }

  /// Refresh the gallery as each picture lands, and when a job ends.
  void _onReader() {
    final done = widget.reader.plateProgress?.done ?? -1;
    if (done != _seen) {
      _seen = done;
      _loadPlates();
    }
  }

  Future<void> _loadPlates() async {
    final items = await listPlates(bookId: widget.book.id);
    if (mounted) setState(() => _plates = items);
  }

  /// A plate sits at the end of `chapterIndex`, so it counts as read once the
  /// reader has finished that chapter or moved past it.
  bool _isChapterRead(int chapterIndex) {
    if (widget.completedChapters.contains(chapterIndex)) return true;
    final last = widget.lastReadChapter;
    return last != null && chapterIndex < last;
  }

  String _chapterPlacement(int chapterIndex) {
    final numLabel = '第 ${chapterIndex + 1} 章末';
    if (chapterIndex >= 0 && chapterIndex < widget.chapters.length) {
      final title = widget.chapters[chapterIndex].title.trim();
      if (title.isNotEmpty) {
        return '$numLabel · $title';
      }
    }
    return numLabel;
  }

  String _subjectLabel(PlateItem item) {
    final s = item.subject?.trim();
    return (s == null || s.isEmpty) ? '未标注' : s;
  }

  Future<void> _clear() async {
    final t = widget.settings.theme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: t.raisedSurface,
        title: Text('清除已画的立绘？', style: TextStyle(color: t.text, fontSize: 16)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清除', style: TextStyle(color: Color(0xFFB3574D))),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await widget.reader.deletePlatesFor(widget.book.id);
    _revealed.clear();
    await _loadPlates();
  }

  Future<void> _showPlateLarge(PlateItem item) async {
    final t = widget.settings.theme;
    final subject = _subjectLabel(item);
    final placement = _chapterPlacement(item.chapter);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: t.raisedSurface,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(16),
                ),
                child: AspectRatio(
                  aspectRatio: 2 / 3,
                  child: InteractiveViewer(
                    minScale: 1,
                    maxScale: 3,
                    child: Image.file(
                      File(item.path),
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => Center(
                        child: Icon(
                          Icons.broken_image_outlined,
                          color: t.muted,
                          size: 36,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '主体：$subject',
                      translate: false,
                      style: TextStyle(
                        color: t.text,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      placement,
                      translate: false,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: t.muted,
                        fontSize: 12.5,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (widget.onOpenChapter != null)
                          TextButton.icon(
                            onPressed: () {
                              Navigator.pop(dialogContext);
                              widget.onOpenChapter!(item.chapter, null);
                            },
                            icon: const Icon(
                              Icons.menu_book_outlined,
                              size: 16,
                            ),
                            label: const Text('前往该章'),
                          ),
                        TextButton(
                          onPressed: () => Navigator.pop(dialogContext),
                          child: const Text('关闭'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    final reader = widget.reader;
    final id = widget.book.id;
    final drawn = _plates.length;
    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        backgroundColor: t.topBar,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: t.muted),
        title: Text('章间立绘', style: TextStyle(color: t.text, fontSize: 17)),
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListenableBuilder(
              listenable: reader,
              builder: (context, _) {
                final state = reader.plateStateFor(id);
                final job = reader.plateEveryFor(id);
                // A job in hand keeps its spacing until it ends or is cancelled.
                final every = state == AiTaskState.none
                    ? _every
                    : job ?? _every;
                return ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
                  children: [
                    AnalysisRunCard(
                      reader: reader,
                      settings: widget.settings,
                      icon: Icons.photo_outlined,
                      title: '章间立绘',
                      coverage: drawn > 0 ? '已画 $drawn 张' : '',
                      options: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final n in PlatePage.choices)
                            ChoiceChip(
                              label: Text('每 $n 章'),
                              selected: n == every,
                              visualDensity: VisualDensity.compact,
                              onSelected: state == AiTaskState.none
                                  ? (_) => setState(() => _every = n)
                                  : null,
                            ),
                        ],
                      ),
                      complete: false,
                      state: state,
                      startLabel: '生成',
                      idleText: drawn == 0 ? '尚未生成' : '',
                      error: reader.plateError,
                      onStart: () => startWithModel(
                        context,
                        widget.settings,
                        hasModel: coverGeneratorReady,
                        missing: AppPlatformSupport.hasBundledImageEngine
                            ? '需要先下载生图模型'
                            : '需要先下载生图引擎和模型',
                        start: () => reader.drawPlatesFor(widget.book, every),
                      ),
                      onPause: () => reader.stopPlatesFor(id),
                      onRunNow: () => reader.runPlatesNow(id),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      children: [
                        if (state != AiTaskState.none)
                          TextButton(
                            onPressed: () => reader.cancelPlatesFor(id),
                            child: const Text('取消生成'),
                          ),
                        if (drawn > 0)
                          TextButton(
                            onPressed: _clear,
                            child: const Text(
                              '清除已画的立绘',
                              style: TextStyle(color: Color(0xFFB3574D)),
                            ),
                          ),
                      ],
                    ),
                    if (_plates.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      _gallerySection(t),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _gallerySection(ReadingTheme t) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(left: 2, bottom: 10),
        child: Text(
          '已生成立绘（${_plates.length} 张）',
          style: TextStyle(
            color: t.text,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      LayoutBuilder(
        builder: (context, constraints) {
          final columns = constraints.maxWidth >= 560 ? 3 : 2;
          return GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: _plates.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              crossAxisSpacing: 12,
              mainAxisSpacing: 12,
              childAspectRatio: 0.56,
            ),
            itemBuilder: (_, index) => _plateCard(t, _plates[index]),
          );
        },
      ),
    ],
  );

  Widget _plateCard(ReadingTheme t, PlateItem item) {
    final subject = _subjectLabel(item);
    final placement = _chapterPlacement(item.chapter);
    final revealed =
        _isChapterRead(item.chapter) || _revealed.contains(item.chapter);

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 320),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) {
        final rotate = Tween(begin: math.pi / 2, end: 0.0).animate(animation);
        return AnimatedBuilder(
          animation: rotate,
          child: child,
          builder: (context, child) {
            final angle = rotate.value;
            return Transform(
              alignment: Alignment.center,
              transform: Matrix4.identity()
                ..setEntry(3, 2, 0.0012)
                ..rotateY(angle),
              child: child,
            );
          },
        );
      },
      child: revealed
          ? _frontCard(
              key: ValueKey('front_${item.chapter}'),
              t: t,
              item: item,
              subject: subject,
              placement: placement,
            )
          : _backCard(
              key: ValueKey('back_${item.chapter}'),
              t: t,
              item: item,
              subject: subject,
              placement: placement,
            ),
    );
  }

  Widget _frontCard({
    required Key key,
    required ReadingTheme t,
    required PlateItem item,
    required String subject,
    required String placement,
  }) => Material(
    key: key,
    color: t.surface,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: t.outline),
      borderRadius: BorderRadius.circular(12),
    ),
    child: InkWell(
      onTap: () => _showPlateLarge(item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Image.file(
              File(item.path),
              fit: BoxFit.cover,
              cacheWidth: 420,
              errorBuilder: (_, _, _) => Center(
                child: Icon(
                  Icons.broken_image_outlined,
                  color: t.muted,
                  size: 28,
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '主体：$subject',
                  translate: false,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: t.text,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  placement,
                  translate: false,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: t.muted,
                    fontSize: 11,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  /// Face-down card for unread chapters: only shows subject and placement
  /// chapter until tapped to flip over.
  Widget _backCard({
    required Key key,
    required ReadingTheme t,
    required PlateItem item,
    required String subject,
    required String placement,
  }) => Material(
    key: key,
    color: t.surface,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: t.outline),
      borderRadius: BorderRadius.circular(12),
    ),
    child: InkWell(
      onTap: () => setState(() => _revealed.add(item.chapter)),
      child: Container(
        margin: const EdgeInsets.all(8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
        decoration: BoxDecoration(
          color: t.text.withValues(alpha: 0.03),
          border: Border.all(color: t.muted.withValues(alpha: 0.2)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.style_outlined,
              size: 26,
              color: t.muted.withValues(alpha: 0.65),
            ),
            const SizedBox(height: 12),
            Text(
              '主体：$subject',
              translate: false,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: t.text,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              placement,
              translate: false,
              textAlign: TextAlign.center,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: t.muted,
                fontSize: 11.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: t.muted.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                '未读章节 · 点击翻面',
                style: TextStyle(
                  color: t.muted,
                  fontSize: 10.5,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
