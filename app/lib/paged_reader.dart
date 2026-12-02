import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerScrollEvent, VelocityTracker;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show HapticFeedback;

import 'annotation_page.dart';
import 'page_curl.dart';
import 'plate_view.dart';
import 'reader_interaction.dart';
import 'reader_state.dart';
import 'src/rust/api/book.dart';
import 'theme.dart';
import 'tts_controller.dart';

/// One piece of a paragraph on one page. Usually the whole paragraph; a
/// paragraph taller than the remaining space is split at a line boundary and
/// continues as another chunk on the next page.
class PageChunk {
  final int paraIndex;
  final ParaKind kind;
  final String text;
  final bool endsParagraph;
  final int sourceStart;
  final int sourceEnd;
  final int leadingNonSource;

  /// For a chunk cut off at the foot of a page: the rest of the paragraph,
  /// laid out after [text] and clipped to [lines]. Justified text leaves a
  /// paragraph's last line ragged, and the line at the foot of a page is not
  /// the paragraph's last.
  final String tail;
  final int lines;

  const PageChunk(
    this.paraIndex,
    this.kind,
    this.text,
    this.endsParagraph,
    this.sourceStart,
    this.sourceEnd,
    this.leadingNonSource, {
    this.tail = '',
    this.lines = 0,
  });
}

class BookPage {
  final List<PageChunk> chunks;

  /// The width the page was measured at. It is drawn at exactly this width,
  /// so its lines break where they were counted.
  final double width;

  const BookPage(this.chunks, {this.width = double.infinity});

  /// Where this page starts, for progress: the first paragraph on it.
  int get firstPara => chunks.isEmpty ? 0 : chunks.first.paraIndex;

  /// And how far into that paragraph, for a page that opens mid-paragraph.
  int get firstStart => chunks.isEmpty ? 0 : chunks.first.sourceStart;
}

/// The first-line indent: two ideographs drawn in no colour. Not two
/// ideographic spaces — a justified line hands its leading spaces out to the
/// gaps between its characters, which closed the indent up on the first line
/// of every paragraph.
const indentGlyphs = '中中';
const indentStyle = TextStyle(color: Color(0x00000000));

/// Measuring and drawing pick fallback fonts by locale: the measuring
/// TextPainter has none of its own, a Text takes the app's (English for some
/// readers). Both read the same one from the style.
const _hans = Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans');

/// The one source of text styles for paged reading. Measurement (TextPainter)
/// and rendering (Text) must agree to the pixel, so both read from here —
/// duplicating these numbers is how pages start overflowing.
class _Typography {
  final ReadingSettings s;
  final ReadingTheme t;

  /// The text style the page inherits (the app's default body text). A Text
  /// on the page is drawn with it underneath its own style, letter spacing
  /// and all, so the pages are measured with it too; measured without it, a
  /// line drawn a little wider wrapped once more on screen and pushed the
  /// page's last line off its foot.
  final TextStyle base;

  const _Typography(this.s, this.t, [this.base = const TextStyle()]);

  TextStyle style(ParaKind kind) => base.merge(_own(kind));

  TextStyle _own(ParaKind kind) => switch (kind) {
    ParaKind.title => TextStyle(
      color: t.text,
      fontFamily: s.resolvedReadingFont,
      locale: _hans,
      fontSize: s.fontSize + 4,
      fontWeight: FontWeight.w600,
      height: 1.5,
    ),
    ParaKind.volume => TextStyle(
      color: t.muted,
      fontFamily: s.resolvedReadingFont,
      locale: _hans,
      fontSize: s.fontSize + 1,
      letterSpacing: 3,
      height: 1.5,
    ),
    ParaKind.interstitial => TextStyle(
      color: t.muted,
      fontFamily: s.resolvedReadingFont,
      locale: _hans,
      fontSize: s.fontSize - 2,
      fontStyle: FontStyle.italic,
      height: s.lineHeight,
    ),
    ParaKind.body => TextStyle(
      color: t.text,
      fontFamily: s.resolvedReadingFont,
      locale: _hans,
      fontSize: s.fontSize,
      height: s.lineHeight,
    ),
  };

  double spacingBefore(ParaKind kind) => switch (kind) {
    ParaKind.title => 8,
    ParaKind.volume => 28,
    _ => 0,
  };

  double spacingAfter(ParaKind kind) => switch (kind) {
    ParaKind.title => 24,
    ParaKind.volume => 28,
    _ => s.paragraphSpacing,
  };

  /// Interstitials render inside a bordered container that eats width.
  double horizontalInset(ParaKind kind) =>
      kind == ParaKind.interstitial ? 14 : 0;
}

