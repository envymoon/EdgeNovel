import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart' hide Text;

import 'ai_page.dart';
import 'app_localizations.dart';
import 'bloom.dart';
import 'cover_generator.dart';
import 'platform_support.dart';
import 'portrait_avatar.dart';
import 'src/rust/api/book.dart';
import 'src/rust/api/image.dart';
import 'theme.dart';

/// Shows the character portrait dialog for one character in 人物构成.
/// Returns true if the portrait was generated or deleted so the caller can refresh.
Future<bool> showCharacterPortraitDialog(
  BuildContext context, {
  required ShelfItem book,
  required CastPerson person,
  required ReadingSettings settings,
}) async {
  final changed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _CharacterPortraitDialog(
      book: book,
      person: person,
      settings: settings,
    ),
  );
  return changed ?? false;
}

class _CharacterPortraitDialog extends StatefulWidget {
  const _CharacterPortraitDialog({
    required this.book,
    required this.person,
    required this.settings,
  });

  final ShelfItem book;
  final CastPerson person;
  final ReadingSettings settings;

  @override
  State<_CharacterPortraitDialog> createState() =>
      _CharacterPortraitDialogState();
}

class _CharacterPortraitDialogState extends State<_CharacterPortraitDialog> {
  final _random = Random();

  CoverChoices? _choices;
  String _person = '少年';
  String _scene = '插画';
  final List<String> _cues = [];
  int _seed = 1;
  String? _path;
  PortraitHeadCrop? _head;
  int _imageVersion = 0;

  bool _loading = true;
  bool _ready = false;
  bool _showEditor = false;
  bool _editingHead = false;
  bool _savingHead = false;
  bool _changed = false;

  StreamSubscription<CoverProgress>? _sub;
  CoverProgress? _progress;
  String? _error;

