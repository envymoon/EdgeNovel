import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'ai_page.dart';
import 'bloom.dart';
import 'cover_generator.dart';
import 'platform_support.dart';
import 'reader_state.dart';
import 'src/rust/api/ai.dart';
import 'src/rust/api/book.dart';
import 'src/rust/api/image.dart';
import 'theme.dart';

/// 人物图谱 — who is in the book and who stands with whom, across the whole book.
///
/// Counted, not read: novel_core finds the cast from dialogue attribution and the
/// edges from co-occurrence. For each pair it collects the relationship-bearing
/// sentences, and the local model reads them all together and writes a one- or
/// two-sentence summary of how the two get on. (It used to pick a single category
/// label from a closed set, but the small model could not choose stably between
/// near-synonyms or for pairs that are two things at once, so it describes them
/// instead.) The same treatment gives each character a background: their own
/// sentences, sampled toward the ones that say who they are, read in one pass.
/// Every claim — about a pair or about a person — opens to the sentences it
/// rests on.
///
/// The model pass runs only when asked for, and in the shared background
/// queue: it keeps going after this page is closed and shows in the app-wide
/// progress bar like every other pass.
class CastGraphPage extends StatefulWidget {
  final ShelfItem book;
  final ReaderState reader;
  final ReadingSettings settings;

  const CastGraphPage({
    super.key,
    required this.book,
    required this.reader,
    required this.settings,
  });

  @override
  State<CastGraphPage> createState() => _CastGraphPageState();
}

class _CastGraphPageState extends State<CastGraphPage> {
  CastGraph? _graph;
  String? _error;

  List<Offset> _pos = const [];
  int? _selected;
  int _tab = 0; // 0: 关系图, 1: 出场
  (int person, int bucket)? _pickedCell;

  final Map<String, String> _modelLabel = {};
  final Map<String, String> _modelBackground = {};
  Map<String, String> _avatars = const {};
  Map<String, ui.Image> _avatarImages = const {};
  int _avatarVersion = 0;
  StreamSubscription<AvatarBatchProgress>? _avatarSub;
  AvatarBatchProgress? _avatarProgress;
  String? _avatarError;
  String? _redrawingName;
  bool _hasModel = false;
  bool _hasImageGen = false;
  AiTaskState? _lastState;

  bool get _avatarRunning => _avatarSub != null || _redrawingName != null;

  /// Taken off the graph by hand, to put back.

  @override
  void initState() {
    super.initState();
    widget.reader.addListener(_onReader);
    _lastState = _running;
    _load();
  }

  @override
  void dispose() {
    widget.reader.removeListener(_onReader);
    if (_avatarSub != null) {
      _avatarSub?.cancel();
      cancelCharacterAvatars();
    }
    for (final img in _avatarImages.values) {
      img.dispose();
    }
    super.dispose();
  }

  AiTaskState get _castState => widget.reader.castStateFor(widget.book.id);
  AiTaskState get _peopleState => widget.reader.peopleStateFor(widget.book.id);

  bool _active(AiTaskState s) =>
      s == AiTaskState.running || s == AiTaskState.waiting;

  bool get _castActive => _active(_castState) || _active(_peopleState);

  /// Running if either pass is.
  AiTaskState get _running =>
      _castState == AiTaskState.running || _peopleState == AiTaskState.running
      ? AiTaskState.running
      : AiTaskState.none;

  /// Take each summary as the background pass writes it, and re-read the graph
  /// once the pass stops: a verdict may have removed someone and renumbered
  /// every edge.
  void _onReader() {
    final r = widget.reader;
    if (r.castBookId == widget.book.id) {
      _modelLabel.addAll(r.castLabels);
      _modelBackground.addAll(r.castBackgrounds);
    }
    final state = _running;
    final stopped =
        _lastState == AiTaskState.running && state != AiTaskState.running;
    _lastState = state;
    if (stopped) _load();
    if (mounted) setState(() {});
  }

  String _key(String a, String b) => '$a $b';

