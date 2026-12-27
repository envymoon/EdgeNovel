import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import 'ambient_audio.dart';
import 'annotation_page.dart';
import 'app_localizations.dart';
import 'ai_page.dart';
import 'ai_runtime_page.dart';
import 'background_task_bar.dart';
import 'bloom.dart';
import 'book_finish_report.dart';
import 'dictionary.dart';
import 'dictionary_page.dart';
import 'easter_eggs.dart';
import 'easter_eggs_page.dart';
import 'book_detail_page.dart';
import 'font_manager.dart';
import 'font_page.dart';
import 'gesture_turn.dart';
import 'gesture_turn_page.dart';
import 'night_toggle.dart';
import 'pace_page.dart';
import 'paged_reader.dart';
import 'plate_view.dart';
import 'platform_services.dart';
import 'reading_assistant_drawer.dart';
import 'platform_support.dart';
import 'reader_state.dart';
import 'search_page.dart';
import 'src/rust/api/book.dart';
import 'src/rust/api/dict.dart';
import 'src/rust/api/image.dart';
import 'src/rust/api/stats.dart' as stats;
import 'text_cleanup_page.dart';
import 'theme.dart';
import 'toc_drawer.dart';
import 'tts_chapters_page.dart';
import 'tts_controller.dart';
import 'tts_panel.dart';
import 'tts_prepare.dart';
import 'tts_text.dart';
import 'tts_server_page.dart';
import 'wheel_glide.dart';

class ReaderPage extends StatefulWidget {
  final ReaderState reader;
  final ReadingSettings settings;
  final ValueChanged<ShelfItem?> onBack;
  final LocalSpeechSynthesizer? localSpeech;
  final bool enableTtsIo;

  const ReaderPage({
    super.key,
    required this.reader,
    required this.settings,
    required this.onBack,
    this.localSpeech,
    this.enableTtsIo = true,
  });

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _itemScroll = ItemScrollController();
  final _positions = ItemPositionsListener.create();
  final _pagedKey = GlobalKey<PagedReaderState>();

  /// (current page, pages in chapter), fed by the paged reader. A notifier so
  /// only the bottom-bar text rebuilds on every page turn.
  final _pageInfo = ValueNotifier<(int, int)>((1, 1));

  /// The paragraph at the top of the scrolling list, for the footer.
  final _scrollTop = ValueNotifier<int>(0);

  /// This reader's own pace in characters a minute, as 阅读数据 measures it;
  /// null until there is enough reading to say. Kept across books, and asked
  /// for again each time one opens.
  static double? _cpm;

  late final TtsController _tts;

  Timer? _eggTimer;
  Timer? _eyeReminderTimer;
  int _eyeReminderSeconds = 0;
  bool _eyeReminderShowing = false;
  late bool _lastEyeReminderOn;
  late int _lastEyeReminderMinutes;
  int _lastPageNum = 1;
  int _eggWindowChars = 0;
  List<double?>? _eggPace;

  bool get _isPaged => widget.settings.pageMode != PageMode.scroll;