/// Fill pages of [size] with the chapter's paragraphs, splitting the ones that
/// straddle a page at a rendered line boundary.
List<BookPage> paginate(
  List<Paragraph> paras,
  Size size,
  ReadingSettings settings,
  ReadingTheme theme,
  Set<int> annotatedParagraphs, {
  TextStyle base = const TextStyle(),
}) {
  final ty = _Typography(settings, theme, base);
  final pages = <BookPage>[];
  var chunks = <PageChunk>[];
  var remaining = size.height;
  // A pixel narrower than the page: a line that just fits here must still fit
  // after layout snaps the page to the screen's pixels, or it wraps once more
  // on screen and the page's last line falls off the end.
  final pageWidth = size.width - 1;

  void flush() {
    if (chunks.isNotEmpty) {
      pages.add(BookPage(chunks, width: pageWidth));
      chunks = <PageChunk>[];
    }
    remaining = size.height;
  }

  for (var i = 0; i < paras.length; i++) {
    final p = paras[i];
    final width = pageWidth - ty.horizontalInset(p.kind);
    var text = p.kind == ParaKind.body && settings.firstLineIndent
        ? '$indentGlyphs${p.text}'
        : p.text;
    final prefixLength = text.length - p.text.length;
    var displayOffset = 0;
    PageChunk chunk(
      String value,
      bool endsParagraph, {
      String tail = '',
      int lines = 0,
    }) {
      final sourceStart = (displayOffset - prefixLength).clamp(
        0,
        p.text.length,
      );
      final leadingNonSource = (prefixLength - displayOffset).clamp(
        0,
        value.length,
      );
      final sourceEnd = (sourceStart + value.length - leadingNonSource).clamp(
        sourceStart,
        p.text.length,
      );
      return PageChunk(
        i,
        p.kind,
        value,
        endsParagraph,
        sourceStart,
        sourceEnd,
        leadingNonSource,
        tail: tail,
        lines: lines,
      );
    }

    if (chunks.isNotEmpty) remaining -= ty.spacingBefore(p.kind);

    while (text.isNotEmpty) {
      final annotationHeight = annotatedParagraphs.contains(i) ? 18.0 : 0.0;
      final tp = TextPainter(
        text: TextSpan(text: text, style: ty.style(p.kind)),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: width);

      if (tp.height + annotationHeight <= remaining + 0.5) {
        chunks.add(chunk(text, true));
        remaining -= tp.height + annotationHeight + ty.spacingAfter(p.kind);
        break;
      }

      // The paragraph itself fits but its folded annotation tag does not. Move
      // both to the next page when possible; otherwise reserve tag space while
      // splitting so the final chunk never loses or overlaps the tag.
      if (annotationHeight > 0 &&
          tp.height <= remaining + 0.5 &&
          chunks.isNotEmpty) {
        flush();
        continue;
      }

      // Count whole rendered lines that fit, then cut the string there.
      final lines = tp.computeLineMetrics();
      var acc = 0.0;
      var fit = 0;
      final lineRoom =
          remaining - (tp.height <= remaining + 0.5 ? annotationHeight : 0);
      for (final lm in lines) {
        if (acc + lm.height > lineRoom + 0.5) break;
        acc += lm.height;
        fit++;
      }
      if (fit == 0) {
        if (chunks.isEmpty) {
          // A single line taller than the page. Place it and move on rather
          // than loop forever; it will clip, and nothing sane produces it.
          chunks.add(chunk(text, true));
          text = '';
        }
        flush();
        continue;
      }

      final midOfLastFit = Offset(width, acc - lines[fit - 1].height / 2);
      var cut = tp.getLineBoundary(tp.getPositionForOffset(midOfLastFit)).end;
      cut = cut.clamp(1, text.length);
      final rest = text.substring(cut);
      chunks.add(
        chunk(text.substring(0, cut), false, tail: rest, lines: fit),
      );
      text = rest.trimLeft();
      displayOffset += cut + rest.length - text.length;
      flush();
    }
  }
  flush();
  return pages.isEmpty ? const [BookPage([])] : pages;
}

class PagedReader extends StatefulWidget {
  final ReaderState reader;
  final ReadingSettings settings;
  final EdgeInsets padding;

  /// Reports (current page, pages in chapter) upward for the bottom bar.
  final ValueNotifier<(int, int)> pageInfo;
  final bool annotationMode;
  final ValueChanged<AnnotationDraft?>? onAnnotationSelection;
  final bool compactTapZones;
  final VoidCallback? onToggleControls;

  /// Paging forward off the very last page of the final chapter (e.g. to open
  /// the end-of-book completion reading report).
  final VoidCallback? onForwardOffEnd;

  /// 听书: the page follows the sentence being spoken, and shows it.
  final TtsController? tts;

  /// The line under a page (chapter, page in it, pages in it), drawn on the
  /// page itself so it slides and turns with it. Placed at the page's foot.
  final Widget Function(int chapter, int page, int pages)? footer;

  /// The 章间立绘 at the end of the previous chapter (`plateBefore`, used as
  /// the preview sheet when paging back off page 0) and at the end of this
  /// chapter (`plateAfter`, rendered as this chapter's natural trailing page).
  final String? plateBefore;
  final String? plateAfter;

  const PagedReader({
    super.key,
    required this.reader,
    required this.settings,
    required this.padding,
    required this.pageInfo,
    this.annotationMode = false,
    this.onAnnotationSelection,
    this.compactTapZones = false,
    this.onToggleControls,
    this.onForwardOffEnd,
    this.tts,
    this.footer,
    this.plateBefore,
    this.plateAfter,
  });

  @override
  State<PagedReader> createState() => PagedReaderState();
}