  bool get _drawing => _sub != null;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    if (_drawing) {
      _sub?.cancel();
      cancelCharacterPortrait();
    }
    super.dispose();
  }

  Future<void> _init() async {
    try {
      final results = await Future.wait<Object>([
        characterPortraitProfile(
          path: widget.book.path,
          bookId: widget.book.id,
          name: widget.person.name,
          aliases: widget.person.aliases,
        ),
        coverChoices(),
        coverGeneratorReady(),
      ]);
      if (!mounted) return;
      final prof = results[0] as PortraitProfile;
      final choices = results[1] as CoverChoices;
      final ready = results[2] as bool;
      setState(() {
        _choices = choices;
        _person = choices.people.contains(prof.person)
            ? prof.person
            : (choices.people.isNotEmpty ? choices.people.first : '少年');
        _scene = prof.scene;
        _cues
          ..clear()
          ..addAll(prof.cues);
        _seed = prof.seed;
        _path = prof.path;
        _head = prof.head;
        _ready = ready;
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _openAiSetup() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => AiPage(settings: widget.settings)),
    );
    final ready = await coverGeneratorReady();
    if (mounted) setState(() => _ready = ready);
  }

  void _startDraw({bool rerollSeed = false}) {
    if (_drawing || !_ready) return;
    final seed = rerollSeed ? _random.nextInt(1 << 31) : _seed;
    setState(() {
      _seed = seed;
      _error = null;
      _progress = const CoverProgress(stage: 0, step: 0, steps: 4);
    });
    final stream = drawCharacterPortrait(
      bookId: widget.book.id,
      name: widget.person.name,
      person: _person,
      scene: _scene,
      cues: List<String>.from(_cues),
      seed: seed,
    );
    _sub = stream.listen(
      (p) async {
        if (!mounted) return;
        if (p.path != null) {
          await FileImage(File(p.path!)).evict();
          PortraitHeadCrop? freshHead;
          try {
            final all = await listCharacterPortraits(bookId: widget.book.id);
            for (final item in all) {
              if (item.name == widget.person.name) {
                freshHead = item.head;
                break;
              }
            }
          } catch (_) {}
          if (!mounted) return;
          setState(() {
            _path = p.path;
            _head = freshHead ?? _head;
            _editingHead = false;
            _imageVersion++;
            _progress = p;
            _changed = true;
          });
        } else {
          setState(() => _progress = p);
        }
      },
      onError: (Object e) {
        if (!mounted) return;
        setState(() {
          _sub = null;
          _progress = null;
          final msg = '$e';
          if (!msg.contains('已取消')) {
            _error = msg;
          }
        });
      },
      onDone: () {
        if (mounted) {
          setState(() {
            _sub = null;
            _progress = null;
          });
        }
      },
      cancelOnError: true,
    );
  }

  void _cancelDraw() {
    _sub?.cancel();
    _sub = null;
    cancelCharacterPortrait();
    if (mounted) setState(() => _progress = null);
  }

  Future<void> _delete() async {
    try {
      final old = _path;
      await deleteCharacterPortrait(
        bookId: widget.book.id,
        name: widget.person.name,
      );
      if (old != null) {
        await FileImage(File(old)).evict();
      }
      if (!mounted) return;
      setState(() {
        _path = null;
        _head = null;
        _editingHead = false;
        _imageVersion++;
        _changed = true;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  String _stageText(CoverProgress p) => switch (p.stage) {
    0 => '准备生图模型…',
    1 => '绘制中（${p.step} / ${p.steps} 步）…',
    2 => '正在解码画面…',
    _ => '已完成',
  };

  void _toggleCue(CoverTagGroup group, String label) {
    setState(() {
      if (_cues.remove(label)) return;
      final inGroup = _cues.where(group.labels.contains).length;
      if (inGroup >= group.most) {
        final first = _cues.firstWhere(group.labels.contains);
        _cues.remove(first);
      }
      _cues.add(label);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    return Dialog(
      backgroundColor: t.raisedSurface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 480,
          maxHeight: MediaQuery.sizeOf(context).height * 0.86,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 10, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '人物立绘 · ${widget.person.name}',
                      translate: false,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: t.text,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, color: t.muted, size: 20),
                    onPressed: () {
                      if (_drawing) _cancelDraw();
                      Navigator.pop(context, _changed);
                    },
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: t.outline),
            Flexible(
              child: _loading
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 48),
                      child: Center(child: Bloom(color: t.muted, size: 30)),
                    )
                  : SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _previewArea(t),
                          if (_path != null && _head != null) ...[
                            const SizedBox(height: 12),
                            _headBar(t, _path!, _head!),
                          ],
                          const SizedBox(height: 12),
                          _summaryBar(t),
                          if (_showEditor && _choices != null) ...[
                            const SizedBox(height: 12),
                            _tagEditor(t, _choices!),
                          ],
                          if (_error != null) ...[
                            const SizedBox(height: 10),
                            Text(
                              _error!,
                              translate: false,
                              style: const TextStyle(
                                color: Color(0xFFB3574D),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
            ),
            Divider(height: 1, color: t.outline),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: _actions(t),
            ),
          ],
        ),
      ),
    );
  }

  Widget _previewArea(ReadingTheme t) {
    final path = _path;
    final p = _progress;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 240),
        child: AspectRatio(
          aspectRatio: 2 / 3,
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: t.surface,
              border: Border.all(color: t.outline),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (path != null)
                  Image.file(
                    File(path),
                    key: ValueKey('${path}_$_imageVersion'),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => Center(
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: t.muted,
                        size: 32,
                      ),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.portrait_outlined,
                          size: 36,
                          color: t.muted.withValues(alpha: 0.55),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '尚未生成立绘',
                          style: TextStyle(color: t.muted, fontSize: 13),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '已自动从全书提取外貌特征',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: t.muted.withValues(alpha: 0.8),
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                if (_drawing && p != null)
                  Container(
                    color: Colors.black.withValues(alpha: 0.56),
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _stageText(p),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                          ),
                        ),
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: p.stage == 1 && p.steps > 0
                                ? p.step / p.steps
                                : null,
                            minHeight: 4,
                            backgroundColor: Colors.white24,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                if (path != null && _head != null && _editingHead && !_drawing)
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final w = constraints.maxWidth;
                      final h = constraints.maxHeight;
                      final head = _head!;
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onPanUpdate: (details) {
                          final halfX = (head.size * 0.5).clamp(0.08, 0.5);
                          final halfY = ((head.size * w / h) * 0.5).clamp(0.08, 0.5);
                          final nextCx = (head.cx + details.delta.dx / w)
                              .clamp(halfX, 1.0 - halfX);
                          final nextCy = (head.cy + details.delta.dy / h)
                              .clamp(halfY, 1.0 - halfY);
                          setState(() {
                            _head = PortraitHeadCrop(
                              cx: nextCx,
                              cy: nextCy,
                              size: head.size,
                              detected: true,
                            );
                          });
                        },
                        child: CustomPaint(
                          painter: _HeadCropOverlayPainter(head: head),
                          size: Size(w, h),
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _saveHead() async {
    final head = _head;
    if (head == null || _savingHead) return;
    setState(() => _savingHead = true);
    try {
      final saved = await setCharacterPortraitHead(
        bookId: widget.book.id,
        name: widget.person.name,
        cx: head.cx,
        cy: head.cy,
        size: head.size,
      );
      if (!mounted) return;
      setState(() {
        _head = saved;
        _editingHead = false;
        _savingHead = false;
        _changed = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _savingHead = false;
        _error = '$e';
      });
    }
  }

  Widget _headBar(ReadingTheme t, String path, PortraitHeadCrop head) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border.all(color: t.outline),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              PortraitHeadAvatar(
                path: path,
                head: head,
                radius: 20,
                borderColor: t.outline,
                borderWidth: 1.5,
                version: _imageVersion,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '图谱头像',
                      style: TextStyle(
                        color: t.text,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      _editingHead
                          ? '拖动立绘上的圆圈调整头部位置'
                          : (head.detected ? '已自动定位头像' : '默认构图（可手动调整）'),
                      style: TextStyle(color: t.muted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (_editingHead)
                FilledButton.tonal(
                  onPressed: _savingHead ? null : _saveHead,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: Text(_savingHead ? '保存中…' : '保存头像'),
                )
              else
                TextButton.icon(
                  onPressed: _drawing
                      ? null
                      : () => setState(() => _editingHead = true),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  icon: const Icon(Icons.crop_free, size: 15),
                  label: const Text('调整头像', style: TextStyle(fontSize: 12)),
                ),
            ],
          ),
          if (_editingHead) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Text('范围', style: TextStyle(color: t.muted, fontSize: 11.5)),
                Expanded(
                  child: Slider(
                    value: head.size.clamp(0.18, 0.85),
                    min: 0.18,
                    max: 0.85,
                    onChanged: (v) {
                      final halfX = (v * 0.5).clamp(0.08, 0.5);
                      final halfY = ((v * 2 / 3) * 0.5).clamp(0.08, 0.5);
                      setState(() {
                        _head = PortraitHeadCrop(
                          cx: head.cx.clamp(halfX, 1.0 - halfX),
                          cy: head.cy.clamp(halfY, 1.0 - halfY),
                          size: v,
                          detected: true,
                        );
                      });
                    },
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _summaryBar(ReadingTheme t) {
    final tags = <String>[_person, _scene, ..._cues];
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border.all(color: t.outline),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '人物特征标签',
                  style: TextStyle(
                    color: t.text,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _drawing
                    ? null
                    : () => setState(() => _showEditor = !_showEditor),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                icon: Icon(
                  _showEditor ? Icons.expand_less : Icons.tune,
                  size: 16,
                ),
                label: Text(
                  _showEditor ? '收起微调' : '微调特征',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final tag in tags)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: t.text.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    tag,
                    translate: false,
                    style: TextStyle(color: t.text, fontSize: 11.5),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _tagEditor(ReadingTheme t, CoverChoices choices) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _groupTitle(t, '性别与年龄'),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final p in choices.people)
            ChoiceChip(
              label: Text(p, translate: false, style: const TextStyle(fontSize: 11.5)),
              selected: _person == p,
              visualDensity: VisualDensity.compact,
              onSelected: _drawing ? null : (_) => setState(() => _person = p),
            ),
        ],
      ),
      const SizedBox(height: 10),
      _groupTitle(t, '画风题材'),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final s in choices.scenes)
            ChoiceChip(
              label: Text(s, translate: false, style: const TextStyle(fontSize: 11.5)),
              selected: _scene == s,
              visualDensity: VisualDensity.compact,
              onSelected: _drawing ? null : (_) => setState(() => _scene = s),
            ),
        ],
      ),
      for (final g in choices.groups) ...[
        const SizedBox(height: 10),
        _groupTitle(t, '${g.name}（最多 ${g.most} 项）'),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final label in g.labels)
              FilterChip(
                label: Text(
                  label,
                  translate: false,
                  style: const TextStyle(fontSize: 11.5),
                ),
                selected: _cues.contains(label),
                visualDensity: VisualDensity.compact,
                onSelected: _drawing ? null : (_) => _toggleCue(g, label),
              ),
          ],
        ),
      ],
    ],
  );

  Widget _groupTitle(ReadingTheme t, String title) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(
      title,
      style: TextStyle(
        color: t.muted,
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  Widget _actions(ReadingTheme t) {
    if (_loading) return const SizedBox.shrink();
    if (!_ready) {
      return Row(
        children: [
          Expanded(
            child: Text(
              AppPlatformSupport.hasBundledImageEngine
                  ? '需要先下载生图模型'
                  : '需要先下载生图引擎和模型',
              style: TextStyle(color: t.muted, fontSize: 12),
            ),
          ),
          FilledButton.tonalIcon(
            onPressed: _openAiSetup,
            icon: const Icon(Icons.download_outlined, size: 17),
            label: const Text('前往安装'),
          ),
        ],
      );
    }
    if (_drawing) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          TextButton(
            onPressed: _cancelDraw,
            child: const Text('取消生成'),
          ),
        ],
      );
    }
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 8,
      runSpacing: 8,
      children: [
        if (_path != null)
          TextButton(
            onPressed: _delete,
            child: const Text(
              '删除',
              style: TextStyle(color: Color(0xFFB3574D)),
            ),
          ),
        if (_path != null)
          OutlinedButton.icon(
            onPressed: () => _startDraw(rerollSeed: true),
            icon: const Icon(Icons.refresh, size: 16),
            label: const Text('换一张'),
          ),
        FilledButton.icon(
          onPressed: () => _startDraw(rerollSeed: false),
          icon: const Icon(Icons.auto_awesome_outlined, size: 16),
          label: Text(_path == null ? '生成立绘' : '重画'),
        ),
      ],
    );
  }
}

class _HeadCropOverlayPainter extends CustomPainter {
  final PortraitHeadCrop head;

  _HeadCropOverlayPainter({required this.head});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = head.cx * size.width;
    final cy = head.cy * size.height;
    final r = (head.size * size.width * 0.5).clamp(12.0, size.width * 0.5);
    final hole = Path()
      ..addRect(Offset.zero & size)
      ..addOval(Rect.fromCircle(center: Offset(cx, cy), radius: r))
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(
      hole,
      Paint()..color = Colors.black.withValues(alpha: 0.45),
    );
    canvas.drawCircle(
      Offset(cx, cy),
      r,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_HeadCropOverlayPainter old) =>
      old.head.cx != head.cx ||
      old.head.cy != head.cy ||
      old.head.size != head.size;
}