  @override
  void initState() {
    super.initState();
    unawaited(_loadPace());
    _positions.itemPositions.addListener(_onScroll);
    _tts = TtsController(
      widget.reader,
      widget.settings,
      localSpeech: widget.localSpeech,
      enableIo: widget.enableTtsIo && AppPlatformSupport.hasReadAloud,
    );
    _tts.addListener(_onTtsTick);
    TtsPrepare.instance.addListener(_onPrepareTick);
    _resumed = AppLifecycleListener(
      onResume: _onReaderResume,
      onHide: _onReaderBackground,
      onPause: _onReaderBackground,
      onDetach: _onReaderBackground,
    );
    widget.reader.addListener(_onChapter);
    _pageInfo.addListener(_onEggPageTurn);
    _initEasterEggs();
    spokenChapterWanted.addListener(_onSpokenWanted);
    // Opened for a chapter tapped in 已合成.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onSpokenWanted());
    _unlistenGesture = GestureTurn.instance.listen(_onGesture);
    GestureTurn.instance.gaze.addListener(_onGazeDistance);
    widget.settings.addListener(_syncGesture);
    widget.settings.addListener(_syncAmbient);
    _syncGesture();
    _syncAmbient();
    _lastEyeReminderOn = widget.settings.eyeCareReminder;
    _lastEyeReminderMinutes = widget.settings.eyeCareReminderMinutes;
    widget.settings.addListener(_syncEyeReminder);
    _eyeReminderTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _onEyeReminderTick(),
    );
  }

  void _onReaderBackground() {
    _eyeReminderSeconds = 0;
    _eggWindowChars = 0;
    _gestureResumeTimer?.cancel();
    EasterEggEngine.instance.onBackground();
    if (_gestureOn) {
      _gestureOn = false;
      unawaited(GestureTurn.instance.stop('reader'));
    }
    if (_tooClose) {
      _closeSince = null;
      if (mounted) setState(() => _tooClose = false);
    }
    if (!_tts.playing && AmbientAudio.instance.playing) {
      unawaited(AmbientAudio.instance.stop());
    }
  }

  void _onReaderResume() {
    _onPrepareTick();
    EasterEggEngine.instance.onResume();
    _syncAmbient();
    // Wait briefly after resume so iOS Face ID unlock finishes releasing the
    // TrueDepth camera before ARSession restarts.
    _gestureResumeTimer?.cancel();
    _gestureResumeTimer = Timer(const Duration(milliseconds: 350), () {
      if (mounted) _syncGesture();
    });
  }

  void _syncEyeReminder() {
    final on = widget.settings.eyeCareReminder;
    final mins = widget.settings.eyeCareReminderMinutes;
    if (on != _lastEyeReminderOn || mins != _lastEyeReminderMinutes) {
      _lastEyeReminderOn = on;
      _lastEyeReminderMinutes = mins;
      _eyeReminderSeconds = 0;
    }
  }

  void _onEyeReminderTick() {
    if (!mounted ||
        !widget.settings.eyeCareReminder ||
        _eyeReminderShowing ||
        _closing) {
      return;
    }
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) return;
    _eyeReminderSeconds += 5;
    final target = widget.settings.eyeCareReminderMinutes * 60;
    if (_eyeReminderSeconds < target) return;
    _eyeReminderSeconds = 0;
    unawaited(_showEyeReminderDialog());
  }

  Future<void> _showEyeReminderDialog() async {
    if (!mounted || _eyeReminderShowing) return;
    _eyeReminderShowing = true;
    final t = widget.settings.theme;
    final mins = widget.settings.eyeCareReminderMinutes;
    try {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: t.raisedSurface,
          icon: Icon(Icons.visibility_outlined, color: t.muted, size: 28),
          title: Text('护眼提醒', style: TextStyle(color: t.text, fontSize: 17)),
          content: Text(
            '已经连续阅读 $mins 分钟了，建议远眺 20 秒、眨眨眼，让眼睛休息一下。',
            style: TextStyle(color: t.muted, fontSize: 13.5, height: 1.55),
          ),
          actions: [
            TextButton(
              onPressed: () {
                widget.settings.setEyeCareReminder(false);
                Navigator.pop(dialogContext);
              },
              child: Text('关闭提醒', style: TextStyle(color: t.muted)),
            ),
            FilledButton.tonal(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('知道了'),
            ),
          ],
        ),
      );
    } finally {
      _eyeReminderShowing = false;
      _eyeReminderSeconds = 0;
    }
  }

  void _initEasterEggs() {
    final info = widget.reader.info;
    if (info != null) {
      EasterEggEngine.instance.onBookOpen(
        bookId: info.id,
        bookTitle: info.title,
        totalChars: info.charCount.toInt(),
        currentChapter: widget.reader.chapterIndex,
        enabled: widget.settings.easterEggs,
      );
      unawaited(
        loadPace(info.path, info.chapters.length)
            .then((v) {
              if (mounted) _eggPace = v;
            })
            .catchError((_) {}),
      );
    }
    _eggTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      final cur = widget.reader.info;
      if (!mounted || cur == null) return;
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) {
        _eggWindowChars = 0;
        return;
      }
      final chars = _eggWindowChars;
      _eggWindowChars = 0;
      EasterEggEngine.instance.onSpeedWindow(
        chars: chars,
        secs: 30,
        baselineCharsPerMin: _cpm,
        bookTitle: cur.title,
        enabled: widget.settings.easterEggs,
        ttsPlaying: _tts.playing,
      );
    });
  }

  void _onEggPageTurn() {
    final info = widget.reader.info;
    if (info == null) return;
    final page = _pageInfo.value.$1;
    final backward = page < _lastPageNum;
    _lastPageNum = page;
    // Estimate visible page text sample from current chapter paragraphs.
    final paras = widget.reader.paragraphs;
    var sample = '';
    if (paras.isNotEmpty) {
      final totalPages = math.max(_pageInfo.value.$2, 1);
      final idx = (((page - 1) / totalPages) * paras.length)
          .floor()
          .clamp(0, paras.length - 1);
      final end = math.min(idx + 6, paras.length);
      sample = paras.sublist(idx, end).join('\n');
      if (!backward) _eggWindowChars += sample.length.clamp(80, 700);
    }
    EasterEggEngine.instance.onPageTurn(
      backward: backward,
      visibleText: sample,
      baselineCharsPerMin: _cpm,
      bookTitle: info.title,
      enabled: widget.settings.easterEggs,
      ttsPlaying: _tts.playing,
    );
  }

  /// 视线翻页 & 阅读距离提醒: TrueDepth runs while either feature is on.
  late final void Function() _unlistenGesture;
  var _gestureOn = false;
  Timer? _gestureResumeTimer;
  var _tooClose = false;
  var _tooCloseCm = 0;
  DateTime? _closeSince;
  DateTime _distanceSnoozeUntil = DateTime.fromMillisecondsSinceEpoch(0);

  void _syncAmbient() {
    unawaited(
      AmbientAudio.instance.sync(
        enabled: widget.settings.ambientEnabled,
        scene: widget.settings.ambientScene,
        volume: widget.settings.ambientVolume,
        timerMinutes: widget.settings.ambientTimerMinutes,
        onSleepExpired: () {
          if (mounted) widget.settings.setAmbientEnabled(false);
        },
      ),
    );
  }

  void _syncGesture() {
    final s = widget.settings;
    final want =
        GestureTurn.available && (s.gestureTurn || s.eyeDistanceReminder);
    if (!s.eyeDistanceReminder && _tooClose) {
      _closeSince = null;
      if (mounted) setState(() => _tooClose = false);
    }
    if (want == _gestureOn) {
      if (want) {
        unawaited(GestureTurn.instance.watch(s.readerGazeConfig));
      }
      return;
    }
    _gestureOn = want;
    if (want) {
      unawaited(
        GestureTurn.instance.start('reader', s.readerGazeConfig).then((failed) {
          if (failed != null) {
            _gestureOn = false;
            if (mounted && s.eyeDistanceReminder && !s.gestureTurn) {
              s.setEyeDistanceReminder(false);
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(content: Text(failed)));
            }
          }
        }),
      );
    } else {
      _closeSince = null;
      if (_tooClose && mounted) setState(() => _tooClose = false);
      unawaited(GestureTurn.instance.stop('reader'));
    }
  }

  void _onGazeDistance() {
    if (!mounted || !_gestureOn || !widget.settings.eyeDistanceReminder) {
      return;
    }
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final now = DateTime.now();
    if (now.isBefore(_distanceSnoozeUntil)) {
      _closeSince = null;
      if (_tooClose) setState(() => _tooClose = false);
      return;
    }
    final dist = GestureTurn.instance.gaze.value.distanceCm;
    final limit = widget.settings.eyeDistanceCm;
    if (dist == null) {
      _closeSince = null;
      if (_tooClose) setState(() => _tooClose = false);
      return;
    }
    if (dist < limit) {
      _closeSince ??= now;
      final cm = dist.round();
      if (!_tooClose && now.difference(_closeSince!).inMilliseconds >= 2200) {
        setState(() {
          _tooClose = true;
          _tooCloseCm = cm;
        });
      } else if (_tooClose && cm != _tooCloseCm) {
        setState(() => _tooCloseCm = cm);
      }
    } else if (dist >= limit + 3) {
      _closeSince = null;
      if (_tooClose) setState(() => _tooClose = false);
    }
  }

  Future<void> _openGestureTurn() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => GestureTurnPage(settings: widget.settings),
      ),
    );
    if (mounted) _syncGesture();
  }

  void _onGesture() {
    if (!_gestureOn || !widget.settings.gestureTurn || !mounted) return;
    // Not while a page is open over the book.
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _page(1);
  }

  @override
  void dispose() {
    _lookupTimer?.cancel();
    _eggTimer?.cancel();
    _eyeReminderTimer?.cancel();
    _gestureResumeTimer?.cancel();
    widget.settings.removeListener(_syncEyeReminder);
    widget.settings.removeListener(_syncAmbient);
    unawaited(AmbientAudio.instance.stop());
    _pageInfo.removeListener(_onEggPageTurn);
    EasterEggEngine.instance.dismissBanner();
    _unlistenGesture();
    GestureTurn.instance.gaze.removeListener(_onGazeDistance);
    widget.settings.removeListener(_syncGesture);
    if (_gestureOn) unawaited(GestureTurn.instance.stop('reader'));
    spokenChapterWanted.removeListener(_onSpokenWanted);
    widget.reader.removeListener(_onChapter);
    _positions.itemPositions.removeListener(_onScroll);
    _tts.removeListener(_onTtsTick);
    TtsPrepare.instance.removeListener(_onPrepareTick);
    _resumed.dispose();
    _tts.dispose();
    _pageInfo.dispose();
    _scrollTop.dispose();
    super.dispose();
  }

  Future<void> _loadPace() async {
    try {
      final insights = await stats.readingInsights(
        tzSecs: DateTime.now().timeZoneOffset.inSeconds,
      );
      if (mounted && insights.speed != _cpm) {
        setState(() => _cpm = insights.speed);
      }
    } catch (_) {
      // No pace, no estimate: the footer leaves it out.
    }
  }

  /// The last paragraph we scrolled to. The controller also notifies as
  /// background synthesis finishes sentences, which must not re-trigger a
  /// scroll — only a genuine change of spoken paragraph does.
  int _followed = -1;
  int _observedChapter = -1;
  bool _atChapterEnd = false;
  bool _closing = false;
  bool _annotationMode = false;
  AnnotationDraft? _annotationDraft;

  /// What the dictionary says about the selection, looked up once it rests.
  List<DictEntry> _found = const [];
  Timer? _lookupTimer;
  bool _chromeVisible = true;

  void _toggleChrome() {
    if (_annotationMode) return;
    setState(() => _chromeVisible = !_chromeVisible);
  }

  /// Follow the spoken paragraph: scroll it into view (scroll mode; the paged
  /// reader turns its own pages to it).
  void _onTtsTick() {
    final msg = _tts.notice;
    if (msg != null) {
      _tts.clearNotice();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            action: SnackBarAction(
              // On iPhone what is wanted is more spoken, from the panel.
              label: context.tr(
                AppPlatformSupport.speaksByChapter ? '合成' : '设置',
              ),
              onPressed: _openTtsSettings,
            ),
          ),
        );
      }
    }
    final info = widget.reader.info;
    if (info != null) {
      EasterEggEngine.instance.onTtsState(
        playing: _tts.playing,
        bookTitle: info.title,
        enabled: widget.settings.easterEggs,
      );
    }
    final i = _tts.activeParagraph;
    if (i == _followed) return;
    _followed = i;
    if (_isPaged || i < 0 || !_itemScroll.isAttached) return;
    _itemScroll.scrollTo(
      index: i,
      alignment: 0.35,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    );
  }

  /// Voice, pace and server all live on one page, because they are one decision:
  /// where the reading voice comes from. On iPhone 听书 is one panel.
  Future<void> _openTtsSettings() async {
    if (AppPlatformSupport.speaksByChapter) return _openTtsPanel();
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => TtsServerPage(settings: widget.settings),
      ),
    );
    await _tts.onVoiceOrSpeedChanged();
  }

  /// A chapter tapped in 已合成: this book's is gone to, with the panel open
  /// on it; another book's closes this one, and the app opens that one.
  Future<void> _onSpokenWanted() async {
    final want = spokenChapterWanted.value;
    if (want == null || !mounted || _closing) return;
    final (book, chapter) = want;
    Navigator.of(context).popUntil((route) => route.isFirst);
    if (widget.reader.info?.id != book) {
      await _close();
      return;
    }
    spokenChapterWanted.value = null;
    if (widget.reader.chapterIndex != chapter) {
      if (_tts.playing || _tts.hasQueue) await _tts.stop();
      await widget.reader.goToChapter(chapter);
    }
    if (mounted) await _openTtsPanel();
  }

  /// iPhone: play what has been spoken, speak more, voice and pace.
  Future<void> _openTtsPanel() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      elevation: 0,
      isScrollControlled: true,
      builder: (_) => TtsPanel(
        reader: widget.reader,
        settings: widget.settings,
        tts: _tts,
        localSpeech: widget.localSpeech,
        onPlay: _toggleTts,
        onDownloadVoice: _openVoiceDownload,
      ),
    );
  }

  Future<void> _openVoiceDownload() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => AiPage(settings: widget.settings, showVoice: true),
      ),
    );
    await _tts.onVoiceOrSpeedChanged();
  }

  late final AppLifecycleListener _resumed;

  /// A job that failed behind the screen says so once the reader is back.
  void _onPrepareTick() {
    final job = TtsPrepare.instance;
    final why = job.error;
    if (why == null || job.running || !mounted) return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    job.error = null;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('${context.tr('提前合成失败')}：$why')));
  }

  /// 提前合成 is the local engine's; a server is asked as the voice goes.
  bool get _canPrepare => !widget.settings.ttsRemote;

  bool get _preparingThis =>
      TtsPrepare.instance.running &&
      TtsPrepare.instance.bookId == widget.reader.info?.id;

  String get _prepareLabel => _preparingThis
      ? '停止提前合成 · ${(TtsPrepare.instance.fraction * 100).floor()}%'
      : '提前合成…';

  /// Speak this chapter and the next few into the cache, or stop doing so.
  Future<void> _prepareTts() async {
    final job = TtsPrepare.instance;
    if (_preparingThis) {
      job.cancel();
      return;
    }
    final info = widget.reader.info;
    if (info == null) return;
    final count = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('提前合成'),
        children: [
          for (final (n, label) in const [
            (1, '本章'),
            (5, '5 章'),
            (10, '10 章'),
            (20, '20 章'),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, n),
              child: Text(label),
            ),
        ],
      ),
    );
    if (count == null || !mounted) return;
    unawaited(
      job.start(
        book: info,
        fromChapter: widget.reader.chapterIndex,
        count: count,
        voice: widget.settings.ttsLocalVoice,
        speech: widget.localSpeech,
      ),
    );
  }

  Future<void> _toggleTts() async {
    try {
      await _tts.toggle();
    } catch (e) {
      if (!mounted) return;
      // With no voice installed and no server set up there is nothing to
      // read with; the voice's download is on the AI page, not on the 听书
      // settings page. On iPhone a chapter not spoken yet is spoken from the
      // panel.
      final spoken = AppPlatformSupport.speaksByChapter;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('$e'),
          action: SnackBarAction(
            label: context.tr(spoken ? '合成' : '去下载'),
            onPressed: spoken ? _openTtsPanel : _openVoiceDownload,
          ),
        ),
      );
    }
  }

  ShelfItem? get _currentBook {
    final id = widget.reader.info?.id;
    for (final book in widget.reader.shelf) {
      if (book.id == id) return book;
    }
    return null;
  }

  void _openPage(Widget page) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  /// The page stays in full view above the panel, undimmed, so each change
  /// shows on the text it changes.
  void _openAppearance() {
    showModalBottomSheet<void>(
      context: context,
      barrierColor: Colors.transparent,
      backgroundColor: Colors.transparent,
      elevation: 0,
      isScrollControlled: true,
      builder: (_) => SettingsSheet(settings: widget.settings),
    );
  }

  /// Under the left thumb with the bars: the TOC button, the night switch, and
  /// beside it the way to everything else about how the page looks. Always the
  /// same widget, hidden rather than removed: see [NightToggle.visible].
  Widget _thumbButtons(ReadingTheme t, {required bool visible}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (visible) ...[
        FloatingActionButton.small(
          heroTag: null,
          tooltip: context.tr('目录'),
          elevation: 1,
          backgroundColor: t.raisedSurface,
          foregroundColor: t.text,
          onPressed: () => _scaffoldKey.currentState?.openDrawer(),
          child: const Icon(Icons.list),
        ),
        const SizedBox(width: 12),
      ],
      NightToggle(settings: widget.settings, floating: true, visible: visible),
      if (visible) ...[
        const SizedBox(width: 12),
        FloatingActionButton.small(
          heroTag: null,
          tooltip: context.tr('阅读外观'),
          elevation: 1,
          backgroundColor: t.raisedSurface,
          foregroundColor: t.text,
          onPressed: _openAppearance,
          child: const Text(
            'Aa',
            translate: false,
            style: TextStyle(fontSize: 15),
          ),
        ),
      ],
    ],
  );

  /// 字典: the text becomes selectable; a selection is looked up, and can be
  /// kept as a 标注.
  Future<void> _startSelecting() async {
    if (_tts.playing || _tts.hasQueue) await _tts.stop();
    if (!mounted) return;
    setState(() {
      _annotationMode = true;
      _chromeVisible = true;
    });
    _setAnnotationDraft(null);
  }

  /// The 标注 kept so far.
  Future<void> _openAnnotations() async {
    final start = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            AnnotationPage(reader: widget.reader, settings: widget.settings),
      ),
    );
    if (start == true && mounted) await _startSelecting();
  }

  Future<void> _openDictionary() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => DictionaryPage(settings: widget.settings),
      ),
    );
    if (mounted) await _lookUp();
  }

  void _setAnnotationDraft(AnnotationDraft? draft) {
    if (!_annotationMode || _annotationDraft == draft) return;
    setState(() {
      _annotationDraft = draft;
      if (draft == null) _found = const [];
    });
    _lookupTimer?.cancel();
    if (draft != null) {
      _lookupTimer = Timer(const Duration(milliseconds: 250), _lookUp);
    }
  }

  Future<void> _lookUp() async {
    final draft = _annotationDraft;
    if (draft == null) return;
    final found = await Dictionary.instance.lookup(draft.quote);
    if (mounted && _annotationDraft == draft) {
      setState(() => _found = found);
      if (found.isNotEmpty) {
        final title = widget.reader.info?.title ?? '';
        EasterEggEngine.instance.onDictionaryLookup(
          bookTitle: title,
          enabled: widget.settings.easterEggs,
        );
      }
    }
  }

  void _exitAnnotationMode() {
    if (!_annotationMode) return;
    _lookupTimer?.cancel();
    setState(() {
      _annotationMode = false;
      _annotationDraft = null;
      _found = const [];
      _chromeVisible = true;
    });
  }

  Future<void> _saveAnnotationDraft() async {
    final draft = _annotationDraft;
    if (draft == null) return;
    await showAnnotationEditor(
      context,
      reader: widget.reader,
      settings: widget.settings,
      paragraph: draft.paragraph,
      draft: draft,
    );
    if (mounted) _setAnnotationDraft(null);
  }

  /// The selection is the site's, not the book's: 文本整理 finds it, and the
  /// lines like it, everywhere in the book.
  void _markAsAd() {
    final draft = _annotationDraft;
    final book = _currentBook;
    if (draft == null || book == null) return;
    EasterEggEngine.instance.onAdMarked(
      bookTitle: book.title,
      enabled: widget.settings.easterEggs,
    );
    _setAnnotationDraft(null);
    _openPage(
      TextCleanupPage(
        book: book,
        reader: widget.reader,
        settings: widget.settings,
        phrase: draft.quote,
      ),
    );
  }

  Future<void> _openBookDetail() async {
    var book = _currentBook;
    if (book == null) {
      await widget.reader.loadLibrary();
      if (!mounted) return;
      book = _currentBook;
    }
    if (book == null) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BookDetailPage(
          book: book!,
          reader: widget.reader,
          settings: widget.settings,
          onRead: (chapter, offset) async {
            if (chapter != null) {
              if (offset == null) {
                await widget.reader.goToChapter(chapter);
              } else {
                await widget.reader.goToOffset(chapter, offset);
              }
            }
            if (mounted) Navigator.pop(context);
          },
        ),
      ),
    );
    if (mounted) _reloadPlates();
  }

  /// All 章间立绘 drawn for the current book, keyed by the chapter index they
  /// follow. Loaded once per book so page turns know synchronously whether a
  /// chapter ends with a plate — zero stutter, zero overlay.
  int? _plateBook;
  int _plateChapter = -1;
  Map<int, String> _bookPlates = const {};

  String? get _plateBefore => _bookPlates[widget.reader.chapterIndex - 1];
  String? get _plateAfter => _bookPlates[widget.reader.chapterIndex];

  void _reloadPlates() {
    final book = widget.reader.info?.id;
    if (book == null) return;
    listPlates(bookId: book).then((items) {
      if (!mounted || widget.reader.info?.id != book) return;
      setState(() {
        _bookPlates = {for (final item in items) item.chapter: item.path};
      });
    });
  }

  void _onChapter() {
    final book = widget.reader.info?.id;
    final chapter = widget.reader.chapterIndex;
    if (book == null || (book == _plateBook && chapter == _plateChapter)) {
      return;
    }
    final newBook = book != _plateBook;
    _plateBook = book;
    _plateChapter = chapter;
    if (newBook) {
      _bookPlates = const {};
      _reloadPlates();
    }
    EasterEggEngine.instance.onChapterChanged(
      chapterIndex: chapter,
      totalChapters: widget.reader.info?.chapters.length ?? 0,
      paceScores: _eggPace,
      bookTitle: widget.reader.info?.title ?? '',
      enabled: widget.settings.easterEggs,
    );
  }

  /// From the table of contents: open [chapter] directly on its trailing plate.
  Future<void> _showPlate(int chapter) async {
    final info = widget.reader.info;
    if (info == null) return;
    var path = _bookPlates[chapter];
    if (path == null) {
      path = await platePath(bookId: info.id, chapter: chapter);
      if (path == null || !mounted) return;
      setState(() {
        _bookPlates = Map<int, String>.from(_bookPlates)..[chapter] = path!;
      });
    }
    if (widget.reader.chapterIndex == chapter) {
      if (_isPaged) {
        _pagedKey.currentState?.jumpToPlate();
      } else if (_itemScroll.isAttached) {
        _itemScroll.jumpTo(index: widget.reader.paragraphs.length);
      }
      return;
    }
    if (_isPaged) {
      _pagedKey.currentState?.landAtEnd();
      await widget.reader.goToChapter(chapter);
    } else {
      await widget.reader.goToChapter(chapter);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _itemScroll.isAttached) {
          _itemScroll.jumpTo(index: widget.reader.paragraphs.length);
        }
      });
    }
  }

  /// Chapter navigation by hand invalidates the read-aloud queue, so stop it.
  void _navChapter(void Function() go) {
    if (_tts.playing) _tts.stop();
    go();
  }

  Future<void> _nextChapter() async {
    if (_tts.playing) await _tts.stop();
    await widget.reader.next();
  }

  void _onScroll() {
    final visible = _positions.itemPositions.value;
    if (visible.isEmpty) return;
    if (_observedChapter != widget.reader.chapterIndex) {
      _observedChapter = widget.reader.chapterIndex;
      _atChapterEnd = false;
    }
    final last =
        widget.reader.paragraphs.length - 1 + (_plateAfter != null ? 1 : 0);
    _atChapterEnd =
        last >= 0 &&
        visible.any(
          (position) =>
              position.index == last && position.itemTrailingEdge <= 1.02,
        );
    final atChapterStart = visible.any(
      (position) => position.index == 0 && position.itemLeadingEdge >= -0.02,
    );
    unawaited(
      widget.reader.recordChapterViewport(
        atStart: atChapterStart,
        atEnd: _atChapterEnd,
      ),
    );
    final top = visible
        .where((p) => p.itemTrailingEdge > 0)
        .reduce((a, b) => a.itemLeadingEdge < b.itemLeadingEdge ? a : b);
    widget.reader.onVisibleParagraph(top.index);
    _scrollTop.value = top.index;
  }

  /// Page margins for paragraph [i] of the scrolling list. They belong to the
  /// items rather than the list so the wheel glides wherever the pointer rests.
  EdgeInsets _itemPadding(EdgeInsets page, int i) => page.copyWith(
    top: i == 0 ? null : 0,
    bottom: i == widget.reader.paragraphs.length - 1 ? 60 : 0,
  );

  void _openFinishReport() {
    final info = widget.reader.info;
    if (info == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BookFinishReportPage(
          bookId: info.id,
          settings: widget.settings,
        ),
      ),
    );
  }

  Widget _scrollList(
    EdgeInsets readerPadding,
    ReadingTheme t, {
    required bool compact,
  }) => ListenableBuilder(
    listenable: _tts,
    builder: (context, _) {
      final info = widget.reader.info;
      final isLastChapter =
          info != null && widget.reader.chapterIndex >= info.chapters.length - 1;
      final paraCount = widget.reader.paragraphs.length;
      final platePathNow = _plateAfter;
      final hasPlate = platePathNow != null;
      final extraCount = (hasPlate ? 1 : 0) + (isLastChapter ? 1 : 0);
      return ScrollablePositionedList.builder(
        key: ValueKey(widget.reader.chapterIndex),
        initialScrollIndex: widget.reader.initialParagraph,
        itemScrollController: _itemScroll,
        itemPositionsListener: _positions,
        itemCount: paraCount + extraCount,
        itemBuilder: (context, i) {
          if (hasPlate && i == paraCount) {
            return WheelGlide(
              scale: widget.settings.wheelScale,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  readerPadding.left,
                  18,
                  readerPadding.right,
                  isLastChapter ? 16 : readerPadding.bottom,
                ),
                child: Center(child: PlateView.inline(platePathNow, t)),
              ),
            );
          }
          if (isLastChapter && i == paraCount + (hasPlate ? 1 : 0)) {
            return WheelGlide(
              scale: widget.settings.wheelScale,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  readerPadding.left,
                  12,
                  readerPadding.right,
                  readerPadding.bottom,
                ),
                child: BookFinishReportCard(
                  bookId: info.id,
                  theme: t,
                  onOpenFull: _openFinishReport,
                  onBackToShelf: () =>
                      Navigator.of(context).popUntil((r) => r.isFirst),
                ),
              ),
            );
          }
          return WheelGlide(
            scale: widget.settings.wheelScale,
            child: Padding(
              padding: _itemPadding(readerPadding, i),
              child: ParagraphView(
                para: widget.reader.paragraphs[i],
                settings: widget.settings,
                theme: t,
                active: _tts.activeParagraph == i,
                activeStart: _tts.activeParagraph == i ? _tts.activeStart : -1,
                onTapSentence: compact || !AppPlatformSupport.hasReadAloud
                    ? null
                    : (start) => _tts.seekToSentence(i, start),
                // On a phone a tap is the menu: a finger held on a sentence
                // reads on from it, while one is lit.
                onHoldSentence:
                    compact && _tts.hasQueue && _tts.activeParagraph >= 0
                    ? (start) => _tts.listenFrom(i, start)
                    : null,
                annotations: widget.reader.annotationsForParagraph(
                  widget.reader.paragraphs[i],
                ),
                onShowAnnotations: (annotations) => showAnnotationComments(
                  context,
                  reader: widget.reader,
                  settings: widget.settings,
                  paragraph: widget.reader.paragraphs[i],
                  annotations: annotations,
                ),
                annotationMode: _annotationMode,
                annotationChapter: widget.reader.chapterIndex,
                onAnnotationSelection: _setAnnotationDraft,
              ),
            ),
          );
        },
      );
    },
  );

  /// Where the reader is while the bars are away: the chapter, how long it has
  /// left at this reader's own pace, and when reading by pages, the page.
  Widget _footer(BookInfo info, ReadingTheme t) => ListenableBuilder(
    listenable: Listenable.merge([_pageInfo, _scrollTop]),
    builder: (context, _) => _footerRow(
      info,
      t,
      widget.reader.chapterIndex,
      _minutesLeft(_pageInfo.value),
      null,
    ),
  );

  /// The footer of one page ([page] counted from 0), drawn on that page.
  Widget _pageFooter(
    BookInfo info,
    ReadingTheme t,
    int chapter,
    int page,
    int pages,
  ) => _footerRow(
    info,
    t,
    chapter,
    chapter == widget.reader.chapterIndex
        ? _minutesLeft((page + 1, pages))
        : null,
    '${page + 1}/$pages',
  );

  Widget _footerRow(
    BookInfo info,
    ReadingTheme t,
    int chapter,
    int? minutes,
    String? pageNumber,
  ) {
    final style = TextStyle(
      color: t.muted.withValues(alpha: 0.8),
      fontSize: 11,
      height: 1.2,
    );
    return Row(
      children: [
        Expanded(
          child: Text(
            chapter >= 0 && chapter < info.chapters.length
                ? info.chapters[chapter].title
                : '',
            translate: false,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        ),
        if (minutes != null) ...[
          const SizedBox(width: 12),
          Text('剩 $minutes 分钟', style: style),
        ],
        if (pageNumber != null) ...[
          const SizedBox(width: 12),
          Text(pageNumber, translate: false, style: style),
        ],
      ],
    );
  }

  /// Minutes to the end of this chapter at the measured pace, or null with no
  /// pace yet. By pages, the pages left stand in for the text left.
  int? _minutesLeft((int, int) page) {
    final cpm = _cpm;
    final paras = widget.reader.paragraphs;
    if (cpm == null || cpm <= 0 || paras.isEmpty) return null;
    var chars = 0;
    if (_isPaged) {
      final total = paras.fold<int>(0, (n, p) => n + p.text.length);
      final (current, count) = page;
      if (count <= 0) return null;
      chars = total * (count - current + 1) ~/ count;
    } else {
      final from = _scrollTop.value.clamp(0, paras.length - 1);
      for (var i = from; i < paras.length; i++) {
        chars += paras[i].text.length;
      }
    }
    final minutes = (chars / cpm).ceil();
    return minutes < 1 ? 1 : minutes;
  }

  /// Scroll by 90% of a viewport — the 10% overlap keeps one line of context,
  /// which is what lets the eye pick up where it left off. Expressed as an
  /// alignment shift on the top visible item, so it works whatever the
  /// paragraph heights are.
  void _page(int dir) {
    if (_isPaged) {
      _pagedKey.currentState?.turn(dir);
      return;
    }
    final visible = _positions.itemPositions.value;
    if (visible.isEmpty || !_itemScroll.isAttached) return;
    final top = visible
        .where((p) => p.itemTrailingEdge > 0)
        .reduce((a, b) => a.itemLeadingEdge < b.itemLeadingEdge ? a : b);
    _itemScroll.scrollTo(
      index: top.index,
      alignment: top.itemLeadingEdge - dir * 0.9,
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _back() async {
    final scaffold = _scaffoldKey.currentState;
    if (scaffold?.isDrawerOpen == true) {
      scaffold!.closeDrawer();
      return;
    }
    if (scaffold?.isEndDrawerOpen == true) {
      scaffold!.closeEndDrawer();
      return;
    }
    if (_annotationMode) {
      _exitAnnotationMode();
      return;
    }
    await _close();
  }

  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    final bookBeforeClose = _currentBook;
    await _tts.stop();
    await widget.reader.closeCurrent();
    final book = bookBeforeClose == null
        ? null
        : widget.reader.shelf.cast<ShelfItem?>().firstWhere(
            (item) => item?.id == bookBeforeClose.id,
            orElse: () => bookBeforeClose,
          );
    widget.onBack(book);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.pageDown) {
      _page(1);
    } else if (key == LogicalKeyboardKey.pageUp) {
      _page(-1);
    } else if (key == LogicalKeyboardKey.arrowRight) {
      // Arrows follow the mode: pages when reading by pages, chapters when
      // scrolling (where space already pages).
      _isPaged ? _page(1) : unawaited(_nextChapter());
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      _isPaged ? _page(-1) : _navChapter(widget.reader.prev);
    } else if (key == LogicalKeyboardKey.escape && e is KeyDownEvent) {
      _annotationMode ? _exitAnnotationMode() : _back();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget _readerIconButton({
    required String tooltip,
    IconData? icon,
    Widget? glyph,
    required Color color,
    required VoidCallback onPressed,
    required bool compact,
  }) => IconButton(
    tooltip: tooltip,
    icon: glyph ?? Icon(icon),
    color: color,
    padding: EdgeInsets.zero,
    constraints: BoxConstraints.tightFor(width: compact ? 40 : 48, height: 48),
    visualDensity: VisualDensity.compact,
    onPressed: onPressed,
  );

  Widget _ttsMenu(ReadingTheme t, {required bool compact}) => ListenableBuilder(
    listenable: Listenable.merge([_tts, TtsPrepare.instance]),
    builder: (context, _) => AppPlatformSupport.speaksByChapter
        ? _readerIconButton(
            tooltip: context.tr('听书'),
            icon: Icons.headset_mic_outlined,
            color: _tts.playing ? t.text : t.muted,
            onPressed: _openTtsPanel,
            compact: compact,
          )
        : _ttsPopup(t, compact: compact),
  );

  Widget _ttsPopup(ReadingTheme t, {required bool compact}) => SizedBox(
    width: compact ? 40 : 48,
    child: PopupMenuButton<String>(
      tooltip: context.tr('听书'),
      padding: EdgeInsets.zero,
      icon: Icon(
        _tts.playing
            ? Icons.headset_off_outlined
            : Icons.headset_mic_outlined,
        color: _tts.playing ? t.text : t.muted,
      ),
      onSelected: (value) => switch (value) {
        'play' => _toggleTts(),
        'prepare' => _prepareTts(),
        _ => _openTtsSettings(),
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'play',
          child: Text(_tts.playing ? '暂停朗读' : '边听边合成'),
        ),
        if (_canPrepare)
          PopupMenuItem(value: 'prepare', child: Text(_prepareLabel)),
        const PopupMenuDivider(),
        const PopupMenuItem(value: 'settings', child: Text('听书设置…')),
      ],
    ),
  );

  Widget _narrowReaderMenu(ReadingTheme t) => ListenableBuilder(
    listenable: Listenable.merge([_tts, TtsPrepare.instance]),
    builder: (context, _) => SizedBox(
      width: 40,
      child: PopupMenuButton<String>(
        tooltip: context.tr('更多'),
        padding: EdgeInsets.zero,
        icon: Icon(Icons.more_horiz, color: t.muted),
        onSelected: (value) {
          switch (value) {
            case 'dictionary':
              _startSelecting();
              return;
            case 'tts':
              AppPlatformSupport.speaksByChapter
                  ? _openTtsPanel()
                  : _toggleTts();
              return;
            case 'ttsPrepare':
              _prepareTts();
              return;
            case 'ttsSettings':
              _openTtsSettings();
              return;
          }
        },
        itemBuilder: (_) => [
          const PopupMenuItem(
            value: 'dictionary',
            child: ListTile(
              leading: Icon(Icons.highlight_alt),
              title: Text('选词'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
          if (AppPlatformSupport.hasReadAloud) ...[
            PopupMenuItem(
              value: 'tts',
              child: ListTile(
                leading: Icon(
                  _tts.playing
                      ? Icons.headset_off_outlined
                      : Icons.headset_mic_outlined,
                ),
                title: Text(
                  AppPlatformSupport.speaksByChapter
                      ? '听书'
                      : _tts.playing
                      ? '暂停朗读'
                      : '边听边合成',
                ),
                contentPadding: EdgeInsets.zero,
              ),
            ),
            if (_canPrepare && !AppPlatformSupport.speaksByChapter)
              PopupMenuItem(
                value: 'ttsPrepare',
                child: ListTile(
                  leading: const Icon(Icons.download_for_offline_outlined),
                  title: Text(_prepareLabel),
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            if (!AppPlatformSupport.speaksByChapter)
              const PopupMenuItem(
                value: 'ttsSettings',
                child: ListTile(
                  leading: Icon(Icons.tune),
                  title: Text('听书设置'),
                  contentPadding: EdgeInsets.zero,
                ),
              ),
          ],
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    return ListenableBuilder(
      listenable: widget.reader,
      builder: (context, _) {
        final info = widget.reader.info;
        if (info == null) return const SizedBox.shrink();
        final width = MediaQuery.sizeOf(context).width;
        final compact =
            AppPlatformSupport.layoutForWidth(width) == AppLayoutClass.compact;
        final narrow = width < 380;
        final showControls = !compact || _chromeVisible || _annotationMode;
        // With the bars away, a quiet line under the text says where you are.
        final footer = compact && !showControls;
        // A tap in the middle shows the bars over the text, paged or
        // scrolling: making room for them would move every line on screen.
        final barsOverText = compact;
        final systemInsets = MediaQuery.paddingOf(context);
        final margins = EdgeInsets.fromLTRB(
          compact ? 20 : 28,
          compact ? 12 : 20,
          compact ? 20 : 28,
          compact ? 28 : 40,
        );
        // Pages on a phone are paper to the screen's edges, under the status
        // bar and the home bar, so a turning page lifts all of it.
        final onPaper = barsOverText && _isPaged
            ? systemInsets
            : EdgeInsets.zero;
        final readerPadding = margins + onPaper;
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop) _back();
          },
          child: Focus(
            autofocus: true,
            onKeyEvent: _onKey,
            child: Scaffold(
              key: _scaffoldKey,
              // The edges belong to turning pages: 目录 and 阅读助手 open
              // only from their buttons, never from a swipe off the edge.
              drawerEnableOpenDragGesture: false,
              endDrawerEnableOpenDragGesture: false,
              // A keyboard over the page (目录's search, 搜索 over the
              // reader) leaves the text the size it was: shrunk to fit above
              // it, the pages were cut again for half a screen and stayed so.
              resizeToAvoidBottomInset: false,
              extendBodyBehindAppBar: barsOverText,
              extendBody: barsOverText,
              floatingActionButton: compact
                  ? _thumbButtons(t, visible: showControls && !_annotationMode)
                  : null,
              floatingActionButtonLocation:
                  FloatingActionButtonLocation.startFloat,
              appBar: showControls
                  ? AppBar(
                      backgroundColor: t.topBar,
                      surfaceTintColor: Colors.transparent,
                      elevation: 0,
                      titleSpacing: compact ? 0 : null,
                      leading: IconButton(
                        icon: const Icon(Icons.arrow_back),
                        onPressed: _back,
                      ),
                      title: Text(
                        info.chapters[widget.reader.chapterIndex].title,
                        translate: false,
                        style: TextStyle(
                          color: t.text,
                          fontSize: compact ? 13.5 : 15,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      iconTheme: IconThemeData(color: t.muted),
                      actions: [
                        if (narrow)
                          _narrowReaderMenu(t)
                        else ...[
                          _readerIconButton(
                            tooltip: context.tr('选词'),
                            icon: Icons.highlight_alt,
                            color: t.muted,
                            onPressed: _startSelecting,
                            compact: compact,
                          ),
                          if (AppPlatformSupport.hasReadAloud)
                            _ttsMenu(t, compact: compact),
                        ],
                        if (!compact)
                          Builder(
                            builder: (ctx) => _readerIconButton(
                              tooltip: context.tr('目录'),
                              icon: Icons.list,
                              color: t.muted,
                              onPressed: () => Scaffold.of(ctx).openDrawer(),
                              compact: compact,
                            ),
                          ),
                        Builder(
                          builder: (ctx) => _readerIconButton(
                            tooltip: context.tr('阅读助手'),
                            icon: Icons.auto_awesome_outlined,
                            color: t.muted,
                            onPressed: () => Scaffold.of(ctx).openEndDrawer(),
                            compact: compact,
                          ),
                        ),
                      ],
                    )
                  : null,
              drawer: TocDrawer(
                reader: widget.reader,
                settings: widget.settings,
                onPlate: _showPlate,
              ),
              endDrawer: ReadingAssistantDrawer(
                reader: widget.reader,
                settings: widget.settings,
                onSearch: () => _openPage(
                  SearchPage(reader: widget.reader, settings: widget.settings),
                ),
                onBookDetail: _openBookDetail,
                onAppearance: _openAppearance,
                onAiRuntime: () => _openPage(
                  AiRuntimePage(
                    settings: widget.settings,
                    reader: widget.reader,
                  ),
                ),
                onEasterEggs: () => _openPage(
                  EasterEggsPage(settings: widget.settings),
                ),
                onGestureTurn: GestureTurn.available ? _openGestureTurn : null,
              ),
              body: Stack(
                children: [
                  _textArea(
                    barsOverText: barsOverText,
                    showControls: showControls,
                    systemInsets: systemInsets - onPaper,
                    child: Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: widget.settings.pageWidth,
                        ),
                        child: _isPaged
                            // The footer sits in the page's bottom margin, so
                            // showing it moves no line.
                            ? Stack(
                                children: [
                                  PagedReader(
                                    key: _pagedKey,
                                    reader: widget.reader,
                                    settings: widget.settings,
                                    padding: readerPadding,
                                    pageInfo: _pageInfo,
                                    annotationMode: _annotationMode,
                                    onAnnotationSelection: _setAnnotationDraft,
                                    compactTapZones: compact,
                                    onToggleControls: _toggleChrome,
                                    onForwardOffEnd: _openFinishReport,
                                    plateBefore: _plateBefore,
                                    plateAfter: _plateAfter,
                                    tts: _tts,
                                    footer: footer
                                        ? (chapter, page, pages) => Padding(
                                            padding: EdgeInsets.fromLTRB(
                                              readerPadding.left,
                                              0,
                                              readerPadding.right,
                                              6 + onPaper.bottom,
                                            ),
                                            child: _pageFooter(
                                              info,
                                              t,
                                              chapter,
                                              page,
                                              pages,
                                            ),
                                          )
                                        : null,
                                  ),
                                ],
                              )
                            // The list is rebuilt per chapter and opens directly on the
                            // restored paragraph: scrolling to it after building would be
                            // a visible jump.
                            : GestureDetector(
                                behavior: HitTestBehavior.translucent,
                                onTap: compact && !_annotationMode
                                    ? _toggleChrome
                                    : null,
                                child: Column(
                                  children: [
                                    Expanded(
                                      child: _scrollList(
                                        readerPadding,
                                        t,
                                        compact: compact,
                                      ),
                                    ),
                                    if (footer)
                                      Padding(
                                        padding: EdgeInsets.fromLTRB(
                                          readerPadding.left,
                                          4,
                                          readerPadding.right,
                                          6,
                                        ),
                                        child: _footer(info, t),
                                      ),
                                  ],
                                ),
                              ),
                      ),
                    ),
                  ),
                  EasterEggBannerOverlay(theme: t),
                  if (_tooClose && widget.settings.eyeDistanceReminder)
                    Positioned(
                      top: math.max(12.0, systemInsets.top + 8.0),
                      left: 20,
                      right: 20,
                      child: Center(
                        child: Material(
                          color: t.raisedSurface.withValues(alpha: 0.94),
                          elevation: 3,
                          shadowColor: Colors.black.withValues(alpha: 0.16),
                          shape: RoundedRectangleBorder(
                            side: BorderSide(
                              color: const Color(0xFFD08A3E)
                                  .withValues(alpha: 0.55),
                            ),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.visibility_outlined,
                                  size: 16,
                                  color: Color(0xFFD08A3E),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    '离屏幕偏近（约 $_tooCloseCm cm），建议保持 ${widget.settings.eyeDistanceCm} cm 以上',
                                    style: TextStyle(
                                      color: t.text,
                                      fontSize: 12,
                                      height: 1.3,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                IconButton(
                                  onPressed: () {
                                    _distanceSnoozeUntil = DateTime.now()
                                        .add(const Duration(minutes: 2));
                                    _closeSince = null;
                                    setState(() => _tooClose = false);
                                  },
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints(
                                    minWidth: 28,
                                    minHeight: 28,
                                  ),
                                  padding: EdgeInsets.zero,
                                  icon: Icon(
                                    Icons.close,
                                    size: 15,
                                    color: t.muted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (GestureTurn.available &&
                      widget.settings.gestureTurn &&
                      !showControls)
                    Positioned(
                      left: 16,
                      right: 16,
                      bottom: math.max(14.0, systemInsets.bottom - 18.0),
                      child: IgnorePointer(
                        child: ValueListenableBuilder<GazeStatus>(
                          valueListenable: GestureTurn.instance.gaze,
                          builder: (context, g, _) {
                            final accent =
                                Theme.of(context).colorScheme.primary;
                            final bool charging =
                                g.tracking && g.progress > 0.04;
                            final Color dotColor;
                            final String label;
                            if (!g.face || !g.tracking) {
                              dotColor = const Color(0xFFD08A3E);
                              label = '未对准或环境过暗';
                            } else if (charging) {
                              dotColor = accent;
                              label = '即将翻页';
                            } else {
                              dotColor = const Color(0xFF4CAF75);
                              label = '视线追踪中';
                            }
                            return Align(
                              alignment: widget.settings.gestureGazeCorner
                                  ? Alignment.bottomRight
                                  : Alignment.bottomCenter,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 5.5,
                                    height: 5.5,
                                    decoration: BoxDecoration(
                                      color: dotColor.withValues(alpha: 0.88),
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    label,
                                    style: TextStyle(
                                      color: charging
                                          ? accent.withValues(alpha: 0.9)
                                          : t.muted.withValues(alpha: 0.72),
                                      fontSize: 10,
                                      height: 1.1,
                                    ),
                                  ),
                                  if (charging) ...[
                                    const SizedBox(width: 7),
                                    SizedBox(
                                      width: 52,
                                      height: 3,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(2),
                                        child: LinearProgressIndicator(
                                          value: g.progress.clamp(0.0, 1.0),
                                          backgroundColor:
                                              t.muted.withValues(alpha: 0.16),
                                          valueColor: AlwaysStoppedAnimation(
                                            accent.withValues(alpha: 0.85),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                ],
              ),
              bottomNavigationBar: showControls
                  ? SafeArea(
                      top: false,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ListenableBuilder(
                            listenable: TtsPrepare.instance,
                            builder: (context, _) => _prepareLine(t),
                          ),
                          ListenableBuilder(
                            listenable: _tts,
                            builder: (context, _) => _tts.hasQueue
                                ? _ttsBar(t)
                                : const SizedBox.shrink(),
                          ),
                          _annotationMode
                              ? _annotationBar(t)
                              : _bottomBar(info, t),
                        ],
                      ),
                    )
                  : null,
            ),
          ),
        );
      },
    );
  }

  /// The text keeps the same box whether the bars are up or not when they lie
  /// over it; otherwise it gives them room.
  Widget _textArea({
    required bool barsOverText,
    required bool showControls,
    required EdgeInsets systemInsets,
    required Widget child,
  }) => barsOverText
      ? Padding(padding: systemInsets, child: child)
      : SafeArea(top: !showControls, bottom: !showControls, child: child);

  Widget _annotationBar(ReadingTheme t) {
    final selected = _annotationDraft != null;
    return Material(
      color: t.background,
      child: SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: t.muted.withValues(alpha: 0.16)),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_found.isNotEmpty)
                Container(
                  constraints: const BoxConstraints(maxHeight: 220),
                  padding: const EdgeInsets.fromLTRB(4, 4, 4, 6),
                  child: SingleChildScrollView(
                    child: DictionaryEntries(entries: _found, theme: t),
                  ),
                )
              else if (selected && !Dictionary.instance.installed.value)
                TextButton(
                  onPressed: _openDictionary,
                  child: const Text('下载字典'),
                ),
              Row(
                children: [
                  IconButton(
                    tooltip: context.tr('标注'),
                    icon: const Icon(Icons.comment_outlined),
                    color: widget.reader.annotations.isEmpty
                        ? t.muted
                        : t.text,
                    visualDensity: VisualDensity.compact,
                    onPressed: _openAnnotations,
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: _exitAnnotationMode,
                    child: const Text('退出'),
                  ),
                  TextButton(
                    onPressed: selected ? _markAsAd : null,
                    child: const Text('标为广告'),
                  ),
                  const SizedBox(width: 4),
                  FilledButton.tonal(
                    onPressed: selected ? _saveAnnotationDraft : null,
                    child: const Text('添加标注'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 提前合成 started here shows its progress here: the app-wide task bar
  /// stays off the reader's page.
  Widget _prepareLine(ReadingTheme t) {
    final a = TtsPrepare.instance.activity;
    if (a == null) return const SizedBox.shrink();
    return Container(
      decoration: BoxDecoration(
        color: t.background,
        border: Border(top: BorderSide(color: t.muted.withValues(alpha: 0.15))),
      ),
      child: TaskLine(
        theme: t,
        text: describeActivity(a),
        activity: a,
        onTap: _openTtsSettings,
      ),
    );
  }

  /// The read-aloud strip: it stays up while a chapter is queued, not just while
  /// sound is coming out, so pause leaves the position and the progress bar
  /// where they were. Play/pause, a sentence-level progress bar whose secondary
  /// track shows how far synthesis has run ahead of the voice, a speed cycle,
  /// and a stop that dismisses it.
  Widget _ttsBar(ReadingTheme t) {
    const speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
    final total = _tts.total;
    final pos = _tts.position.clamp(0, total > 0 ? total - 1 : 0);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: t.background,
        border: Border(top: BorderSide(color: t.muted.withValues(alpha: 0.15))),
      ),
      child: Row(
        children: [
          // While waiting on synthesis the button becomes the star in place:
          // the silence is explained without the strip changing shape.
          _tts.buffering
              ? SizedBox(
                  width: 48,
                  height: 48,
                  child: Center(child: Bloom(color: t.muted, size: 18)),
                )
              : IconButton(
                  tooltip: context.tr(_tts.playing ? '暂停' : '继续'),
                  icon: Icon(_tts.playing ? Icons.pause : Icons.play_arrow),
                  color: t.text,
                  onPressed: _tts.toggle,
                ),
          Expanded(
            child: _tts.buffering && !_tts.heard
                ? Text(
                    '启动中…',
                    style: TextStyle(color: t.muted, fontSize: 13),
                  )
                : total > 1
                ? SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 12,
                      ),
                      activeTrackColor: t.text.withValues(alpha: 0.7),
                      inactiveTrackColor: t.muted.withValues(alpha: 0.25),
                      // How far synthesis has run ahead of the voice.
                      secondaryActiveTrackColor: t.muted.withValues(
                        alpha: 0.55,
                      ),
                      thumbColor: t.text,
                    ),
                    child: Slider(
                      value: pos.toDouble(),
                      min: 0,
                      max: (total - 1).toDouble(),
                      secondaryTrackValue: (_tts.bufferedFraction * (total - 1))
                          .toDouble(),
                      onChanged: (v) => _tts.seekTo(v.round()),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          Text(
            '${pos + 1} / $total',
            style: TextStyle(color: t.muted, fontSize: 12),
          ),
          TextButton(
            onPressed: () {
              final i = speeds.indexOf(widget.settings.ttsSpeed);
              widget.settings.setTtsSpeed(speeds[(i + 1) % speeds.length]);
              _tts.onSpeedChanged();
            },
            child: Text(
              '${_tts.speed}×',
              style: TextStyle(color: t.muted, fontSize: 13),
            ),
          ),
          IconButton(
            tooltip: context.tr('听书设置'),
            icon: const Icon(Icons.tune, size: 20),
            color: t.muted,
            onPressed: _openTtsSettings,
          ),
          IconButton(
            tooltip: context.tr('停止朗读'),
            icon: const Icon(Icons.close),
            color: t.muted,
            onPressed: _tts.stop,
          ),
        ],
      ),
    );
  }

  void _hidePace() {
    widget.settings.setPaceStrip(false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Text('已隐藏全书节奏'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: () => widget.settings.setPaceStrip(true),
          ),
        ),
      );
  }

  /// The full 节奏 chart from the strip, marked at this chapter; picking a
  /// chapter there comes back here and goes to it.
  void _openPace(BookInfo info) {
    _openPage(
      PacePage(
        info: info,
        settings: widget.settings,
        current: widget.reader.chapterIndex,
        onOpenChapter: (chapter) {
          Navigator.pop(context);
          _navChapter(() => widget.reader.goToChapter(chapter));
        },
      ),
    );
  }

  Widget _bottomBar(BookInfo info, ReadingTheme t) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      color: t.background,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Its own listener: the switch lives in the 阅读外观 sheet, which is
          // open on top of this page while it is flipped.
          ListenableBuilder(
            listenable: widget.settings,
            builder: (context, _) => widget.settings.paceStrip
                ? PaceStrip(
                    info: info,
                    chapter: widget.reader.chapterIndex,
                    theme: t,
                    onTap: () => _openPace(info),
                    onHide: _hidePace,
                  )
                : const SizedBox.shrink(),
          ),
          _chapterRow(info, t),
        ],
      ),
    );
  }

  Widget _chapterRow(BookInfo info, ReadingTheme t) {
    final r = widget.reader;
    final i = r.chapterIndex;
    final n = info.chapters.length;
    return Row(
      children: [
        IconButton(
          tooltip: context.tr('上一章'),
          icon: const Icon(Icons.chevron_left),
          color: t.muted,
          onPressed: i > 0 ? () => _navChapter(r.prev) : null,
        ),
        Expanded(
          // Paged mode counts where you are in the chapter; chapter position
          // already lives in the title and the TOC.
          child: _isPaged
              ? ValueListenableBuilder(
                  valueListenable: _pageInfo,
                  builder: (context, (int, int) p, _) => Text(
                    '本章 ${p.$1} / ${p.$2} 页',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: t.muted, fontSize: 12),
                  ),
                )
              : Text(
                  '${i + 1} / $n   ·   ${info.encoding}'
                  '${info.interstitialCount > 0 ? '   ·   插页 ${info.interstitialCount}' : ''}',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: t.muted, fontSize: 12),
                ),
        ),
        _Clock(theme: t),
        IconButton(
          tooltip: i < n - 1
              ? '下一章'
              : r.isChapterCompleted(i)
              ? '查看完本阅读报告'
              : '本书末章 · 完本报告',
          icon: Icon(
            i < n - 1
                ? Icons.chevron_right
                : r.isChapterCompleted(i)
                ? Icons.check_circle
                : Icons.check_circle_outline,
          ),
          color: t.muted,
          onPressed: i < n - 1 ? _nextChapter : _openFinishReport,
        ),
      ],
    );
  }
}

/// Time in the reader's eye line, because fullscreen reading hides the system
/// clock — on the phone builds it hides the status bar's battery too, so the
/// Android version must extend this with a battery indicator (battery_plus).
class _Clock extends StatefulWidget {
  final ReadingTheme theme;

  const _Clock({required this.theme});

  @override
  State<_Clock> createState() => _ClockState();
}

class _ClockState extends State<_Clock> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Text(
        '$hh:$mm',
        style: TextStyle(color: widget.theme.muted, fontSize: 12),
      ),
    );
  }
}

class ParagraphView extends StatefulWidget {
  final Paragraph para;
  final ReadingSettings settings;
  final ReadingTheme theme;

  /// This paragraph contains the sentence read-aloud is voicing.
  final bool active;

  /// Start offset of that sentence within [para]`.text`, or -1. Body text is
  /// laid out as one span per sentence, so the highlight lands on the sentence
  /// being spoken rather than the whole paragraph.
  final int activeStart;

  /// Tapping a sentence jumps read-aloud to it.
  final void Function(int segStart)? onTapSentence;

  /// Or holding it ([holdToListen]), where a tap does something else.
  final void Function(int segStart)? onHoldSentence;
  final List<BookAnnotation> annotations;
  final ValueChanged<List<BookAnnotation>>? onShowAnnotations;
  final bool annotationMode;
  final int annotationChapter;
  final ValueChanged<AnnotationDraft?>? onAnnotationSelection;

  const ParagraphView({
    super.key,
    required this.para,
    required this.settings,
    required this.theme,
    this.active = false,
    this.activeStart = -1,
    this.onTapSentence,
    this.onHoldSentence,
    this.annotations = const [],
    this.onShowAnnotations,
    this.annotationMode = false,
    this.annotationChapter = 0,
    this.onAnnotationSelection,
  });

  @override
  State<ParagraphView> createState() => _ParagraphViewState();
}

class _ParagraphViewState extends State<ParagraphView> {
  /// One recognizer per sentence span. Recognizers are not garbage-collected by
  /// the framework, so they are rebuilt and disposed with the spans.
  final List<GestureRecognizer> _taps = [];

  @override
  void dispose() {
    _disposeTaps();
    super.dispose();
  }

  void _disposeTaps() {
    for (final r in _taps) {
      r.dispose();
    }
    _taps.clear();
  }

  Paragraph get para => widget.para;
  ReadingSettings get settings => widget.settings;
  ReadingTheme get theme => widget.theme;
  bool get active => widget.active;

  @override
  Widget build(BuildContext context) {
    final content = _content();
    final child = content;
    // Body paragraphs carry the highlight on the spoken sentence itself; the
    // rest (title, notes) have no sentence spans, so they highlight whole.
    if (!active || para.kind == ParaKind.body) return child;
    return Container(
      decoration: BoxDecoration(
        color: theme.text.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(6),
        border: Border(
          left: BorderSide(color: theme.text.withValues(alpha: 0.5), width: 3),
        ),
      ),
      child: child,
    );
  }

  /// Split the body into one span per sentence: the spoken one gets a soft
  /// background, and every one of them is tappable to seek there. The ranges
  /// come from the same splitter the player queues from, so a tap maps to
  /// exactly one utterance.
  List<InlineSpan> _sentenceSpans() {
    _disposeTaps();
    final text = para.text;
    final spans = <InlineSpan>[];
    if (settings.firstLineIndent) {
      spans.add(const TextSpan(text: indentGlyphs, style: indentStyle));
    }
    for (final seg in sentenceSegments(text)) {
      final GestureRecognizer? tap = widget.onTapSentence != null
          ? (TapGestureRecognizer()
              ..onTap = () => widget.onTapSentence?.call(seg.start))
          : widget.onHoldSentence != null
          ? (LongPressGestureRecognizer(duration: holdToListen)
              ..onLongPress = () {
                HapticFeedback.mediumImpact();
                widget.onHoldSentence?.call(seg.start);
              })
          : null;
      if (tap != null) _taps.add(tap);
      spans.add(
        TextSpan(
          text: text.substring(seg.start, seg.end),
          recognizer: tap,
          style: active && seg.start == widget.activeStart
              ? TextStyle(
                  backgroundColor: theme.text.withValues(alpha: 0.13),
                  color: theme.text,
                )
              : null,
        ),
      );
    }
    return spans;
  }

  Widget _content() {
    switch (para.kind) {
      case ParaKind.title:
        return Padding(
          padding: const EdgeInsets.only(bottom: 24, top: 8),
          child: Text(
            para.text,
            translate: false,
            style: TextStyle(
              color: theme.text,
              fontFamily: settings.resolvedReadingFont,
              fontSize: settings.fontSize + 4,
              fontWeight: FontWeight.w600,
              height: 1.5,
            ),
          ),
        );

      case ParaKind.volume:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 28),
          child: Center(
            child: Text(
              para.text,
              translate: false,
              style: TextStyle(
                color: theme.muted,
                fontFamily: settings.resolvedReadingFont,
                fontSize: settings.fontSize + 1,
                letterSpacing: 3,
              ),
            ),
          ),
        );

      // Author notes and site ads sit flush against the margin exactly like a
      // chapter title, so shape alone cannot tell them apart. They are shown —
      // readers followed these books for years and the notes are part of what
      // they read — but set apart, so they never read as story.
      case ParaKind.interstitial:
        return Container(
          margin: EdgeInsets.only(bottom: settings.paragraphSpacing),
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                color: theme.muted.withValues(alpha: 0.4),
                width: 2,
              ),
            ),
          ),
          child: Text(
            para.text,
            translate: false,
            textAlign: TextAlign.justify,
            style: TextStyle(
              color: theme.muted,
              fontFamily: settings.resolvedReadingFont,
              fontSize: settings.fontSize - 2,
              fontStyle: FontStyle.italic,
              height: settings.lineHeight,
            ),
          ),
        );

      case ParaKind.body:
        final textStyle = TextStyle(
          color: theme.text,
          fontFamily: settings.resolvedReadingFont,
          fontSize: settings.fontSize,
          height: settings.lineHeight,
        );
        final text = widget.annotationMode
            ? SelectableText(
                '${settings.firstLineIndent ? '　　' : ''}${para.text}',
                style: textStyle,
                onSelectionChanged: (selection, _) {
                  final indent = settings.firstLineIndent ? 2 : 0;
                  final start = (selection.start - indent).clamp(
                    0,
                    para.text.length,
                  );
                  final end = (selection.end - indent).clamp(
                    0,
                    para.text.length,
                  );
                  if (selection.isCollapsed || end <= start) {
                    widget.onAnnotationSelection?.call(null);
                    return;
                  }
                  widget.onAnnotationSelection?.call(
                    AnnotationDraft(
                      chapter: widget.annotationChapter,
                      paragraph: para,
                      start: start,
                      end: end,
                    ),
                  );
                },
              )
            : Text.rich(
                TextSpan(children: _sentenceSpans()),
                style: textStyle,
                textAlign: TextAlign.justify,
                semanticsLabel: para.text,
              );
        return Padding(
          padding: EdgeInsets.only(bottom: settings.paragraphSpacing),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              text,
              if (widget.annotations.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () =>
                        widget.onShowAnnotations?.call(widget.annotations),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 1),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.chat_bubble_outline,
                            size: 9,
                            color: theme.muted,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            '${widget.annotations.length}',
                            style: TextStyle(color: theme.muted, fontSize: 9),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
    }
  }
}

/// 阅读外观: a panel low on the screen, with the page above it in full view so
/// each change shows on the text as it is made. What is changed most comes
/// first; spacing and the rest are one tap further in.
class SettingsSheet extends StatefulWidget {
  final ReadingSettings settings;

  const SettingsSheet({super.key, required this.settings});

  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  bool _more = false;

  ReadingSettings get settings => widget.settings;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) {
        final t = settings.theme;
        // Painted here rather than by the sheet, so a new background shows on
        // the panel too the moment it is picked.
        return Material(
          color: t.raisedSurface,
          elevation: 8,
          shadowColor: Colors.black45,
          surfaceTintColor: Colors.transparent,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          child: SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
              child: _more ? _spacing(context, t) : _main(t),
            ),
          ),
        );
      },
    );
  }

  Widget _main(ReadingTheme t) {
    final size = settings.fontSize.round();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _Stepper(
              theme: t,
              value: '$size',
              less: const Text('A-', translate: false),
              more: const Text('A+', translate: false),
              onLess: size > 12 ? () => settings.setFontSize(size - 1.0) : null,
              onMore: size < 48 ? () => settings.setFontSize(size + 1.0) : null,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  style: TextButton.styleFrom(foregroundColor: t.text),
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => FontPage(settings: settings),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          FontManager.instance.displayNameForFamily(
                            settings.fontFamily,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14),
                        ),
                      ),
                      Icon(Icons.chevron_right, size: 18, color: t.muted),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        ThemeSwatches(settings: settings),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final (mode, label) in [
                    (PageMode.scroll, '上下滚动'),
                    (PageMode.paged, '左右翻页'),
                    (PageMode.curl, '仿真翻页'),
                  ])
                    ChoiceChip(
                      label: Text(label, style: const TextStyle(fontSize: 13)),
                      selected: settings.pageMode == mode,
                      onSelected: (_) => settings.setPageMode(mode),
                    ),
                ],
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: t.muted),
              onPressed: () => setState(() => _more = true),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('更多', style: TextStyle(fontSize: 13)),
                  Icon(Icons.chevron_right, size: 18, color: t.muted),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _spacing(BuildContext context, ReadingTheme t) {
    final line = (settings.lineHeight * 10).round();
    final gap = settings.paragraphSpacing.round();
    // A phone's screen is narrower than the narrowest page, so the page's
    // width only means something on a wider one.
    final wide = MediaQuery.sizeOf(context).width > 520;
    final label = TextStyle(color: t.muted, fontSize: 13);
    Widget row(String name, Widget control) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Expanded(child: Text(name, style: label)),
          control,
        ],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        IconButton(
          tooltip: context.tr('返回'),
          icon: const Icon(Icons.arrow_back),
          color: t.muted,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          onPressed: () => setState(() => _more = false),
        ),
        row(
          '行距',
          _Stepper(
            theme: t,
            value: (line / 10).toStringAsFixed(1),
            less: const Icon(Icons.remove, size: 18),
            more: const Icon(Icons.add, size: 18),
            onLess: line > 12
                ? () => settings.setLineHeight((line - 1) / 10)
                : null,
            onMore: line < 26
                ? () => settings.setLineHeight((line + 1) / 10)
                : null,
          ),
        ),
        row(
          '段距',
          _Stepper(
            theme: t,
            value: '$gap',
            less: const Icon(Icons.remove, size: 18),
            more: const Icon(Icons.add, size: 18),
            onLess: gap > 0
                ? () => settings.setParagraphSpacing(gap - 2.0)
                : null,
            onMore: gap < 32
                ? () => settings.setParagraphSpacing(gap + 2.0)
                : null,
          ),
        ),
        if (wide) ...[
          const SizedBox(height: 6),
          Text('页宽 ${settings.pageWidth.toInt()}', style: label),
          Slider(
            value: settings.pageWidth,
            min: 520,
            max: 1080,
            divisions: 14,
            onChanged: settings.setPageWidth,
          ),
        ],
        if (AppPlatformSupport.isDesktop &&
            settings.pageMode == PageMode.scroll) ...[
          Text(
            '滚轮幅度 ${(settings.wheelScale * 100).round()}%',
            style: label,
          ),
          Slider(
            value: settings.wheelScale,
            min: 0.2,
            max: 1.0,
            divisions: 8,
            onChanged: settings.setWheelScale,
          ),
        ],
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text('首行缩进', style: label),
          value: settings.firstLineIndent,
          onChanged: settings.setFirstLineIndent,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text('底栏显示全书节奏', style: label),
          value: settings.paceStrip,
          onChanged: settings.setPaceStrip,
        ),
      ],
    );
  }
}

/// [less] value [more]: one step a tap, exact where a slider leaves the thumb
/// hunting for the setting.
class _Stepper extends StatelessWidget {
  final ReadingTheme theme;
  final String value;
  final Widget less;
  final Widget more;
  final VoidCallback? onLess;
  final VoidCallback? onMore;

  const _Stepper({
    required this.theme,
    required this.value,
    required this.less,
    required this.more,
    required this.onLess,
    required this.onMore,
  });

  @override
  Widget build(BuildContext context) {
    final style = OutlinedButton.styleFrom(
      minimumSize: const Size(52, 36),
      padding: EdgeInsets.zero,
      foregroundColor: theme.text,
      side: BorderSide(color: theme.muted.withValues(alpha: 0.35)),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        OutlinedButton(style: style, onPressed: onLess, child: less),
        SizedBox(
          width: 48,
          child: Text(
            value,
            translate: false,
            textAlign: TextAlign.center,
            style: TextStyle(color: theme.text, fontSize: 14),
          ),
        ),
        OutlinedButton(style: style, onPressed: onMore, child: more),
      ],
    );
  }
}