  Future<void> _load() async {
    try {
      final g = await castGraph(
        path: widget.book.path,
        bookId: widget.book.id,
        upToChapter: widget.book.chapterCount,
        top: widget.settings.castTop,
      );
      final s = await aiStatus();
      final avatars = AppPlatformSupport.hasImageGen
          ? await listCharacterAvatars(bookId: widget.book.id)
          : const <CharacterAvatar>[];
      final imgReady = AppPlatformSupport.hasImageGen
          ? await coverGeneratorReady()
          : false;
      final decoded = await _decodeAvatars(avatars);
      if (!mounted) {
        for (final img in decoded.values) {
          img.dispose();
        }
        return;
      }
      final prevImages = _avatarImages;
      setState(() {
        _graph = g;
        _pos = _layout(g);
        _avatars = {for (final item in avatars) item.name: item.path};
        _avatarImages = decoded;
        _avatarVersion++;
        _hasModel = s.engine && s.model != null;
        _hasImageGen = imgReady;
        _error = null;
      });
      for (final img in prevImages.values) {
        img.dispose();
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<ui.Image?> _decodeImageFile(String path) async {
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

  Future<Map<String, ui.Image>> _decodeAvatars(
    List<CharacterAvatar> list,
  ) async {
    final out = <String, ui.Image>{};
    for (final item in list) {
      final img = await _decodeImageFile(item.path);
      if (img != null) out[item.name] = img;
    }
    return out;
  }

  /// A background written in this run wins over the stored one: when an
  /// outdated background is being rewritten, the new text is the answer.
  String? _backgroundOf(CastPerson p) =>
      _modelBackground[p.name] ?? p.background;

  /// Backgrounds that could now be written from better material, and have not
  /// been rewritten in this run yet.
  int _outdated(CastGraph g) => g.people
      .where(
        (p) => p.backgroundOutdated && !_modelBackground.containsKey(p.name),
      )
      .length;

  String? _labelOf(CastRelation e) {
    if (e.label != null) return e.label;
    final g = _graph!;
    return _modelLabel[_key(g.people[e.a].name, g.people[e.b].name)];
  }

  /// Off the graph, or back on: the next in line takes or gives up the seat.
  Future<void> _setRemoved(String name, bool removed) async {
    try {
      await removePerson(
        path: widget.book.path,
        bookId: widget.book.id,
        upToChapter: widget.book.chapterCount,
        name: name,
        removed: removed,
      );
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
      return;
    }
    if (!mounted) return;
    setState(() => _selected = null);
    await _load();
  }

  String _cleanError(Object e) {
    final s = '$e'.trim();
    const prefix = 'AnyhowException(';
    if (s.startsWith(prefix) && s.endsWith(')')) {
      return s.substring(prefix.length, s.length - 1).trim();
    }
    return s;
  }

  Future<void> _showAddPersonDialog() async {
    final t = widget.settings.theme;
    final ctrl = TextEditingController();
    String? dialogError;
    var submitting = false;

    final addedName = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialog) {
          Future<void> submit() async {
            if (submitting) return;
            final name = ctrl.text.trim();
            if (name.isEmpty) {
              setDialog(() => dialogError = '请输入人物名字');
              return;
            }
            setDialog(() {
              submitting = true;
              dialogError = null;
            });
            try {
              await addPerson(
                path: widget.book.path,
                bookId: widget.book.id,
                upToChapter: widget.book.chapterCount,
                name: name,
                top: widget.settings.castTop,
              );
              if (dialogContext.mounted) {
                Navigator.pop(dialogContext, name);
              }
            } catch (e) {
              if (dialogContext.mounted) {
                setDialog(() {
                  submitting = false;
                  dialogError = _cleanError(e);
                });
              }
            }
          }

          return AlertDialog(
            backgroundColor: t.raisedSurface,
            title: Text(
              '添加人物',
              style: TextStyle(color: t.text, fontSize: 16),
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  enabled: !submitting,
                  style: TextStyle(color: t.text, fontSize: 14),
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => submit(),
                  decoration: InputDecoration(
                    hintText: '输入书中出现的人物名字',
                    hintStyle: TextStyle(
                      color: t.muted.withValues(alpha: 0.75),
                      fontSize: 13.5,
                    ),
                    errorText: dialogError,
                    errorMaxLines: 2,
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '将自动检索全文并统计该人物的出场与关系。',
                  style: TextStyle(color: t.muted, fontSize: 11.5),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: submitting
                    ? null
                    : () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton.tonal(
                onPressed: submitting ? null : submit,
                child: Text(submitting ? '添加中…' : '添加'),
              ),
            ],
          );
        },
      ),
    );
    ctrl.dispose();

    if (addedName == null || !mounted) return;
    await _load();
    final g = _graph;
    if (g != null && mounted) {
      final idx = g.people.indexWhere((p) => p.name == addedName);
      if (idx >= 0) {
        setState(() => _selected = idx);
      }
    }
  }

  /// The first [n] of the ten: the graph is drawn again for them.
  Future<void> _setTop(int n) async {
    if (widget.settings.castTop == n) return;
    widget.settings.setCastTop(n);
    setState(() => _selected = null);
    await _load();
  }

  Future<void> _runModel({required bool people}) async {
    if (!_hasModel) {
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => AiPage(settings: widget.settings)),
      );
      final s = await aiStatus();
      if (mounted) setState(() => _hasModel = s.engine && s.model != null);
      return;
    }
    if (!people) {
      widget.reader.startCast(widget.book);
      return;
    }
    final g = _graph;
    if (g == null) return;
    final names = await _pickPeople(g);
    if (names == null || names.isEmpty || !mounted) return;
    widget.reader.startPeople(widget.book, names: names);
  }

