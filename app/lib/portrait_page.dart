import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart' hide Text;

import 'ai_page.dart';
import 'app_localizations.dart';
import 'bloom.dart';
import 'character_portrait_dialog.dart';
import 'cover_generator.dart';
import 'platform_support.dart';
import 'portrait_avatar.dart';
import 'src/rust/api/book.dart';
import 'src/rust/api/image.dart';
import 'theme.dart';

/// 人物立绘 — dedicated entry synced with 人物构成, supporting select-all /
/// custom multi-select batch generation and per-character portrait & avatar editing.
class PortraitPage extends StatefulWidget {
  final ShelfItem book;
  final ReadingSettings settings;

  const PortraitPage({
    super.key,
    required this.book,
    required this.settings,
  });

  @override
  State<PortraitPage> createState() => _PortraitPageState();
}

class _PortraitPageState extends State<PortraitPage> {
  List<CastPerson> _people = const [];
  Map<String, CharacterPortrait> _portraits = {};
  int _imageVersion = 0;

  bool _loading = true;
  bool _ready = false;
  String? _error;

  /// Selected character names when in batch-pick mode; null when not picking.
  Set<String>? _picked;

  StreamSubscription<PortraitBatchProgress>? _batchSub;
  PortraitBatchProgress? _batchProgress;

  bool get _running => _batchSub != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    if (_running) {
      _batchSub?.cancel();
      cancelCharacterPortrait();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final results = await Future.wait<Object>([
        castGraph(
          path: widget.book.path,
          bookId: widget.book.id,
          upToChapter: widget.book.chapterCount,
          top: widget.settings.castTop,
        ),
        listCharacterPortraits(bookId: widget.book.id),
        coverGeneratorReady(),
      ]);
      if (!mounted) return;
      final g = results[0] as CastGraph;
      final list = results[1] as List<CharacterPortrait>;
      final ready = results[2] as bool;
      setState(() {
        _people = g.people;
        _portraits = {for (final p in list) p.name: p};
        _ready = ready;
        _loading = false;
        _error = null;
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

  List<CastPerson> get _undrawn =>
      _people.where((p) => !_portraits.containsKey(p.name)).toList();

  void _enterPick() {
    final undrawn = _undrawn.map((p) => p.name).toSet();
    setState(() {
      _picked = undrawn.isNotEmpty ? undrawn : <String>{};
    });
  }

  void _togglePick(String name) {
    final picked = _picked;
    if (picked == null) return;
    setState(() {
      if (!picked.remove(name)) picked.add(name);
    });
  }

  Future<void> _openAiSetup() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => AiPage(settings: widget.settings)),
    );
    final ready = await coverGeneratorReady();
    if (mounted) setState(() => _ready = ready);
  }

  void _startBatch(List<CastPerson> targets) {
    if (_running || targets.isEmpty || !_ready) return;
    setState(() {
      _picked = null;
      _error = null;
      _batchProgress = PortraitBatchProgress(
        done: 0,
        total: targets.length,
        current: targets.first.name,
        finished: null,
      );
    });
    final stream = drawCharacterPortraitsBatch(
      path: widget.book.path,
      bookId: widget.book.id,
      targets: [
        for (final p in targets)
          PortraitBatchTarget(name: p.name, aliases: p.aliases),
      ],
    );
    _batchSub = stream.listen(
      (progress) async {
        final doneItem = progress.finished;
        if (doneItem != null) {
          await FileImage(File(doneItem.path)).evict();
        }
        if (!mounted) return;
        setState(() {
          _batchProgress = progress;
          if (doneItem != null) {
            _portraits[doneItem.name] = doneItem;
            _imageVersion++;
          }
        });
      },
      onError: (Object e) {
        if (!mounted) return;
        setState(() {
          _batchSub = null;
          _batchProgress = null;
          final msg = '$e';
          if (!msg.contains('已取消')) {
            _error = msg;
          }
        });
      },
      onDone: () {
        if (mounted) {
          setState(() {
            _batchSub = null;
            _batchProgress = null;
          });
        }
      },
      cancelOnError: true,
    );
  }