class PagedReaderState extends State<PagedReader>
    with SingleTickerProviderStateMixin {
  PageController? _ctrl;
  List<BookPage> _pages = const [];
  String _signature = '';
  int _chapter = -1;
  Size _size = Size.zero;

  /// Chapters already cut into pages: this one and, cut while the reader
  /// reads, the ones either side, so a turn across a chapter's edge costs no
  /// more than any other turn.
  final Map<int, (String, List<BookPage>)> _laidOut = {};

  /// The page the copies under the reader are drawn around; see [_readyAround].
  int _shown = -1;

  /// Sliding pages: the last page of the chapter before (1 or 0) and the
  /// first of the chapter after, once cut, sit at either end of this
  /// chapter's pages, so a finger slides into them as into any other page.
  /// Let go there, that chapter opens on that very page ([_settled]).
  int _lead = 0;
  int _trail = 0;

  /// A slide landed on the page of the chapter beside this one, which is
  /// opening.
  bool _crossing = false;

  /// 听书: a finger held still on a sentence ([holdToListen]) reads on from
  /// it. Only while a sentence is lit, so a resting thumb never starts it.
  Timer? _hold;
  bool _held = false;

  /// Text at the top of the current page, as (paragraph, start), so
  /// re-pagination (font change, window resize) lands back on the same text,
  /// not on the page where its paragraph began.
  int _topPara = 0;
  int _topStart = 0;

  /// Set when paging backwards across a chapter boundary: the previous chapter
  /// must open on its last page, not its first.
  bool _landAtEnd = false;

  /// Where the pointer went down, to tell a tap from a drag without entering
  /// the gesture arena — arbitration against the PageView's drag recognizer is
  /// exactly the tap latency being avoided here.
  Offset _downAt = Offset.zero;

  /// The page the pointer went down on. A swipe on the chapter's first or
  /// last page has nowhere to go inside the PageView; it goes on into the
  /// chapter beside it, as a tap there does.
  int _downPage = 0;

  /// The sentence being spoken, as (paragraph, start): the page turns when
  /// it moves on to the next one.
  (int, int) _spoken = (-1, -1);

  /// 仿真翻页: the page turning over the one it uncovers, drawn over both
  /// while it turns (page_curl.dart). Pictures of the two pages, taken from
  /// the page on screen and the copies drawn under it ([_readyAround]).
  PageCurl? _curl;

  /// Which way [_curl] turns (1 on, -1 back), and whether, let go, it goes
  /// all the way over or falls back.
  int _curlDir = 0;
  bool _curlCompletes = false;

  /// Its turn once let go or tapped: from where to where, how, and how far it
  /// lifts on the way (a tap lifts the corner a little as it goes over).
  late final AnimationController _curlRun;
  Offset _curlFrom = Offset.zero;
  Offset _curlTo = Offset.zero;
  double _curlRise = 0;
  Curve _curlCurve = Curves.easeOut;

  /// The finger turning [_curl]: 1 or -1 while it drags a page, 0 before a
  /// drag has started one, null once a drag could not (the page then turns
  /// at once when it is let go), 2 when the plate came instead.
  int? _dragDir = 0;
  Offset _downLocal = Offset.zero;
  int _dragPointer = 0;

  /// How far sideways that finger has come, and how fast it is going.
  double _dragDx = 0;
  VelocityTracker? _dragSpeed;

  /// The whole box pages are drawn in, margins included.
  Size _box = Size.zero;

  final _currentKey = GlobalKey();
  final _prevKey = GlobalKey();
  final _nextKey = GlobalKey();

  bool get _curlMode =>
      widget.settings.pageMode == PageMode.curl && !widget.annotationMode;

  @override
  void initState() {
    super.initState();
    widget.tts?.addListener(_onSpeech);
    _curlRun = AnimationController(vsync: this)
      ..addListener(_onCurlRun)
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed) _endCurl();
      });
  }

  @override
  void didUpdateWidget(PagedReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tts != widget.tts) {
      oldWidget.tts?.removeListener(_onSpeech);
      widget.tts?.addListener(_onSpeech);
    }
    if (oldWidget.plateBefore != widget.plateBefore ||
        oldWidget.plateAfter != widget.plateAfter) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _pages.isEmpty) return;
        if (_ctrl?.hasClients == true && _page >= _totalPages) {
          _ctrl!.jumpToPage((_totalPages - 1) + _lead);
        }
        widget.pageInfo.value = ((_page + 1).clamp(1, _totalPages), _totalPages);
        _readyAround();
      });
    }
  }

  void _onSpeech() {
    final tts = widget.tts!;
    final now = (tts.activeParagraph, tts.activeStart);
    if (now == _spoken || !mounted) return;
    _spoken = now;
    if (now.$1 >= 0) {
      final page = _pageOf(now.$1, now.$2);
      if (page != _page) {
        _dropCurl();
        _ctrl?.jumpToPage(page + _lead);
      }
    }
    setState(() {});
  }

  /// The page on which [start] of paragraph [para] is.
  int _pageOf(int para, int start) {
    for (var i = 0; i < _pages.length; i++) {
      for (final c in _pages[i].chunks) {
        if (c.paraIndex == para && start < c.sourceEnd) return i;
      }
    }
    return _pageContaining(para);
  }

  /// The page on screen, of this chapter's pages: -1 or [_pages].length on
  /// the page of the chapter beside it ([_lead], [_trail]).
  int get _page =>
      (_ctrl?.hasClients == true
          ? _ctrl!.page!.round()
          : _ctrl?.initialPage ?? 0) -
      _lead;

  /// Sliding pages, not turned over (仿真) and not held still for choosing
  /// words.
  bool get _slides => !_curlMode && !widget.annotationMode;

  /// Total pages in this chapter, including its trailing 章间立绘 page if any.
  int get _totalPages => _pages.length + (widget.plateAfter != null ? 1 : 0);

  /// Next chapter open will land on its last page (e.g. jumping to a plate).
  void landAtEnd() {
    _landAtEnd = true;
  }

  /// Jump directly to this chapter's trailing plate page if present.
  void jumpToPlate() {
    if (widget.plateAfter == null || _ctrl?.hasClients != true) return;
    _dropCurl();
    _ctrl!.jumpToPage(_pages.length + _lead);
  }

  /// [_lead] and [_trail] as the chapters either side are cut now.
  (int, int) get _edges {
    final c = widget.reader.chapterIndex;
    if (!_slides) return (0, 0);
    return (
      c > 0 && (widget.plateBefore != null || _laidOut[c - 1] != null) ? 1 : 0,
      _laidOut[c + 1] != null ? 1 : 0,
    );
  }

  /// A slide has come to rest. On the page of the chapter beside this one,
  /// that chapter opens there; back into the chapter before lands on its last
  /// page (which is its trailing plate when one exists).
  void _settled() {
    if (_crossing || _ctrl?.hasClients != true) return;
    final page = _page;
    if (page >= _totalPages) {
      _crossing = true;
      widget.reader.next();
    } else if (page < 0) {
      _crossing = true;
      _landAtEnd = true;
      widget.reader.prev();
    }
  }

  /// Turn one page; roll into the neighbouring chapter at either edge.
  void turn(int dir) {
    // A tap while a page is still turning: that one lands at once.
    if (_curl != null && _dragDir != 1 && _dragDir != -1) _endCurl();
    if (_curlMode && _curl == null) {
      final h = _box.height;
      if (_startCurl(dir, h)) {
        if (_curl != null) {
          _runCurl(
            dir > 0 ? _curl!.gone : _curl!.corner,
            completes: true,
            rise: h * 0.12,
            curve: Curves.easeInOut,
          );
        }
        return;
      }
    }
    final r = widget.reader;
    // On the page of the chapter beside this one, which is opening.
    if (_crossing || _page < 0 || _page >= _totalPages) return;
    final target = _page + dir;
    if (target >= 0 && target < _totalPages) {
      // A tap shows the next page at once: a slide, however short, is felt as
      // the page catching before it turns. Dragging still slides.
      _ctrl?.jumpToPage(target + _lead);
    } else if (dir > 0) {
      final lastChapter =
          r.info != null && r.chapterIndex >= r.info!.chapters.length - 1;
      if (lastChapter && widget.onForwardOffEnd != null) {
        widget.onForwardOffEnd!();
      } else {
        r.next();
      }
    } else if (r.chapterIndex > 0) {
      _landAtEnd = true;
      r.prev();
    }
  }

  /// Where in the text [global] is, as (paragraph, offset): asked as the
  /// finger comes down. Held still a moment later the page no longer answers,
  /// its scroller having taken the finger, and nothing was ever found.
  (int, int)? _textAt(Offset global) {
    final box = _currentKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    final hits = BoxHitTestResult();
    box.hitTest(hits, position: box.globalToLocal(global));
    RenderParagraph? text;
    PageChunk? chunk;
    for (final entry in hits.path) {
      final target = entry.target;
      if (target is RenderParagraph) text ??= target;
      if (target is RenderMetaData && target.metaData is PageChunk) {
        chunk = target.metaData as PageChunk;
        break;
      }
    }
    if (text == null || chunk == null) return null;
    final at = text.getPositionForOffset(text.globalToLocal(global)).offset;
    return (
      chunk.paraIndex,
      chunk.sourceStart +
          (at - chunk.leadingNonSource).clamp(
            0,
            chunk.sourceEnd - chunk.sourceStart,
          ),
    );
  }

  /// Reads on from [at], held there ([holdToListen]).
  void _listenFrom((int, int) at) {
    final tts = widget.tts;
    if (!mounted || tts == null) return;
    _held = true;
    HapticFeedback.mediumImpact();
    unawaited(tts.listenFrom(at.$1, at.$2));
  }

  /// Lifts the page that turns [dir] by its right edge at [y]: the page on
  /// screen going on, the page before coming back over it. False when the
  /// pages either side are not drawn yet; the page then turns at once. True
  /// with no [_curl] when the plate before this chapter came instead.
  bool _startCurl(int dir, double y) {
    if (_shown != _page || _ctrl?.hasClients != true || _box.isEmpty) {
      return false;
    }
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final here = _snap(_currentKey, ratio);
    final there = _snap(dir > 0 ? _nextKey : _prevKey, ratio);
    if (here == null || there == null) {
      here?.dispose();
      there?.dispose();
      return false;
    }
    setState(() {
      _curlDir = dir;
      _curlCompletes = false;
      _curl = PageCurl(
        top: dir > 0 ? here : there,
        under: dir > 0 ? there : here,
        scale: ratio,
        corner: Offset(_box.width, y.clamp(0, _box.height)),
        size: _box,
        turned: dir < 0,
      );
    });
    return true;
  }

  /// A picture of what [key]'s boundary last drew, or null if it has not.
  static ui.Image? _snap(GlobalKey key, double ratio) {
    final box = key.currentContext?.findRenderObject();
    if (box is! RenderRepaintBoundary || !box.hasSize) return null;
    try {
      return box.toImageSync(pixelRatio: ratio);
    } catch (_) {
      return null;
    }
  }

  void _runCurl(
    Offset to, {
    required bool completes,
    double rise = 0,
    Curve curve = Curves.easeOut,
  }) {
    final curl = _curl!;
    _curlFrom = curl.at.value;
    _curlTo = to;
    _curlRise = rise;
    _curlCurve = curve;
    _curlCompletes = completes;
    final way = (curl.gone - curl.corner).distance;
    final left = way <= 0 ? 0.0 : ((to - _curlFrom).distance / way).clamp(0, 1);
    _curlRun.duration = Duration(milliseconds: (120 + 300 * left).round());
    _curlRun.forward(from: 0);
  }

  void _onCurlRun() {
    final curl = _curl;
    if (curl == null) return;
    final t = _curlCurve.transform(_curlRun.value);
    curl.at.value =
        Offset.lerp(_curlFrom, _curlTo, t)! -
        Offset(0, _curlRise * math.sin(math.pi * t));
  }

  /// The turn has landed: on the page uncovered, or back where it was.
  void _endCurl() {
    final curl = _curl;
    if (curl == null) return;
    _curlRun.stop();
    final dir = _curlDir;
    if (!_curlCompletes) {
      _dropCurl();
      return;
    }
    curl.at.value = dir > 0 ? curl.gone : curl.corner;
    final target = _page + dir;
    if (target >= 0 && target < _totalPages) {
      _ctrl?.jumpToPage(target + _lead);
      _dropCurl();
      return;
    }
    // Into the chapter beside it, which opens a moment later: the picture of
    // its page stays up until then ([_rebuild]).
    _curlCompletes = false;
    final r = widget.reader;
    if (dir > 0) {
      unawaited(r.next());
    } else {
      _landAtEnd = true;
      unawaited(r.prev());
    }
    Future.delayed(const Duration(seconds: 1), () {
      if (mounted && identical(_curl, curl)) _dropCurl();
    });
  }

  void _dropCurl() {
    final curl = _curl;
    if (curl == null) return;
    _curlRun.stop();
    _dragDir = 0;
    if (mounted) setState(() => _curl = null);
    curl.dispose();
  }

  /// The finger on a page in 仿真: once it has gone sideways, it holds the
  /// page's right edge — going on, the page on screen's; going back, the page
  /// before's, coming back over from the left.
  void _dragCurl(PointerMoveEvent e) {
    if (e.pointer != _dragPointer) return;
    final moved = e.localPosition - _downLocal;
    _dragDx = moved.dx;
    _dragSpeed?.addPosition(e.timeStamp, e.localPosition);
    if (_dragDir == 0) {
      if (moved.dx.abs() < 10 || moved.dx.abs() <= moved.dy.abs()) return;
      final dir = moved.dx < 0 ? 1 : -1;
      // By a corner when taken near the top or the bottom, straight across
      // in between.
      final h = _box.height;
      final y = _downLocal.dy < h / 3
          ? 0.0
          : _downLocal.dy > h * 2 / 3
          ? h
          : _downLocal.dy;
      _dragDir = !_startCurl(dir, y)
          ? null
          : _curl != null
          ? dir
          : 2;
    }
    final curl = _curl;
    final dir = _dragDir;
    if (curl == null || dir == null || dir.abs() != 1) return;
    final c = curl.corner;
    final byCorner = c.dy <= 0 || c.dy >= _box.height;
    // Going on, the edge stays under the finger; coming back, the page comes
    // twice as fast, so one swipe across brings it all the way.
    final x = dir > 0
        ? c.dx + moved.dx
        : math.min(curl.gone.dx + 2 * moved.dx, c.dx);
    curl.at.value = Offset(x, c.dy + (byCorner ? moved.dy : 0));
  }

  /// Whether the finger, let go now, turns the page [dir]: drawn a third of
  /// the way across, or flicked that way. Anything less, or drawn back, and
  /// the page stays.
  bool _dragTurns(int dir) {
    final travel = -dir * _dragDx;
    final speed = -dir * (_dragSpeed?.getVelocity().pixelsPerSecond.dx ?? 0);
    if (speed <= -100) return false;
    return travel >= _box.width / 3 || (travel >= 40 && speed >= 600);
  }

  /// The finger let go of a page it was turning: over, if it went far enough
  /// ([_dragTurns]), else back. False when it was turning none.
  bool _letGoCurl() {
    final dir = _dragDir;
    _dragDir = 0;
    if (dir == 2) return true;
    final curl = _curl;
    if (curl == null || dir == null || dir.abs() != 1) return false;
    final over = _dragTurns(dir);
    _runCurl(over == (dir > 0) ? curl.gone : curl.corner, completes: over);
    return true;
  }

  String _signatureOf(int chapter, int paragraphs, Size size) {
    final s = widget.settings;
    final r = widget.reader;
    return '${r.info?.id}|$chapter|$paragraphs|$size|'
        '${s.fontFamily}|${s.fontSize}|${s.lineHeight}|${s.paragraphSpacing}|${s.firstLineIndent}|${s.themeIndex}|'
        '${DefaultTextStyle.of(context).style.hashCode}|'
        '${r.annotations.map((a) => '${a.id}:${a.updatedAt}').join(',')}';
  }

  List<BookPage> _paginate(int chapter, List<Paragraph> paras, Size size) {
    final s = widget.settings;
    final annotated = <int>{
      for (var i = 0; i < paras.length; i++)
        if (widget.reader
            .annotationsForParagraph(paras[i], chapter: chapter)
            .isNotEmpty)
          i,
    };
    return paginate(
      paras,
      size,
      s,
      s.theme,
      annotated,
      base: DefaultTextStyle.of(context).style,
    );
  }

  void _rebuild(Size size) {
    final r = widget.reader;
    final sig = _signatureOf(r.chapterIndex, r.paragraphs.length, size);
    if (sig == _signature) return;
    _signature = sig;
    _size = size;
    _shown = -1;
    // New pages: the pictures of the old ones go, a page turned into this
    // chapter having landed.
    if (_curl case final curl?) {
      _curlRun.stop();
      _curl = null;
      _dragDir = 0;
      curl.dispose();
    }

    final ready = _laidOut[r.chapterIndex];
    _pages = ready?.$1 == sig
        ? ready!.$2
        : _paginate(r.chapterIndex, r.paragraphs, size);
    _laidOut
      ..removeWhere((c, _) => (c - r.chapterIndex).abs() > 1)
      ..[r.chapterIndex] = (sig, _pages);
    final (lead, trail) = _edges;
    _lead = lead;
    _trail = trail;

    final int initial;
    if (r.chapterIndex != _chapter) {
      _crossing = false;
      // Fresh chapter: open on the restored paragraph (0 unless a book was
      // just reopened), or on the last page (including trailing plate) when
      // paging backwards into it.
      _chapter = r.chapterIndex;
      initial = _landAtEnd
          ? _totalPages - 1
          : _pageContaining(r.initialParagraph);
      _landAtEnd = false;
      final textIdx = initial.clamp(0, _pages.length - 1);
      _topPara = _pages[textIdx].firstPara;
      _topStart = _pages[textIdx].firstStart;
      r.noteSeen(_topPara, _topStart);
    } else {
      // Same text, new geometry: stay on the words being read. The spot itself
      // is kept until a turn, so A+ then A- comes back to the very same page.
      initial = _pageOf(_topPara, _topStart);
    }

    final old = _ctrl;
    _ctrl = PageController(initialPage: initial + _lead);
    // Both deferred: _rebuild runs during build, when notifying listeners and
    // disposing a controller the old PageView still holds are both illegal.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      old?.dispose();
      if (mounted) {
        widget.pageInfo.value = (initial + 1, _totalPages);
        widget.reader.recordChapterViewport(
          atStart: initial == 0,
          atEnd: initial == _totalPages - 1,
        );
        _readyAround();
      }
    });
  }

  /// Once a turn has settled and its frame is out, in frames in which nothing
  /// moves: cut the chapters either side into pages, and draw the pages a turn
  /// would show under the reader, where nobody sees them. Whichever way the
  /// next turn goes, its page is laid out and its characters drawn once
  /// already — a character's first drawing is the slow one.
  void _readyAround() {
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (!mounted) return;
        final r = widget.reader;
        for (final c in [r.chapterIndex + 1, r.chapterIndex - 1]) {
          final paras = r.nearbyParagraphs(c);
          if (paras == null) continue;
          final sig = _signatureOf(c, paras.length, _size);
          if (_laidOut[c]?.$1 != sig) {
            _laidOut[c] = (sig, _paginate(c, paras, _size));
          }
        }
        final (lead, trail) = _edges;
        if (lead != _lead && !_crossing && _ctrl?.hasClients == true) {
          // A page comes in before this chapter's first: the same page is
          // shown under a new count, by a new controller.
          final page = _page;
          final old = _ctrl!;
          _ctrl = PageController(initialPage: page + lead);
          _lead = lead;
          WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
        }
        setState(() {
          _trail = trail;
          _shown = _page;
        });
      })
      ..ensureVisualUpdate();
  }

  /// The pages one turn away from [_shown], in this chapter, the one beside
  /// it or a plate at a chapter's end, each with the key its copy is drawn under.
  List<(Widget, GlobalKey)> _neighbours(ReadingTheme t) {
    if (_shown < 0 || _shown >= _totalPages) return const [];
    final c = widget.reader.chapterIndex;
    final n = _pages.length;
    final total = _totalPages;
    Widget page(BookPage p, int chapter, int at, int of) => _sheet(
      _PageView(
        page: p,
        settings: widget.settings,
        theme: t,
        reader: widget.reader,
        annotationMode: false,
        plain: true,
      ),
      chapter,
      at,
      of,
    );
    final before = widget.plateBefore;
    final after = widget.plateAfter;
    return [
      if (_shown > 0)
        (page(_pages[_shown - 1], c, _shown - 1, total), _prevKey)
      else if (before != null && c > 0)
        (PlateView.picture(before, t), _prevKey)
      else if (_laidOut[c - 1]?.$2 case final prev?)
        (page(prev.last, c - 1, prev.length - 1, prev.length), _prevKey),
      if (_shown < n - 1)
        (page(_pages[_shown + 1], c, _shown + 1, total), _nextKey)
      else if (_shown == n - 1 && after != null)
        (
          PlateView.picture(
            after,
            t,
            footer: widget.footer?.call(c, n, total),
          ),
          _nextKey,
        )
      else if (_laidOut[c + 1]?.$2 case final next?)
        (page(next.first, c + 1, 0, next.length), _nextKey),
    ];
  }

  /// A page's text in its margins, with its footer: all of one sheet, which
  /// is what slides and what a curl lifts.
  Widget _sheet(Widget text, int chapter, int page, int pages) {
    final padded = Padding(padding: widget.padding, child: text);
    final footer = widget.footer;
    if (footer == null) return padded;
    return Stack(
      fit: StackFit.expand,
      children: [
        padded,
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: IgnorePointer(child: footer(chapter, page, pages)),
        ),
      ],
    );
  }

  int _pageContaining(int paraIndex) {
    final i = _pages.lastIndexWhere((p) => p.firstPara <= paraIndex);
    return i < 0 ? 0 : i;
  }

  @override
  void dispose() {
    widget.tts?.removeListener(_onSpeech);
    _hold?.cancel();
    _ctrl?.dispose();
    _curlRun.dispose();
    _curl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final inner = Size(
          constraints.maxWidth - widget.padding.horizontal,
          constraints.maxHeight - widget.padding.vertical,
        );
        _rebuild(inner);
        _box = constraints.biggest;
        // Tap zones: left half of the page is back, right half is forward. Raw
        // pointer events, not a GestureDetector: a tap recognizer must wait out
        // the PageView's drag recognizer before it may fire, and that
        // arbitration is felt as lag on every single page turn.
        //
        // Pages ignore OS text scaling: pagination measures with TextPainter at
        // scale 1.0, and text drawn any larger than measured overflows every
        // page by a constant strip. Font size in the reader is the in-app
        // setting's job.
        return MediaQuery.withNoTextScaling(
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) {
              // A second finger leaves a page being dragged alone; one still
              // turning lands before the finger takes the next.
              if (_dragDir == 1 || _dragDir == -1) return;
              _downAt = e.position;
              _downLocal = e.localPosition;
              _downPage = _page;
              if (_curl != null) _endCurl();
              _dragDir = 0;
              _dragPointer = e.pointer;
              _dragDx = 0;
              _dragSpeed = VelocityTracker.withKind(e.kind);
              _held = false;
              _hold?.cancel();
              final tts = widget.tts;
              if (tts != null &&
                  !widget.annotationMode &&
                  tts.hasQueue &&
                  tts.activeParagraph >= 0) {
                final at = _textAt(e.position);
                if (at != null) {
                  _hold = Timer(holdToListen, () => _listenFrom(at));
                }
              }
            },
            onPointerMove: (e) {
              if ((e.position - _downAt).distance > 12) _hold?.cancel();
              if (_curlMode && !widget.annotationMode) _dragCurl(e);
            },
            // The pages do not scroll in 仿真: a notch of the wheel turns one,
            // and the notches that come while it turns are let go by.
            onPointerSignal: (_curlMode && !widget.annotationMode)
                ? (e) {
                    if (e is PointerScrollEvent &&
                        e.scrollDelta.dy != 0 &&
                        _curl == null) {
                      turn(e.scrollDelta.dy > 0 ? 1 : -1);
                    }
                  }
                : null,
            onPointerCancel: (_) {
              _hold?.cancel();
              _letGoCurl();
            },
            onPointerUp: (e) {
              _hold?.cancel();
              if (_held) {
                _held = false;
                _letGoCurl();
                return;
              }
              if (_letGoCurl()) return;
              final moved = e.position - _downAt;
              if (!widget.annotationMode &&
                  moved.dx.abs() > 40 &&
                  moved.dx.abs() > moved.dy.abs()) {
                // 仿真 has no sliding pages: a swipe the curl could not
                // take turns the page at once, if it would have turned it.
                if (_curlMode) {
                  final dir = moved.dx < 0 ? 1 : -1;
                  if (_dragTurns(dir)) turn(dir);
                } else if (moved.dx < 0 &&
                    _downPage >= _totalPages - 1 &&
                    _trail == 0) {
                  // No page of the next chapter to slide into yet.
                  turn(1);
                } else if (moved.dx > 0 && _downPage <= 0 && _lead == 0) {
                  turn(-1);
                }
                return;
              }
              if (!widget.annotationMode && moved.distance < 12) {
                switch (resolveReaderTap(
                  x: e.localPosition.dx,
                  width: constraints.maxWidth,
                  compact: widget.compactTapZones,
                  annotationMode: widget.annotationMode,
                )) {
                  case ReaderTapAction.previousPage:
                    turn(-1);
                  case ReaderTapAction.nextPage:
                    turn(1);
                  case ReaderTapAction.toggleControls:
                    widget.onToggleControls?.call();
                  case ReaderTapAction.none:
                    break;
                }
              }
            },
            child: Stack(
              fit: StackFit.expand,
              children: [
                for (final (page, key) in _neighbours(t))
                  IgnorePointer(
                    child: ExcludeSemantics(
                      child: RepaintBoundary(
                        key: key,
                        // On paper, for a picture of it to turn (_startCurl).
                        child: ColoredBox(color: t.background, child: page),
                      ),
                    ),
                  ),
                RepaintBoundary(
                  key: _currentKey,
                  child: ColoredBox(
                    color: t.background,
                    child: _pageView(context, t),
                  ),
                ),
                if (_curl case final curl?)
                  IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: PageCurlPainter(curl, t.background),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _pageView(BuildContext context, ReadingTheme t) => ScrollConfiguration(
    // Desktops exclude mouse dragging from scrollables by default; a page you
    // cannot drag with the mouse feels broken.
    behavior: ScrollConfiguration.of(
      context,
    ).copyWith(dragDevices: {PointerDeviceKind.touch, PointerDeviceKind.mouse}),
    child: NotificationListener<ScrollEndNotification>(
      onNotification: (n) {
        if (n.depth == 0) {
          _settled();
          _readyAround();
        }
        return false;
      },
      child: PageView.builder(
        // A new count of pages ahead of this chapter's is a new controller,
        // which a PageView only starts from its own page when it is new.
        key: ValueKey('$_signature|$_lead'),
        controller: _ctrl,
        // 仿真: the finger turns the page over (_dragCurl), never slides it.
        // In selection/annotation mode the page stays locked so dragging
        // selects text instead of turning the page.
        physics: (_curlMode || widget.annotationMode)
            ? const NeverScrollableScrollPhysics()
            : null,
        itemCount: _lead + _totalPages + _trail,
        onPageChanged: (at) {
          final i = at - _lead;
          if (i < 0 || i >= _totalPages) return;
          if (i < _pages.length) {
            _topPara = _pages[i].firstPara;
            _topStart = _pages[i].firstStart;
            widget.reader.onVisibleParagraph(_topPara);
            widget.reader.noteSeen(_topPara, _topStart);
          }
          widget.pageInfo.value = (i + 1, _totalPages);
          widget.reader.recordChapterViewport(
            atStart: i == 0,
            atEnd: i == _totalPages - 1,
          );
        },
        itemBuilder: (context, at) {
          final i = at - _lead;
          final c = widget.reader.chapterIndex;
          // Preview of previous chapter's trailing plate when sliding back off page 0.
          if (i < 0 && widget.plateBefore != null) {
            return PlateView.picture(widget.plateBefore!, t);
          }
          // This chapter's own trailing plate as its final page.
          if (i == _pages.length && widget.plateAfter != null) {
            return PlateView.picture(
              widget.plateAfter!,
              t,
              footer: widget.footer?.call(c, i, _totalPages),
            );
          }
          // The page of the chapter beside this one: its text only.
          final before = i < 0 ? _laidOut[c - 1]?.$2 : null;
          final after = i >= _totalPages ? _laidOut[c + 1]?.$2 : null;
          final beside = before?.last ?? after?.first;
          final n = _pages.length;
          final (chapter, place, of) = before != null
              ? (c - 1, before.length - 1, before.length)
              : after != null
              ? (c + 1, 0, after.length)
              : (c, i.clamp(0, n - 1), _totalPages);
          return _sheet(
            _PageView(
              page: beside ?? _pages[i.clamp(0, n - 1)],
              settings: widget.settings,
              theme: t,
              reader: widget.reader,
              annotationMode: beside == null && widget.annotationMode,
              onAnnotationSelection: widget.onAnnotationSelection,
              plain: beside != null,
              spoken: beside == null ? widget.tts : null,
            ),
            chapter,
            place,
            of,
          );
        },
      ),
    ),
  );
}

class _PageView extends StatelessWidget {
  final BookPage page;
  final ReadingSettings settings;
  final ReadingTheme theme;
  final ReaderState reader;
  final bool annotationMode;
  final ValueChanged<AnnotationDraft?>? onAnnotationSelection;

  /// Text only, for a page that may belong to another chapter than the
  /// reader's paragraphs: no annotation tags.
  final bool plain;

  /// The sentence being spoken is shown the way the scrolling reader shows it.
  final TtsController? spoken;

  const _PageView({
    required this.page,
    required this.settings,
    required this.theme,
    required this.reader,
    required this.annotationMode,
    this.onAnnotationSelection,
    this.plain = false,
    this.spoken,
  });

  /// [c]'s text as it was measured, justified: the indent in no colour, and a
  /// chunk cut off at the page's foot laid out with the rest of its paragraph
  /// so its last line is justified like the others. The spoken sentence is
  /// marked with a background only: the lines must break where pagination
  /// measured them.
  Widget _text(PageChunk c, TextStyle style) {
    final lead = c.leadingNonSource;
    final body = c.text.substring(lead);
    final spans = <TextSpan>[
      if (lead > 0)
        TextSpan(text: c.text.substring(0, lead), style: indentStyle),
    ];
    final tts = spoken;
    if (c.kind == ParaKind.body &&
        tts != null &&
        tts.activeParagraph == c.paraIndex &&
        tts.activeEnd > c.sourceStart &&
        tts.activeStart < c.sourceEnd) {
      int at(int source) => (source - c.sourceStart).clamp(0, body.length);
      final a = at(math.max(tts.activeStart, c.sourceStart));
      final b = at(math.min(tts.activeEnd, c.sourceEnd));
      spans
        ..add(TextSpan(text: body.substring(0, a)))
        ..add(
          TextSpan(
            text: body.substring(a, b),
            style: TextStyle(
              backgroundColor: theme.text.withValues(alpha: 0.13),
            ),
          ),
        )
        ..add(TextSpan(text: body.substring(b)));
    } else {
      spans.add(TextSpan(text: body));
    }
    if (c.tail.isNotEmpty) spans.add(TextSpan(text: c.tail));
    // Which words these are, for a finger held on them (_listenFrom).
    return MetaData(
      metaData: c,
      behavior: HitTestBehavior.translucent,
      child: Text.rich(
        TextSpan(style: style, children: spans),
        textAlign: TextAlign.justify,
        maxLines: c.tail.isEmpty ? null : c.lines,
        overflow: TextOverflow.clip,
        semanticsLabel: body,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ty = _Typography(settings, theme);
    final children = <Widget>[];
    for (var i = 0; i < page.chunks.length; i++) {
      final c = page.chunks[i];
      if (i > 0) {
        children.add(
          SizedBox(
            height:
                ty.spacingAfter(page.chunks[i - 1].kind) +
                ty.spacingBefore(c.kind),
          ),
        );
      }
      final plainText = switch (c.kind) {
        ParaKind.volume => Center(child: Text(c.text, style: ty.style(c.kind))),
        ParaKind.interstitial => Container(
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                color: theme.muted.withValues(alpha: 0.4),
                width: 2,
              ),
            ),
          ),
          child: _text(c, ty.style(c.kind)),
        ),
        ParaKind.body => _text(c, ty.style(c.kind)),
        _ => Text(c.text, style: ty.style(c.kind)),
      };
      final text = annotationMode && c.kind == ParaKind.body
          ? SelectableText.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: c.text.substring(0, c.leadingNonSource),
                    style: indentStyle,
                  ),
                  TextSpan(text: c.text.substring(c.leadingNonSource)),
                ],
              ),
              style: ty.style(c.kind),
              onSelectionChanged: (selection, _) {
                final paragraph = reader.paragraphs[c.paraIndex];
                final start =
                    (c.sourceStart + selection.start - c.leadingNonSource)
                        .clamp(c.sourceStart, c.sourceEnd);
                final end = (c.sourceStart + selection.end - c.leadingNonSource)
                    .clamp(c.sourceStart, c.sourceEnd);
                if (selection.isCollapsed || end <= start) {
                  onAnnotationSelection?.call(null);
                  return;
                }
                onAnnotationSelection?.call(
                  AnnotationDraft(
                    chapter: reader.chapterIndex,
                    paragraph: paragraph,
                    start: start,
                    end: end,
                  ),
                );
              },
            )
          : plainText;
      final annotations = c.endsParagraph && !plain
          ? reader.annotationsForParagraph(reader.paragraphs[c.paraIndex])
          : const <BookAnnotation>[];
      children.add(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            text,
            if (annotations.isNotEmpty)
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => showAnnotationComments(
                  context,
                  reader: reader,
                  settings: settings,
                  paragraph: reader.paragraphs[c.paraIndex],
                  annotations: annotations,
                ),
                child: Padding(
                  padding: const EdgeInsets.only(top: 3, bottom: 1),
                  child: Text(
                    '◌ ${annotations.length}',
                    style: TextStyle(color: theme.muted, fontSize: 9),
                  ),
                ),
              ),
          ],
        ),
      );
    }
    // Whatever measuring got wrong stays on its own page instead of spilling
    // into the margin under it.
    return ClipRect(
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: page.width,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      ),
    );
  }
}