  /// Who to write up, all ticked at first: those with no background yet, or
  /// one that could now be written better.
  Future<List<String>?> _pickPeople(CastGraph g) {
    final t = widget.settings.theme;
    final open = [
      for (final p in g.people)
        if (_backgroundOf(p) == null ||
            (p.backgroundOutdated && !_modelBackground.containsKey(p.name)))
          p.name,
    ];
    final picked = open.toSet();
    return showModalBottomSheet<List<String>>(
      context: context,
      backgroundColor: t.background,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) {
          final all = picked.length == open.length;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.7,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 16, 4),
                    child: Row(
                      children: [
                        Checkbox(
                          value: all ? true : (picked.isEmpty ? false : null),
                          tristate: true,
                          onChanged: (_) => setSheet(() {
                            all ? picked.clear() : picked.addAll(open);
                          }),
                        ),
                        Expanded(
                          child: Text(
                            '全选 · 已选 ${picked.length} 人',
                            style: TextStyle(color: t.text, fontSize: 13),
                          ),
                        ),
                        FilledButton.tonal(
                          onPressed: picked.isEmpty
                              ? null
                              : () => Navigator.pop(context, [
                                  for (final n in open)
                                    if (picked.contains(n)) n,
                                ]),
                          child: const Text('开始归纳'),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.only(bottom: 12),
                      children: [
                        for (final n in open)
                          CheckboxListTile(
                            value: picked.contains(n),
                            controlAffinity: ListTileControlAffinity.leading,
                            dense: true,
                            title: Text(
                              n,
                              style: TextStyle(color: t.text, fontSize: 14),
                            ),
                            onChanged: (_) => setSheet(() {
                              if (!picked.remove(n)) picked.add(n);
                            }),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _reset() async {
    await forgetRelations(bookId: widget.book.id);
    widget.reader.forgetCastResults(widget.book.id);
    if (!mounted) return;
    setState(() {
      _modelLabel.clear();
      _modelBackground.clear();
      _graph = null;
    });
    await _load();
  }

  // ── force-directed layout (Fruchterman–Reingold), run once ────────────────
  List<Offset> _layout(CastGraph g) {
    final n = g.people.length;
    if (n == 0) return const [];
    final rnd = math.Random(
      1,
    ); // deterministic: the same book lays out the same
    final pos = List<Offset>.generate(n, (i) {
      final a = 2 * math.pi * i / n;
      // A ring plus a little jitter beats a perfect circle at breaking symmetry.
      return Offset(
        0.5 + 0.3 * math.cos(a) + (rnd.nextDouble() - 0.5) * 0.02,
        0.5 + 0.3 * math.sin(a) + (rnd.nextDouble() - 0.5) * 0.02,
      );
    });
    if (n == 1) return pos;

    final k = 0.9 / math.sqrt(n); // ideal edge length
    final maxW = g.edges.fold<int>(1, (m, e) => math.max(m, e.weight));
    var temp = 0.12;
    for (var iter = 0; iter < 320; iter++) {
      final disp = List<Offset>.filled(n, Offset.zero);
      // Repulsion between every pair.
      for (var i = 0; i < n; i++) {
        for (var j = i + 1; j < n; j++) {
          var d = pos[i] - pos[j];
          var dist = d.distance;
          if (dist < 1e-4) {
            d = Offset(rnd.nextDouble() - 0.5, rnd.nextDouble() - 0.5);
            dist = d.distance;
          }
          final f = (k * k / dist);
          final u = d / dist * f;
          disp[i] += u;
          disp[j] -= u;
        }
      }
      // Attraction along edges, stronger for heavier co-occurrence.
      for (final e in g.edges) {
        var d = pos[e.a] - pos[e.b];
        var dist = d.distance;
        if (dist < 1e-4) dist = 1e-4;
        final pull = 0.5 + 0.5 * (e.weight / maxW);
        final f = dist * dist / k * pull;
        final u = d / dist * f;
        disp[e.a] -= u;
        disp[e.b] += u;
      }
      for (var i = 0; i < n; i++) {
        var dd = disp[i];
        final dl = dd.distance;
        if (dl > temp) dd = dd / dl * temp;
        pos[i] += dd;
        pos[i] = Offset(pos[i].dx.clamp(0.0, 1.0), pos[i].dy.clamp(0.0, 1.0));
      }
      temp = math.max(0.012, temp * 0.985); // cool
    }
    // Normalize to the unit square so the painter can scale to any canvas.
    var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0;
    for (final p in pos) {
      minX = math.min(minX, p.dx);
      minY = math.min(minY, p.dy);
      maxX = math.max(maxX, p.dx);
      maxY = math.max(maxY, p.dy);
    }
    final w = math.max(maxX - minX, 1e-3), h = math.max(maxY - minY, 1e-3);
    return pos
        .map((p) => Offset((p.dx - minX) / w, (p.dy - minY) / h))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    final g = _graph;
    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        backgroundColor: t.background,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: t.muted),
        title: Text(
          '人物构成 · ${widget.book.title}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: t.text, fontSize: 17),
        ),
        actions: [
          if (g != null &&
              AppPlatformSupport.hasImageGen &&
              !_castActive &&
              !_avatarRunning)
            TextButton.icon(
              onPressed: () => _startAvatarPicker(g),
              icon: Icon(
                Icons.face_outlined,
                color: t.muted,
                size: 17,
              ),
              label: Text(
                '头像',
                style: TextStyle(color: t.muted, fontSize: 12),
              ),
            ),
          if (g != null && !_castActive)
            TextButton.icon(
              onPressed: _showAddPersonDialog,
              icon: Icon(
                Icons.person_add_alt_1_outlined,
                color: t.muted,
                size: 17,
              ),
              label: Text(
                '添加人物',
                style: TextStyle(color: t.muted, fontSize: 12),
              ),
            ),
          // Always available once a graph is on screen: the cache now outlives
          // the app, so this is the only way to make it read the book again.
          if (g != null && !_castActive)
            TextButton(
              onPressed: _reset,
              child: Text(
                '重新分析',
                style: TextStyle(color: t.muted, fontSize: 12),
              ),
            ),
        ],
      ),
      body: g == null ? _opening(t) : _content(t, g),
    );
  }

  Widget _opening(ReadingTheme t) => Center(
    child: _error != null
        ? Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Color(0xFFB3574D),
                    fontSize: 13,
                    height: 1.7,
                  ),
                ),
                const SizedBox(height: 16),
                TextButton(onPressed: _load, child: const Text('重试')),
              ],
            ),
          )
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Bloom(color: t.muted, size: 34),
              const SizedBox(height: 16),
              Text('正在扫描人物…', style: TextStyle(color: t.muted, fontSize: 13)),
            ],
          ),
  );

  Widget _content(ReadingTheme t, CastGraph g) {
    if (g.people.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            '还没认出足够的人物',
            textAlign: TextAlign.center,
            style: TextStyle(color: t.muted, fontSize: 13, height: 1.8),
          ),
        ),
      );
    }
    return Column(
      children: [
        _tabBar(t),
        if (_tab == 0) ...[
          _bar(t, g),
          if (_avatarProgress != null || _avatarError != null) _avatarBanner(t),
          Expanded(
            child: LayoutBuilder(
              builder: (_, box) => GestureDetector(
                onTapUp: (d) => _tap(d.localPosition, box.biggest),
                child: CustomPaint(
                  size: Size.infinite,
                  painter: _GraphPainter(
                    graph: g,
                    pos: _pos,
                    labelOf: _labelOf,
                    selected: _selected,
                    theme: t,
                    avatarImages: _avatarImages,
                    avatarVersion: _avatarVersion,
                  ),
                ),
              ),
            ),
          ),
          _panel(t, g),
        ] else
          Expanded(child: _appearanceView(t, g)),
      ],
    );
  }

  Widget _tabBar(ReadingTheme t) {
    final accent = Color.lerp(const Color(0xFF4A7C6F), t.text, 0.15)!;
    Widget item(int idx, String label) {
      final active = _tab == idx;
      return Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() {
            _tab = idx;
            if (idx == 0) _pickedCell = null;
          }),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color: active ? accent.withValues(alpha: 0.16) : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            alignment: Alignment.center,
            child: Text(
              label,
              style: TextStyle(
                color: active ? accent : t.muted,
                fontSize: 13,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: t.muted.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            item(0, '关系图'),
            item(1, '出场'),
          ],
        ),
      ),
    );
  }

  Widget _appearanceView(ReadingTheme t, CastGraph g) {
    final accent = Color.lerp(const Color(0xFF4A7C6F), t.text, 0.12)!;
    final totalCh = math.max(g.upto, 1);
    final buckets = g.people.isNotEmpty && g.people.first.timeline.isNotEmpty
        ? g.people.first.timeline.length
        : 24;

    String rangeLabel(int b) {
      final start = (b * totalCh ~/ buckets) + 1;
      final end = math.max(start, ((b + 1) * totalCh ~/ buckets));
      return start == end ? '第 $start 章' : '第 $start–$end 章';
    }

    final picked = _pickedCell;
    Widget? bubble;
    if (picked != null && picked.$1 < g.people.length) {
      final p = g.people[picked.$1];
      final b = picked.$2;
      final count = b >= 0 && b < p.timeline.length ? p.timeline[b] : 0;
      final span = b >= 0 ? rangeLabel(b) : '全书';
      final body = b >= 0
          ? (count > 0
              ? '$span · 出现 $count 次'
              : '$span · 暂未出场')
          : '共出现 ${p.mentions} 次 · 跨越 ${p.chapters} 章 · 首登场第 ${p.firstChapter + 1} 章';
      bubble = Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: accent.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    p.name,
                    style: TextStyle(
                      color: t.text,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    body,
                    style: TextStyle(color: t.muted, fontSize: 12),
                  ),
                ],
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 16,
              onPressed: () => setState(() => _pickedCell = null),
              icon: Icon(Icons.close, color: t.muted),
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
          child: Row(
            children: [
              Text(
                '全书共 $totalCh 章 · 点击人物或色块查看详情',
                style: TextStyle(color: t.muted, fontSize: 11.5),
              ),
              const Spacer(),
              for (final a in [0.10, 0.32, 0.62, 0.92])
                Container(
                  width: 9,
                  height: 9,
                  margin: const EdgeInsets.only(left: 3),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: a),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
            ],
          ),
        ),
        ?bubble,
        Padding(
          padding: const EdgeInsets.fromLTRB(86, 0, 16, 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('第 1 章', style: TextStyle(color: t.muted, fontSize: 10)),
              Text(
                '第 ${(totalCh / 2).round()} 章',
                style: TextStyle(color: t.muted, fontSize: 10),
              ),
              Text('第 $totalCh 章', style: TextStyle(color: t.muted, fontSize: 10)),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
            itemCount: g.people.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (_, idx) {
              final p = g.people[idx];
              final tl = p.timeline;
              var rowMax = 1;
              for (final v in tl) {
                if (v > rowMax) rowMax = v;
              }
              final isCenter = idx == g.center;
              final rowPicked = picked?.$1 == idx;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() {
                      _pickedCell = (idx, -1);
                    }),
                    child: SizedBox(
                      width: 66,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            p.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: rowPicked || isCenter ? accent : t.text,
                              fontSize: 12.5,
                              fontWeight: isCenter || rowPicked
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                          Text(
                            '${p.mentions}次',
                            style: TextStyle(color: t.muted, fontSize: 10),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: SizedBox(
                      height: 24,
                      child: Row(
                        children: [
                          for (var b = 0; b < buckets; b++)
                            Expanded(
                              child: GestureDetector(
                                onTap: () => setState(() {
                                  _pickedCell = (idx, b);
                                }),
                                child: Container(
                                  margin: const EdgeInsets.symmetric(horizontal: 0.8),
                                  decoration: BoxDecoration(
                                    color: b < tl.length && tl[b] > 0
                                        ? accent.withValues(
                                            alpha: (0.16 +
                                                    0.80 *
                                                        math.sqrt(
                                                          tl[b] / rowMax,
                                                        ))
                                                .clamp(0.16, 0.96),
                                          )
                                        : t.muted.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(2.5),
                                    border: picked == (idx, b)
                                        ? Border.all(color: t.text, width: 1.2)
                                        : null,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// What is left for one pass, said in one clause.
  String _pending(int relations, int people, [int outdated = 0]) => [
    if (relations > 0) '$relations 段关系没有总结',
    if (people > 0) '$people 位人物还没归纳背景',
    if (outdated > 0) '$outdated 位人物的背景可以重写得更完整',
  ].join('、');

  Widget _bar(ReadingTheme t, CastGraph g) {
    final residual = g.edges.where((e) => _labelOf(e) == null).length;
    final unwritten = g.people.where((p) => _backgroundOf(p) == null).length;
    final outdated = _outdated(g);
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: t.muted.withValues(alpha: 0.12)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '全书 ${g.upto} 章 · ${g.people.length} 人 · ${g.edges.length} 段关系',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: t.muted, fontSize: 12),
                ),
              ),
              for (final n in ReadingSettings.castTopChoices)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: ChoiceChip(
                    label: Text('$n 人', style: const TextStyle(fontSize: 12)),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: widget.settings.castTop == n,
                    onSelected: (_) => _setTop(n),
                  ),
                ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: const TextStyle(color: Color(0xFFB3574D), fontSize: 11),
            ),
          ],
          ..._modelStatus(t, residual, unwritten, outdated),
        ],
      ),
    );
  }

  /// The two model passes for this book, as the background queue reports them:
  /// the relationships and the backgrounds, each started on its own.
  List<Widget> _modelStatus(
    ReadingTheme t,
    int residual,
    int unwritten,
    int outdated,
  ) {
    if (!AppPlatformSupport.hasAiEngine) return const [];
    return [
      ..._passStatus(
        t,
        people: false,
        pending: _pending(residual, 0),
        start: '总结关系',
      ),
      ..._passStatus(
        t,
        people: true,
        pending: _pending(0, unwritten, outdated),
        start: unwritten == 0 ? '重写背景' : '归纳人物',
      ),
    ];
  }

  List<Widget> _passStatus(
    ReadingTheme t, {
    required bool people,
    required String pending,
    required String start,
  }) {
    final r = widget.reader;
    final state = people ? _peopleState : _castState;
    final name = people ? '人物背景' : '人物关系';
    void stop() => people
        ? r.stopPeople(widget.book.id)
        : r.stopCast(widget.book.id);
    void run() => _runModel(people: people);
    final small = TextStyle(color: t.muted, fontSize: 11, height: 1.5);
    Widget action(String label, VoidCallback onPressed) => FilledButton.tonal(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 14),
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
    Widget row(String text, Widget button, {Color? color}) => Row(
      children: [
        Expanded(
          child: Text(
            text,
            style: color == null ? small : small.copyWith(color: color),
          ),
        ),
        const SizedBox(width: 10),
        button,
      ],
    );
    Widget pause() => TextButton(
      onPressed: stop,
      child: const Text('暂停', style: TextStyle(fontSize: 12)),
    );

    switch (state) {
      case AiTaskState.running:
        final p = r.castProgress;
        final remaining = r.aiActivity?.remaining;
        return [
          const SizedBox(height: 12),
          BloomProgress(
            label: p == null
                ? '本地模型准备中'
                : [
                    '本地模型${p.label}（第 ${p.step == CastStep.vet ? 1 : 2}/2 步）'
                        ' · ${p.done} / ${p.total}',
                    if (remaining != null) formatRemaining(remaining),
                  ].join(' · '),
            detail: p == null || p.detail.isEmpty ? '启动中…' : p.detail,
            value: p == null || p.total == 0 ? null : p.done / p.total,
            color: t.muted,
            textColor: t.text,
            trailing: pause(),
          ),
        ];
      case AiTaskState.waiting:
        return [
          const SizedBox(height: 10),
          row('$name排队中，等前面的任务让出本机引擎', pause()),
        ];
      case AiTaskState.failed:
        return [
          const SizedBox(height: 10),
          row(
            r.castError == null ? '$name失败' : '$name失败：${r.castError}',
            action('重试', run),
            color: const Color(0xFFB3574D),
          ),
        ];
      case AiTaskState.paused:
        return [
          const SizedBox(height: 10),
          row(
            ['$name已暂停', if (pending.isNotEmpty) pending].join(' · '),
            action('继续', run),
          ),
        ];
      case AiTaskState.none:
        if (pending.isEmpty) return const [];
        return [
          const SizedBox(height: 10),
          row(pending, action(!_hasModel ? '去下载' : start, run)),
        ];
    }
  }

  void _tap(Offset p, Size size) {
    final g = _graph!;
    final rect = _canvasRect(size);
    int? hit;
    var best = double.infinity;
    for (var i = 0; i < g.people.length; i++) {
      final c = _scaled(_pos[i], rect);
      final hasAvatar = _avatarImages.containsKey(g.people[i].name);
      final r = _nodeRadiusFor(g, i, hasAvatar: hasAvatar);
      final d = (c - p).distance;
      if (d <= r + 6 && d < best) {
        best = d;
        hit = i;
      }
    }
    setState(() => _selected = (hit == _selected) ? null : hit);
  }

  Widget _panel(ReadingTheme t, CastGraph g) {
    final sel = _selected;
    return Container(
      // Taller than it was: the background sits above the edges now, and a panel
      // that fits only the background would hide that there are edges at all.
      constraints: const BoxConstraints(maxHeight: 300),
      width: double.infinity,
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: t.muted.withValues(alpha: 0.12))),
      ),
      child: sel == null ? _legend(t) : _relations(t, g, sel),
    );
  }

  Widget _legend(ReadingTheme t) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
    child: Text('点一个人查看', style: TextStyle(color: t.muted, fontSize: 13)),
  );

  /// 「依据：章节概览」, with a note when a better one could now be written.
  /// Nothing while a rewrite from this run is on screen: the stored source
  /// describes the text it replaced.
  String? _sourceLine(CastPerson p) {
    if (_modelBackground.containsKey(p.name)) return null;
    final source = p.backgroundSource;
    final parts = [
      if (source != null) '依据：$source',
      if (p.backgroundOutdated) '可以重写得更完整',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  Widget _avatarBanner(ReadingTheme t) {
    final p = _avatarProgress;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        decoration: BoxDecoration(
          color: t.surface,
          border: Border.all(color: t.outline),
          borderRadius: BorderRadius.circular(10),
        ),
        child: p != null
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '生成头像：${p.current}（${p.done} / ${p.total}）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: t.text, fontSize: 12),
                        ),
                      ),
                      TextButton(
                        onPressed: _stopAvatarBatch,
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        child: const Text(
                          '停止',
                          style: TextStyle(
                            color: Color(0xFFB3574D),
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: p.total > 0 ? p.done / p.total : null,
                      minHeight: 3,
                      backgroundColor: t.muted.withValues(alpha: 0.16),
                    ),
                  ),
                ],
              )
            : Row(
                children: [
                  Expanded(
                    child: Text(
                      _avatarError ?? '',
                      style: const TextStyle(
                        color: Color(0xFFB3574D),
                        fontSize: 12,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, size: 16, color: t.muted),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _avatarError = null),
                  ),
                ],
              ),
      ),
    );
  }

  Future<bool> _ensureImageGenReady() async {
    if (_hasImageGen) return true;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => AiPage(settings: widget.settings)),
    );
    final ready = await coverGeneratorReady();
    if (mounted) setState(() => _hasImageGen = ready);
    return ready;
  }

  Future<void> _startAvatarPicker(CastGraph g) async {
    if (_avatarRunning) return;
    if (!await _ensureImageGenReady() || !mounted) return;
    final t = widget.settings.theme;
    final all = g.people;
    final undrawn = [
      for (final p in all)
        if (!_avatars.containsKey(p.name)) p.name,
    ];
    final picked = (undrawn.isNotEmpty ? undrawn : [for (final p in all) p.name])
        .toSet();
    final chosen = await showModalBottomSheet<List<CastPerson>>(
      context: context,
      backgroundColor: t.background,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) {
          final isAll = picked.length == all.length;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.72,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 16, 4),
                    child: Row(
                      children: [
                        Checkbox(
                          value: isAll ? true : (picked.isEmpty ? false : null),
                          tristate: true,
                          onChanged: (_) => setSheet(() {
                            if (isAll) {
                              picked.clear();
                            } else {
                              picked
                                ..clear()
                                ..addAll(all.map((p) => p.name));
                            }
                          }),
                        ),
                        Expanded(
                          child: Text(
                            '生成头像 · 已选 ${picked.length} 人',
                            style: TextStyle(color: t.text, fontSize: 13),
                          ),
                        ),
                        if (undrawn.isNotEmpty && undrawn.length < all.length)
                          TextButton(
                            onPressed: () => setSheet(() {
                              picked
                                ..clear()
                                ..addAll(undrawn);
                            }),
                            child: const Text('仅未画'),
                          ),
                        FilledButton.tonal(
                          onPressed: picked.isEmpty
                              ? null
                              : () => Navigator.pop(context, [
                                  for (final p in all)
                                    if (picked.contains(p.name)) p,
                                ]),
                          child: const Text('开始生成'),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.only(bottom: 12),
                      children: [
                        for (final p in all)
                          CheckboxListTile(
                            value: picked.contains(p.name),
                            controlAffinity: ListTileControlAffinity.leading,
                            dense: true,
                            title: Text(
                              p.name,
                              style: TextStyle(color: t.text, fontSize: 14),
                            ),
                            subtitle: Text(
                              _avatars.containsKey(p.name)
                                  ? '已有头像（勾选将重新生成）'
                                  : '未生成',
                              style: TextStyle(color: t.muted, fontSize: 11),
                            ),
                            onChanged: (_) => setSheet(() {
                              if (!picked.remove(p.name)) picked.add(p.name);
                            }),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (chosen == null || chosen.isEmpty || !mounted) return;
    _runAvatarBatch(chosen);
  }

  void _runAvatarBatch(List<CastPerson> targets) {
    if (_avatarRunning || targets.isEmpty) return;
    setState(() {
      _avatarError = null;
      _avatarProgress = AvatarBatchProgress(
        done: 0,
        total: targets.length,
        current: targets.first.name,
        finished: null,
      );
    });
    final stream = drawCharacterAvatars(
      path: widget.book.path,
      bookId: widget.book.id,
      targets: [
        for (final p in targets)
          AvatarBatchTarget(name: p.name, aliases: p.aliases),
      ],
    );
    _avatarSub = stream.listen(
      (progress) async {
        final done = progress.finished;
        ui.Image? img;
        if (done != null) {
          await FileImage(File(done.path)).evict();
          img = await _decodeImageFile(done.path);
        }
        if (!mounted) {
          img?.dispose();
          return;
        }
        setState(() {
          _avatarProgress = progress;
          if (done != null) {
            final nextAvatars = Map<String, String>.from(_avatars);
            nextAvatars[done.name] = done.path;
            _avatars = nextAvatars;
            if (img != null) {
              final nextImgs = Map<String, ui.Image>.from(_avatarImages);
              final old = nextImgs[done.name];
              nextImgs[done.name] = img;
              _avatarImages = nextImgs;
              old?.dispose();
            }
            _avatarVersion++;
          }
        });
      },
      onError: (Object e) {
        if (!mounted) return;
        final msg = _cleanError(e);
        setState(() {
          _avatarSub = null;
          _avatarProgress = null;
          if (!msg.contains('已取消')) _avatarError = msg;
        });
      },
      onDone: () {
        if (mounted) {
          setState(() {
            _avatarSub = null;
            _avatarProgress = null;
          });
        }
      },
      cancelOnError: true,
    );
  }

  void _stopAvatarBatch() {
    _avatarSub?.cancel();
    _avatarSub = null;
    cancelCharacterAvatars();
    if (mounted) {
      setState(() => _avatarProgress = null);
    }
  }

  Future<void> _redrawOneAvatar(CastPerson person, {bool reroll = false}) async {
    if (_avatarRunning) return;
    if (!await _ensureImageGenReady() || !mounted) return;
    final seed = reroll ? math.Random().nextInt(1 << 31) + 1 : 0;
    setState(() {
      _redrawingName = person.name;
      _avatarError = null;
    });
    try {
      final res = await redrawCharacterAvatar(
        path: widget.book.path,
        bookId: widget.book.id,
        name: person.name,
        aliases: person.aliases,
        seed: seed,
      );
      await FileImage(File(res.path)).evict();
      final img = await _decodeImageFile(res.path);
      if (!mounted) {
        img?.dispose();
        return;
      }
      setState(() {
        final nextAvatars = Map<String, String>.from(_avatars);
        nextAvatars[res.name] = res.path;
        _avatars = nextAvatars;
        if (img != null) {
          final nextImgs = Map<String, ui.Image>.from(_avatarImages);
          final old = nextImgs[res.name];
          nextImgs[res.name] = img;
          _avatarImages = nextImgs;
          old?.dispose();
        }
        _avatarVersion++;
        _redrawingName = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _redrawingName = null;
        _avatarError = _cleanError(e);
      });
    }
  }

  Future<void> _deleteOneAvatar(String name) async {
    final oldPath = _avatars[name];
    await deleteCharacterAvatar(bookId: widget.book.id, name: name);
    if (oldPath != null) {
      await FileImage(File(oldPath)).evict();
    }
    if (!mounted) return;
    setState(() {
      final nextAvatars = Map<String, String>.from(_avatars)..remove(name);
      final nextImgs = Map<String, ui.Image>.from(_avatarImages);
      final old = nextImgs.remove(name);
      _avatars = nextAvatars;
      _avatarImages = nextImgs;
      _avatarVersion++;
      old?.dispose();
    });
  }

  Future<void> _previewAvatar(CastPerson person, String path) async {
    final t = widget.settings.theme;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: t.raisedSurface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                person.name,
                style: TextStyle(
                  color: t.text,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              ClipOval(
                child: Image.file(
                  File(path),
                  key: ValueKey('${path}_$_avatarVersion'),
                  width: 220,
                  height: 220,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () {
                      Navigator.pop(dialogContext);
                      _deleteOneAvatar(person.name);
                    },
                    child: const Text(
                      '删除',
                      style: TextStyle(color: Color(0xFFB3574D)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.pop(dialogContext);
                      _redrawOneAvatar(person, reroll: true);
                    },
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('换一张'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _relations(ReadingTheme t, CastGraph g, int sel) {
    final p = g.people[sel];
    final background = _backgroundOf(p);
    final avatarPath = _avatars[p.name];
    final isRedrawing = _redrawingName == p.name;
    final edges = g.edges.where((e) => e.a == sel || e.b == sel).toList()
      ..sort((x, y) => y.weight.compareTo(x.weight));
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
      children: [
        Row(
          children: [
            if (avatarPath != null) ...[
              GestureDetector(
                onTap: isRedrawing ? null : () => _previewAvatar(p, avatarPath),
                child: ClipOval(
                  child: Image.file(
                    File(avatarPath),
                    key: ValueKey('${avatarPath}_$_avatarVersion'),
                    width: 38,
                    height: 38,
                    fit: BoxFit.cover,
                    cacheWidth: 120,
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Text(
                '${p.name}${p.aliases.isEmpty ? '' : '（${p.aliases.join('、')}）'}',
                style: TextStyle(
                  color: t.text,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Text(
              '${p.mentions} 次 · ${p.chapters} 章',
              style: TextStyle(color: t.muted, fontSize: 11),
            ),
            if (AppPlatformSupport.hasImageGen && !_castActive)
              TextButton.icon(
                onPressed: _avatarRunning
                    ? null
                    : () => _redrawOneAvatar(p, reroll: avatarPath != null),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                icon: isRedrawing
                    ? SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.6,
                          color: t.muted,
                        ),
                      )
                    : Icon(
                        avatarPath == null ? Icons.face_outlined : Icons.refresh,
                        color: t.muted,
                        size: 16,
                      ),
                label: Text(
                  isRedrawing
                      ? '生成中'
                      : (avatarPath == null ? '头像' : '换头像'),
                  style: TextStyle(color: t.muted, fontSize: 12),
                ),
              ),
            // The one the graph is built around stays.
            if (sel != g.center && !_castActive)
              TextButton(
                onPressed: () => _setRemoved(p.name, true),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: Text(
                  '移除',
                  style: TextStyle(color: t.muted, fontSize: 12),
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        // Who they are comes before who they know: a reader who taps a half-
        // remembered name wants the person, and the edges are the answer to a
        // second question.
        if (background != null) ...[
          const SizedBox(height: 4),
          InkWell(
            onTap: () => _person(t, p, background),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      background,
                      style: TextStyle(
                        color: t.text,
                        fontSize: 13,
                        height: 1.65,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(Icons.chevron_right, size: 16, color: t.muted),
                  ),
                ],
              ),
            ),
          ),
          if (_sourceLine(p) case final line?)
            Text(line, style: TextStyle(color: t.muted, fontSize: 10.5)),
          const SizedBox(height: 6),
          Divider(height: 1, color: t.muted.withValues(alpha: 0.12)),
          const SizedBox(height: 8),
        ],
        if (edges.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '无同场关系',
              style: TextStyle(color: t.muted, fontSize: 12),
            ),
          ),
        ...edges.map((e) {
          final other = g.people[e.a == sel ? e.b : e.a].name;
          final summary = _labelOf(e);
          return InkWell(
            onTap: () => _evidence(t, g, e, other),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          other,
                          style: TextStyle(
                            color: t.text,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          summary ?? '还没总结',
                          style: TextStyle(
                            color: t.muted,
                            fontSize: 12,
                            height: 1.5,
                            fontStyle: summary == null
                                ? FontStyle.italic
                                : FontStyle.normal,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(
                      '同场 ${e.weight}',
                      style: TextStyle(color: t.muted, fontSize: 11),
                    ),
                  ),
                  Icon(Icons.chevron_right, size: 16, color: t.muted),
                ],
              ),
            ),
          );
        }),
      ],
    );
  }

  /// The background, with the sentences it was written from underneath it. The
  /// model is small and reads only a sample, so anything it says has to remain
  /// checkable against the book in one tap.
  void _person(ReadingTheme t, CastPerson p, String background) {
    showModalBottomSheet(
      context: context,
      backgroundColor: t.background,
      isScrollControlled: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.7,
      ),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${p.name}${p.aliases.isEmpty ? '' : '（${p.aliases.join('、')}）'}',
                style: TextStyle(
                  color: t.text,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                background,
                style: TextStyle(color: t.text, fontSize: 13.5, height: 1.7),
              ),
              if (_sourceLine(p) case final line?) ...[
                const SizedBox(height: 6),
                Text(line, style: TextStyle(color: t.muted, fontSize: 11)),
              ],
              const SizedBox(height: 16),
              Text(
                '原文摘句 · ${p.evidence.length} 句',
                style: TextStyle(color: t.muted, fontSize: 12),
              ),
              const SizedBox(height: 8),
              ...p.evidence.map(
                (ev) => Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '第 ${ev.chapter + 1} 章',
                        style: TextStyle(color: t.muted, fontSize: 11),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        ev.text,
                        style: TextStyle(
                          color: t.text,
                          fontSize: 13,
                          height: 1.7,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _evidence(ReadingTheme t, CastGraph g, CastRelation e, String other) {
    final summary = _labelOf(e);
    showModalBottomSheet(
      context: context,
      backgroundColor: t.background,
      isScrollControlled: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.7,
      ),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${g.people[e.a].name} ↔ ${g.people[e.b].name}',
                style: TextStyle(
                  color: t.text,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                summary ?? '未总结',
                style: TextStyle(
                  color: summary == null ? t.muted : t.text,
                  fontSize: 13.5,
                  height: 1.7,
                  fontStyle: summary == null
                      ? FontStyle.italic
                      : FontStyle.normal,
                ),
              ),
              if (e.hints.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '称谓：${e.hints.join('  ')}',
                  style: TextStyle(color: t.muted, fontSize: 12),
                ),
              ],
              const SizedBox(height: 16),
              Text('原文依据', style: TextStyle(color: t.muted, fontSize: 12)),
              const SizedBox(height: 8),
              if (e.evidence.isEmpty)
                Text('无', style: TextStyle(color: t.muted, fontSize: 12))
              else
                ...e.evidence.map(
                  (ev) => Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '第 ${ev.chapter + 1} 章',
                          style: TextStyle(color: t.muted, fontSize: 11),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          ev.text,
                          style: TextStyle(
                            color: t.text,
                            fontSize: 13,
                            height: 1.7,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── painting ────────────────────────────────────────────────────────────────

Rect _canvasRect(Size size) => Rect.fromLTWH(
  40,
  34,
  math.max(size.width - 80, 1),
  math.max(size.height - 80, 1),
);

Offset _scaled(Offset unit, Rect r) =>
    Offset(r.left + unit.dx * r.width, r.top + unit.dy * r.height);

double _nodeRadius(CastGraph g, int i) {
  final maxM = g.people.fold<int>(1, (m, p) => math.max(m, p.mentions));
  final f = math.sqrt(g.people[i].mentions / maxM);
  return 7 + 19 * f;
}

double _nodeRadiusFor(CastGraph g, int i, {required bool hasAvatar}) {
  final base = _nodeRadius(g, i);
  return hasAvatar ? math.max(base, 15.0) : base;
}

class _GraphPainter extends CustomPainter {
  final CastGraph graph;
  final List<Offset> pos;
  final String? Function(CastRelation) labelOf;
  final int? selected;
  final ReadingTheme theme;
  final Map<String, ui.Image> avatarImages;
  final int avatarVersion;

  _GraphPainter({
    required this.graph,
    required this.pos,
    required this.labelOf,
    required this.selected,
    required this.theme,
    required this.avatarImages,
    required this.avatarVersion,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (pos.length != graph.people.length) return;
    final rect = _canvasRect(size);
    final maxW = graph.edges.fold<int>(1, (m, e) => math.max(m, e.weight));

    // Edges first, under the nodes.
    for (final e in graph.edges) {
      final incident = selected == null || e.a == selected || e.b == selected;
      final a = _scaled(pos[e.a], rect);
      final b = _scaled(pos[e.b], rect);
      final label = labelOf(e);
      final base = theme.muted;
      final alpha = incident ? (0.30 + 0.55 * (e.weight / maxW)) : 0.06;
      final paint = Paint()
        ..color = base.withValues(alpha: alpha.clamp(0.05, 0.9))
        ..strokeWidth = (1.0 + 3.0 * (e.weight / maxW)) * (incident ? 1 : 0.6)
        ..strokeCap = StrokeCap.round;
      if (label == null) {
        _dashedLine(canvas, a, b, paint);
      } else {
        canvas.drawLine(a, b, paint);
      }
    }

    // Nodes and names.
    for (var i = 0; i < graph.people.length; i++) {
      final c = _scaled(pos[i], rect);
      final name = graph.people[i].name;
      final avatarImg = avatarImages[name];
      final r = _nodeRadiusFor(graph, i, hasAvatar: avatarImg != null);
      final isSel = selected == i;
      final dim = selected != null && !isSel && !_isNeighbor(i, selected!);
      final fill = theme.text.withValues(alpha: dim ? 0.18 : 0.9);
      canvas.drawCircle(c, r, Paint()..color = theme.background);
      if (avatarImg != null) {
        final inner = Rect.fromCircle(center: c, radius: math.max(r - 1.5, 2));
        final src = Rect.fromLTWH(
          0,
          0,
          avatarImg.width.toDouble(),
          avatarImg.height.toDouble(),
        );
        canvas.save();
        canvas.clipPath(Path()..addOval(inner));
        final imgPaint = Paint()..filterQuality = FilterQuality.medium;
        if (dim) {
          imgPaint.color = const Color.fromRGBO(255, 255, 255, 0.28);
        }
        canvas.drawImageRect(avatarImg, src, inner, imgPaint);
        canvas.restore();
      } else {
        canvas.drawCircle(
          c,
          r - 2,
          Paint()..color = theme.text.withValues(alpha: dim ? 0.05 : 0.10),
        );
      }
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..color = fill
          ..style = PaintingStyle.stroke
          ..strokeWidth = isSel ? 3 : 1.6,
      );

      final tp = TextPainter(
        text: TextSpan(
          text: name,
          style: TextStyle(
            color: theme.text.withValues(alpha: dim ? 0.3 : 1),
            fontSize: 12,
            fontWeight: isSel ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(c.dx - tp.width / 2, c.dy + r + 3));
    }
  }

  bool _isNeighbor(int i, int sel) => graph.edges.any(
    (e) => (e.a == sel && e.b == i) || (e.b == sel && e.a == i),
  );

  void _dashedLine(Canvas canvas, Offset a, Offset b, Paint paint) {
    const dash = 6.0, gap = 5.0;
    final total = (b - a).distance;
    if (total < 1) return;
    final dir = (b - a) / total;
    var t = 0.0;
    while (t < total) {
      final s = a + dir * t;
      final e = a + dir * math.min(t + dash, total);
      canvas.drawLine(s, e, paint);
      t += dash + gap;
    }
  }

  @override
  bool shouldRepaint(_GraphPainter old) =>
      old.selected != selected ||
      old.pos != pos ||
      old.graph != graph ||
      old.theme != theme ||
      old.avatarVersion != avatarVersion;
}