  void _stopBatch() {
    _batchSub?.cancel();
    _batchSub = null;
    cancelCharacterPortrait();
    if (mounted) {
      setState(() => _batchProgress = null);
    }
  }

  Future<void> _openPerson(CastPerson person) async {
    if (_running) return;
    if (_picked != null) {
      _togglePick(person.name);
      return;
    }
    final changed = await showCharacterPortraitDialog(
      context,
      book: widget.book,
      person: person,
      settings: widget.settings,
    );
    if (!changed || !mounted) return;
    final list = await listCharacterPortraits(bookId: widget.book.id);
    if (!mounted) return;
    setState(() {
      _portraits = {for (final p in list) p.name: p};
      _imageVersion++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    final width = MediaQuery.sizeOf(context).width;
    final compact =
        AppPlatformSupport.layoutForWidth(width) == AppLayoutClass.compact;
    final cols = compact ? 2 : 3;
    final drawnCount = _people
        .where((p) => _portraits.containsKey(p.name))
        .length;

    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        backgroundColor: t.topBar,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: t.muted),
        title: Text(
          '人物立绘 · ${widget.book.title}',
          translate: false,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: t.text, fontSize: 17),
        ),
      ),
      body: _loading
          ? Center(child: Bloom(color: t.muted, size: 32))
          : SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: Column(
                    children: [
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          compact ? 16 : 22,
                          10,
                          compact ? 16 : 22,
                          0,
                        ),
                        child: _topCard(t, drawnCount),
                      ),
                      if (_picked != null)
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            compact ? 10 : 16,
                            8,
                            compact ? 16 : 22,
                            4,
                          ),
                          child: _pickBar(t),
                        ),
                      if (_error != null)
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            compact ? 16 : 22,
                            8,
                            compact ? 16 : 22,
                            0,
                          ),
                          child: Text(
                            _error!,
                            translate: false,
                            style: const TextStyle(
                              color: Color(0xFFB3574D),
                              fontSize: 12,
                            ),
                          ),
                        ),
                      Expanded(
                        child: _people.isEmpty
                            ? Center(
                                child: Text(
                                  '人物构成中暂无人物',
                                  style: TextStyle(color: t.muted, fontSize: 13),
                                ),
                              )
                            : GridView.builder(
                                padding: EdgeInsets.fromLTRB(
                                  compact ? 16 : 22,
                                  12,
                                  compact ? 16 : 22,
                                  28,
                                ),
                                gridDelegate:
                                    SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: cols,
                                  crossAxisSpacing: 12,
                                  mainAxisSpacing: 12,
                                  childAspectRatio: 0.60,
                                ),
                                itemCount: _people.length,
                                itemBuilder: (context, index) =>
                                    _personCard(t, _people[index]),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  Widget _topCard(ReadingTheme t, int drawnCount) {
    final total = _people.length;
    final undrawn = _undrawn;
    final bp = _batchProgress;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border.all(color: t.outline),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已生成 $drawnCount / $total 人',
                      style: TextStyle(
                        color: t.text,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '名单与人物构成同步，生成后自动截取头像用于关系图。',
                      style: TextStyle(color: t.muted, fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              if (!_ready)
                FilledButton.tonal(
                  onPressed: _openAiSetup,
                  child: const Text('安装生图模型'),
                )
              else if (_running)
                TextButton(
                  onPressed: _stopBatch,
                  child: const Text(
                    '停止',
                    style: TextStyle(color: Color(0xFFB3574D)),
                  ),
                )
              else if (_picked == null && _people.isNotEmpty)
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: _enterPick,
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      child: const Text('选择生成'),
                    ),
                    if (undrawn.isNotEmpty)
                      FilledButton.tonal(
                        onPressed: () => _startBatch(undrawn),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        child: Text('一键生成未画 (${undrawn.length})'),
                      ),
                  ],
                ),
            ],
          ),
          if (_running && bp != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '正在生成：${bp.current}（${bp.done} / ${bp.total}）',
                    translate: false,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: t.muted, fontSize: 12),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: bp.total > 0 ? bp.done / bp.total : null,
                minHeight: 4,
                backgroundColor: t.muted.withValues(alpha: 0.16),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _pickBar(ReadingTheme t) {
    final picked = _picked!;
    final allNames = _people.map((p) => p.name).toSet();
    final all = allNames.isNotEmpty && picked.length == allNames.length;
    final undrawn = _undrawn.map((p) => p.name).toSet();
    return Row(
      children: [
        Checkbox(
          value: all ? true : (picked.isEmpty ? false : null),
          tristate: true,
          visualDensity: VisualDensity.compact,
          onChanged: (_) =>
              setState(() => _picked = all ? <String>{} : allNames),
        ),
        Expanded(
          child: Text(
            '全选 · 已选 ${picked.length} 人',
            style: TextStyle(color: t.text, fontSize: 12.5),
          ),
        ),
        if (undrawn.isNotEmpty && undrawn.length < allNames.length)
          TextButton(
            onPressed: () => setState(() => _picked = Set<String>.from(undrawn)),
            child: const Text('仅选未画'),
          ),
        TextButton(
          onPressed: () => setState(() => _picked = null),
          child: const Text('取消'),
        ),
        const SizedBox(width: 4),
        FilledButton.tonal(
          onPressed: picked.isEmpty
              ? null
              : () => _startBatch([
                  for (final p in _people)
                    if (picked.contains(p.name)) p,
                ]),
          child: const Text('开始生成'),
        ),
      ],
    );
  }

  Widget _personCard(ReadingTheme t, CastPerson person) {
    final portrait = _portraits[person.name];
    final picking = _picked != null;
    final selected = picking && _picked!.contains(person.name);
    final isDrawingThis =
        _running && _batchProgress?.current == person.name;

    return Material(
      color: t.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        side: BorderSide(
          color: selected ? t.text : t.outline,
          width: selected ? 1.8 : 1,
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: InkWell(
        onTap: () => _openPerson(person),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (portrait != null)
                    Image.file(
                      File(portrait.path),
                      key: ValueKey('${portrait.path}_$_imageVersion'),
                      fit: BoxFit.cover,
                      cacheWidth: 360,
                    )
                  else
                    Container(
                      color: t.background.withValues(alpha: 0.55),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.portrait_outlined,
                            size: 32,
                            color: t.muted.withValues(alpha: 0.5),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '待生成',
                            style: TextStyle(
                              color: t.muted.withValues(alpha: 0.75),
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (portrait != null && !isDrawingThis)
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.35),
                              blurRadius: 4,
                            ),
                          ],
                        ),
                        child: PortraitHeadAvatar(
                          path: portrait.path,
                          head: portrait.head,
                          radius: 17,
                          borderColor: Colors.white,
                          borderWidth: 1.5,
                          version: _imageVersion,
                        ),
                      ),
                    ),
                  if (picking)
                    Positioned(
                      left: 4,
                      top: 4,
                      child: Container(
                        decoration: BoxDecoration(
                          color: t.raisedSurface.withValues(alpha: 0.86),
                          shape: BoxShape.circle,
                        ),
                        child: Checkbox(
                          value: selected,
                          visualDensity: VisualDensity.compact,
                          onChanged: (_) => _togglePick(person.name),
                        ),
                      ),
                    ),
                  if (isDrawingThis)
                    Container(
                      color: Colors.black.withValues(alpha: 0.52),
                      child: const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          ),
                          SizedBox(height: 8),
                          Text(
                            '绘制中…',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(9, 7, 9, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    person.name,
                    translate: false,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: t.text,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${person.mentions} 次 · ${person.chapters} 章',
                    style: TextStyle(color: t.muted, fontSize: 10.5),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
