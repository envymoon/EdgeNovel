import 'package:flutter/material.dart' hide Text;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tts_remote.dart';
import 'app_localizations.dart';
import 'interface_typography.dart';
export 'interface_typography.dart';

/// A reading theme is a background *and* the text colour tuned for it. Pairing a
/// warm background with pure black text, or an OLED black with pure white, is
/// what makes most readers' "eye care" modes uncomfortable: the contrast is
/// either too low to read or high enough to bloom.
class ReadingTheme {
  final String name;
  final Color background;
  final Color text;
  final Color muted;

  const ReadingTheme(this.name, this.background, this.text, this.muted);

  bool get isDark => background.computeLuminance() < 0.4;

  /// Static tonal layers derived from the selected reading palette. Keeping
  /// them computed here means every platform gets the same hierarchy without
  /// translucent blur, animated shaders, or extra image assets.
  Color get surface => Color.alphaBlend(
    (isDark ? text : Colors.white).withValues(alpha: isDark ? 0.065 : 0.56),
    background,
  );

  Color get raisedSurface => Color.alphaBlend(
    (isDark ? text : Colors.white).withValues(alpha: isDark ? 0.105 : 0.82),
    background,
  );

  Color get topBar => Color.alphaBlend(
    text.withValues(alpha: isDark ? 0.045 : 0.025),
    background,
  );

  Color get outline => muted.withValues(alpha: isDark ? 0.24 : 0.18);
}

const readingThemes = <ReadingTheme>[
  ReadingTheme('纸白', Color(0xFFF7F7F5), Color(0xFF1C1C1E), Color(0xFF8E8E93)),
  ReadingTheme('米黄', Color(0xFFF5EFDF), Color(0xFF3B3226), Color(0xFF938A78)),
  ReadingTheme('护眼绿', Color(0xFFCCE8CF), Color(0xFF2C3A2E), Color(0xFF6B7D6E)),
  ReadingTheme('夜间', Color(0xFF1C1C1E), Color(0xFFC9C9CE), Color(0xFF6E6E73)),
  ReadingTheme('纯黑', Color(0xFF000000), Color(0xFFB0B0B5), Color(0xFF5A5A5F)),
  ReadingTheme('雾青', Color(0xFFEDF3F1), Color(0xFF243D38), Color(0xFF667C75)),
  ReadingTheme('暮紫', Color(0xFFF2EFF6), Color(0xFF393146), Color(0xFF797082)),
  ReadingTheme('深海', Color(0xFF17272D), Color(0xFFD0DFE3), Color(0xFF8FA6AF)),
  // The night switch's: dimmer and warmer than 夜间, for reading in the dark.
  ReadingTheme('夜读', Color(0xFF12110F), Color(0xFF948B7E), Color(0xFF5C564D)),
];

const interfaceAccents = <Color>[
  Color(0xFF7B6A52),
  Color(0xFF246D65),
  Color(0xFF596D99),
  Color(0xFF805C85),
  Color(0xFF996154),
];

/// Windows, iOS and Android use the new appearance.
bool get windowsAppearance =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.android;

/// The face interface and body text fall back to: 微软雅黑 on Windows, the
/// system's own 苹方 on iOS, the system's own sans-serif (思源黑体 for Chinese)
/// on Android.
String get defaultFontFamily => switch (defaultTargetPlatform) {
  TargetPlatform.iOS => 'PingFang SC',
  TargetPlatform.android => 'sans-serif',
  _ => 'Microsoft YaHei',
};

/// The shared, deliberately static visual system. It gives backgrounds, bars,
/// cards, controls and icons one rhythm while remaining as cheap to render as
/// the previous flat UI.
ThemeData buildAppTheme(ReadingSettings settings) {
  final t = settings.theme;
  final accent = windowsAppearance
      ? interfaceAccents[settings.accentIndex]
      : const Color(0xFF7B6A52);
  final brightness = t.isDark ? Brightness.dark : Brightness.light;
  final seeded = ColorScheme.fromSeed(seedColor: accent, brightness: brightness);
  final scheme = seeded.copyWith(
    surface: t.surface,
    surfaceContainerLow: t.surface,
    surfaceContainer: t.raisedSurface,
    outline: t.outline,
    // One accent. Selected chips and tonal buttons are the primary at low
    // strength, not the seed's second, muddier container hue.
    secondaryContainer: seeded.primary.withValues(alpha: t.isDark ? 0.2 : 0.14),
    onSecondaryContainer: seeded.primary,
  );
  const cardRadius = 14.0;
  const controlRadius = 12.0;

  return ThemeData(
    useMaterial3: true,
    fontFamily: windowsAppearance ? settings.resolvedInterfaceFont : null,
    fontFamilyFallback: defaultTargetPlatform == TargetPlatform.windows
        ? const ['Microsoft YaHei', 'Segoe UI', 'Segoe UI Emoji']
        : null,
    extensions: [
      if (windowsAppearance)
        InterfaceTypography(uniform: settings.uniformInterfaceWeight),
    ],
    brightness: brightness,
    scaffoldBackgroundColor: t.background,
    colorScheme: scheme,
    appBarTheme: AppBarTheme(
      backgroundColor: t.topBar,
      foregroundColor: t.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      toolbarHeight: 60,
      iconTheme: IconThemeData(color: t.muted, size: 22, weight: 400),
      actionsIconTheme: IconThemeData(color: t.muted, size: 22, weight: 400),
      titleTextStyle: TextStyle(
        color: t.text,
        fontFamily: windowsAppearance ? settings.resolvedInterfaceFont : null,
        fontSize: 17,
        fontWeight: FontWeight.w500,
      ),
    ),
    iconTheme: IconThemeData(color: t.muted, size: 22, weight: 400),
    cardTheme: CardThemeData(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(cardRadius),
        side: BorderSide(color: t.outline),
      ),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: t.muted,
      textColor: t.text,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      minVerticalPadding: 10,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(controlRadius),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: t.muted,
        iconSize: 21,
        minimumSize: const Size(40, 40),
        padding: const EdgeInsets.all(9.5),
      ),
    ),
    dividerTheme: DividerThemeData(color: t.outline, space: 1, thickness: 1),
    dialogTheme: DialogThemeData(
      backgroundColor: t.raisedSurface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(cardRadius),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: t.raisedSurface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: t.surface,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(controlRadius),
        borderSide: BorderSide(color: t.outline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(controlRadius),
        borderSide: BorderSide(color: t.outline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(controlRadius),
        borderSide: BorderSide(color: accent.withValues(alpha: 0.72)),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(controlRadius),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(controlRadius),
        ),
        side: BorderSide(color: t.outline),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
      ),
    ),
  );
}

/// Stored by index: new modes go on the end. [curl] is [paged] with the page
/// rolling over as it turns (page_curl.dart).
enum PageMode { scroll, paged, curl }

class ReadingSettings extends ChangeNotifier {
  AppLanguage language = AppLanguage.simplifiedChinese;
  static const defaultThemeIndex = 1;

  int themeIndex = defaultThemeIndex;
  String fontFamily = '';
  String interfaceFontFamily = '';
  bool uniformInterfaceWeight = true;
  bool shelfCoverMode = false;
  int accentIndex = 0;

  /// A book on the shelf opens to its detail page (扫书报告) first. Off, it
  /// opens straight into the text; the page is still in the reader's drawer.
  bool openBookToDetail = true;

  /// 视线翻页（实验，Face ID iPhone）: auto-turn to the next page when the
  /// reader's gaze reaches and holds at the bottom of the screen.
  /// `gestureGazeLine`: vertical threshold in % of screen height (45..95).
  /// `gestureGazeHold`: dwell time in ms (250..1500).
  /// `gestureGazeTop` / `gestureGazeBottom`: calibrated rawY * 1000 bounds.
  /// `gestureGazeCorner`: when true, require bottom-right zone (x >= 52%).
  bool gestureTurn = false;
  int gestureGazeLine = 76;
  int gestureGazeHold = 550;
  int gestureGazeTop = 50;
  int gestureGazeBottom = 720;
  bool gestureGazeCorner = false;

  static const int defaultGazeTop = 50;
  static const int defaultGazeBottom = 720;

  /// The light theme the night switch goes back to.
  int dayThemeIndex = defaultThemeIndex;

  String get resolvedInterfaceFont => interfaceFontFamily.isEmpty
      ? defaultFontFamily
      : interfaceFontFamily.replaceFirst('system:', '');

  // Explicit body family prevents interface font inheritance and keeps page
  // measurement identical to rendering when the interface font changes.
  String? get resolvedReadingFont => fontFamily.isNotEmpty
      ? fontFamily
      : (windowsAppearance ? defaultFontFamily : null);
  double fontSize = 19;
  double lineHeight = 1.9;
  double paragraphSpacing = 14;
  bool firstLineIndent = true;

  /// The whole-book 节奏 curve above the reader's bottom bar. On by default;
  /// on desktop that bar never hides, so a reader who finds it busy turns it off.
  bool paceStrip = true;

  /// Local reading easter eggs (master toggle; low-frequency surprise banners).
  bool easterEggs = true;

  /// Warm blue-light eye-care filter overlay and its strength (0.15..0.85).
  bool eyeCareFilter = false;
  double eyeCareStrength = 0.45;

  /// Periodic eye-rest reminder while actively reading.
  bool eyeCareReminder = false;
  int eyeCareReminderMinutes = 45;
  static const eyeCareReminderPresets = [20, 30, 45, 60];

  /// Face ID TrueDepth eye-to-screen distance eye-care reminder (iOS).
  bool eyeDistanceReminder = false;
  int eyeDistanceCm = 30;
  static const int recommendedEyeDistanceCm = 30;

  /// Minimalist offline ambient white noise while reading.
  bool ambientEnabled = false;
  String ambientScene = 'rain';
  double ambientVolume = 0.35;
  int ambientTimerMinutes = 0;
  static const ambientTimerPresets = [0, 15, 30, 60];

  ColorFilter? get eyeCareColorFilter {
    if (!eyeCareFilter) return null;
    final s = eyeCareStrength.clamp(0.15, 0.85);
    return ColorFilter.matrix(<double>[
      1.0, 0, 0, 0, 0,
      0, 1.0 - 0.14 * s, 0, 0, 0,
      0, 0, 1.0 - 0.42 * s, 0, 0,
      0, 0, 0, 1.0, 0,
    ]);
  }
  PageMode pageMode = PageMode.paged;
  double pageWidth = 720;

  /// Fraction of the platform's per-notch wheel distance the scroll mode
  /// travels. Windows' own step is about three lines at once.
  double wheelScale = 0.5;

  /// Read-aloud pace, 1.0 = the voice's natural speed. Persisted so a chosen
  /// pace survives across books and sessions.
  double ttsSpeed = 1.0;

  /// Read-aloud goes to a server the user runs elsewhere (see `tts_remote.dart`)
  /// rather than to the small engine bundled here. Off until they set an address
  /// up, and turned on for them the moment they do — nobody configures a server
  /// and then means for it not to be used.
  bool ttsRemote = false;
  String ttsServerUrl = '';
  String ttsServerKey = '';
  String ttsServerModel = '';

  /// Voice name as the *server* names it. Free text: which names are valid is
  /// the server's business, not ours.
  String ttsServerVoice = '';

  /// Speaker of the local engine, by the model's own name for it (see
  /// `localVoices`), used when [ttsRemote] is off.
  String ttsLocalVoice = 'uncle_fu';

  /// Sentences the iPhone's GPU speaks at once (听书 同时合成): more is
  /// faster and holds more memory.
  int ttsLanes = 4;
  static const ttsLaneChoices = [1, 4];

  /// People in 人物图谱 and in its analysis: the head of the ten, in their
  /// order.
  int castTop = 10;
  static const castTopChoices = [3, 5, 10];

  /// Read where there is no [ReadingSettings] to hand: the analysis in the
  /// background queue.
  static int castTopIn(SharedPreferences p) {
    final n = p.getInt('castTop');
    return castTopChoices.contains(n) ? n! : 10;
  }

  TtsServer get ttsServer => TtsServer(
    baseUrl: ttsServerUrl,
    apiKey: ttsServerKey,
    model: ttsServerModel,
  );

  SharedPreferences? _prefs;

  ReadingTheme get theme => readingThemes[themeIndex];

  /// Restore what the reader chose last time. Losing the font size on every
  /// restart is the kind of friction this app exists to remove.
  static Future<ReadingSettings> load() async {
    final s = ReadingSettings();
    final p = await SharedPreferences.getInstance();
    s._prefs = p;
    s.themeIndex = (p.getInt('themeIndex') ?? s.themeIndex).clamp(
      0,
      readingThemes.length - 1,
    );
    s.fontFamily = p.getString('fontFamily') ?? s.fontFamily;
    s.interfaceFontFamily = p.getString('interfaceFontFamily') ?? '';
    s.uniformInterfaceWeight = p.getBool('uniformInterfaceWeight') ?? true;
    s.shelfCoverMode = p.getBool('shelfCoverMode') ?? false;
    s.openBookToDetail = p.getBool('openBookToDetail') ?? s.openBookToDetail;
    s.gestureTurn = p.getBool('gestureTurn') ?? s.gestureTurn;
    s.gestureGazeLine =
        (p.getInt('gestureGazeLine') ?? s.gestureGazeLine).clamp(45, 95);
    s.gestureGazeHold =
        (p.getInt('gestureGazeHold') ?? s.gestureGazeHold).clamp(250, 1500);
    s.gestureGazeTop = p.getInt('gestureGazeTop') ?? s.gestureGazeTop;
    s.gestureGazeBottom = p.getInt('gestureGazeBottom') ?? s.gestureGazeBottom;
    s.gestureGazeCorner =
        p.getBool('gestureGazeCorner') ?? s.gestureGazeCorner;
    s.dayThemeIndex = (p.getInt('dayThemeIndex') ?? s.dayThemeIndex).clamp(
      0,
      readingThemes.length - 1,
    );
    s.accentIndex = (p.getInt('accentIndex') ?? 0).clamp(
      0,
      interfaceAccents.length - 1,
    );
    s.fontSize = p.getDouble('fontSize') ?? s.fontSize;
    s.lineHeight = p.getDouble('lineHeight') ?? s.lineHeight;
    s.paragraphSpacing = p.getDouble('paragraphSpacing') ?? s.paragraphSpacing;
    s.firstLineIndent = p.getBool('firstLineIndent') ?? s.firstLineIndent;
    s.paceStrip = p.getBool('paceStrip') ?? s.paceStrip;
    s.easterEggs = p.getBool('readingEggs') ?? s.easterEggs;
    s.eyeCareFilter = p.getBool('eyeCareFilter') ?? s.eyeCareFilter;
    s.eyeCareStrength =
        (p.getDouble('eyeCareStrength') ?? s.eyeCareStrength).clamp(0.15, 0.85);
    s.eyeCareReminder = p.getBool('eyeCareReminder') ?? s.eyeCareReminder;
    s.eyeCareReminderMinutes =
        (p.getInt('eyeCareReminderMinutes') ?? s.eyeCareReminderMinutes)
            .clamp(1, 180);
    s.eyeDistanceReminder =
        p.getBool('eyeDistanceReminder') ?? s.eyeDistanceReminder;
    s.eyeDistanceCm =
        (p.getInt('eyeDistanceCm') ?? s.eyeDistanceCm).clamp(20, 45);
    s.ambientEnabled = p.getBool('ambientEnabled') ?? s.ambientEnabled;
    s.ambientScene = p.getString('ambientScene') ?? s.ambientScene;
    s.ambientVolume =
        (p.getDouble('ambientVolume') ?? s.ambientVolume).clamp(0.05, 1.0);
    s.ambientTimerMinutes =
        (p.getInt('ambientTimerMinutes') ?? s.ambientTimerMinutes).clamp(0, 180);
    // A saved choice stays; only a first run gets the new default.
    s.pageMode =
        PageMode.values[(p.getInt('pageMode') ?? s.pageMode.index).clamp(
          0,
          PageMode.values.length - 1,
        )];
    s.pageWidth = p.getDouble('pageWidth') ?? s.pageWidth;
    s.wheelScale = p.getDouble('wheelScale') ?? s.wheelScale;
    s.ttsSpeed = p.getDouble('ttsSpeed') ?? s.ttsSpeed;
    s.ttsLocalVoice = p.getString('ttsLocalSpeaker') ?? s.ttsLocalVoice;
    final lanes = p.getInt('ttsLanes');
    if (ttsLaneChoices.contains(lanes)) s.ttsLanes = lanes!;
    s.castTop = castTopIn(p);
    s.ttsServerUrl = p.getString('ttsServerUrl') ?? s.ttsServerUrl;
    s.ttsServerKey = p.getString('ttsServerKey') ?? s.ttsServerKey;
    s.ttsServerModel = p.getString('ttsServerModel') ?? s.ttsServerModel;
    s.ttsServerVoice = p.getString('ttsServerVoice') ?? s.ttsServerVoice;
    s.ttsRemote =
        (p.getBool('ttsRemote') ?? false) && s.ttsServerUrl.isNotEmpty;
    s.language = switch (p.getString('appLanguage')) {
      'en' => AppLanguage.english,
      _ => AppLanguage.simplifiedChinese,
    };
    return s;
  }

  void _persist() {
    final p = _prefs;
    if (p == null) return;
    p.setInt('themeIndex', themeIndex);
    p.setString('fontFamily', fontFamily);
    p.setString('interfaceFontFamily', interfaceFontFamily);
    p.setBool('uniformInterfaceWeight', uniformInterfaceWeight);
    p.setInt('accentIndex', accentIndex);
    p.setDouble('fontSize', fontSize);
    p.setDouble('lineHeight', lineHeight);
    p.setDouble('paragraphSpacing', paragraphSpacing);
    p.setBool('firstLineIndent', firstLineIndent);
    p.setBool('paceStrip', paceStrip);
    p.setBool('readingEggs', easterEggs);
    p.setBool('eyeCareFilter', eyeCareFilter);
    p.setDouble('eyeCareStrength', eyeCareStrength);
    p.setBool('eyeCareReminder', eyeCareReminder);
    p.setInt('eyeCareReminderMinutes', eyeCareReminderMinutes);
    p.setInt('pageMode', pageMode.index);
    p.setDouble('pageWidth', pageWidth);
    p.setDouble('wheelScale', wheelScale);
    p.setDouble('ttsSpeed', ttsSpeed);
    p.setString('ttsLocalSpeaker', ttsLocalVoice);
    p.setInt('ttsLanes', ttsLanes);
    p.setInt('castTop', castTop);
    p.setBool('ttsRemote', ttsRemote);
    p.setString('ttsServerUrl', ttsServerUrl);
    p.setString('ttsServerKey', ttsServerKey);
    p.setString('ttsServerModel', ttsServerModel);
    p.setString('ttsServerVoice', ttsServerVoice);
    p.setString('appLanguage', language.code);
  }

  void setCastTop(int n) {
    if (!castTopChoices.contains(n)) return;
    castTop = n;
    notifyListeners();
    _persist();
  }

  void setTtsLanes(int n) {
    if (!ttsLaneChoices.contains(n)) return;
    ttsLanes = n;
    notifyListeners();
    _persist();
  }

  void setTtsLocalVoice(String id) {
    ttsLocalVoice = id;
    notifyListeners();
    _persist();
  }

  void setShelfCoverMode(bool value) {
    shelfCoverMode = value;
    _prefs?.setBool('shelfCoverMode', value);
    notifyListeners();
  }

  void setOpenBookToDetail(bool value) {
    openBookToDetail = value;
    _prefs?.setBool('openBookToDetail', value);
    notifyListeners();
  }

  void setGestureTurn(bool value) {
    gestureTurn = value;
    _prefs?.setBool('gestureTurn', value);
    notifyListeners();
  }

  void setGazeConfig({
    int? gazeLine,
    int? gazeHold,
    int? gazeTop,
    int? gazeBottom,
    bool? gazeCorner,
  }) {
    if (gazeLine != null) {
      gestureGazeLine = gazeLine.clamp(45, 95);
      _prefs?.setInt('gestureGazeLine', gestureGazeLine);
    }
    if (gazeHold != null) {
      gestureGazeHold = gazeHold.clamp(250, 1500);
      _prefs?.setInt('gestureGazeHold', gestureGazeHold);
    }
    if (gazeTop != null) {
      gestureGazeTop = gazeTop.clamp(-1500, 2500);
      _prefs?.setInt('gestureGazeTop', gestureGazeTop);
    }
    if (gazeBottom != null) {
      gestureGazeBottom = gazeBottom.clamp(-1500, 2500);
      _prefs?.setInt('gestureGazeBottom', gestureGazeBottom);
    }
    if (gazeCorner != null) {
      gestureGazeCorner = gazeCorner;
      _prefs?.setBool('gestureGazeCorner', gestureGazeCorner);
    }
    notifyListeners();
  }

  bool get gazeCalibrated =>
      gestureGazeTop != defaultGazeTop ||
      gestureGazeBottom != defaultGazeBottom;

  /// Settings pushed to native ARKit eye-gaze tracker (test page: turn always active).
  Map<String, int> get gazeConfig => {
    'gazeTurn': 1,
    'gazeLine': gestureGazeLine,
    'gazeHold': gestureGazeHold,
    'gazeTop': gestureGazeTop,
    'gazeBottom': gestureGazeBottom,
    'gazeCorner': gestureGazeCorner ? 1 : 0,
  };

  /// Settings pushed while reading (allows distance reminder even if gaze turn is off).
  Map<String, int> get readerGazeConfig => {
    ...gazeConfig,
    'gazeTurn': gestureTurn ? 1 : 0,
  };

  void setEyeDistanceReminder(bool value) {
    if (eyeDistanceReminder == value) return;
    eyeDistanceReminder = value;
    _prefs?.setBool('eyeDistanceReminder', value);
    notifyListeners();
  }

  void setEyeDistanceCm(int value) {
    final next = value.clamp(20, 45);
    if (eyeDistanceCm == next) return;
    eyeDistanceCm = next;
    _prefs?.setInt('eyeDistanceCm', next);
    notifyListeners();
  }

  void setAmbientEnabled(bool value) {
    if (ambientEnabled == value) return;
    ambientEnabled = value;
    _prefs?.setBool('ambientEnabled', value);
    notifyListeners();
  }

  void setAmbientScene(String scene) {
    if (ambientScene == scene) return;
    ambientScene = scene;
    _prefs?.setString('ambientScene', scene);
    notifyListeners();
  }

  void setAmbientVolume(double value) {
    final next = value.clamp(0.05, 1.0);
    if ((ambientVolume - next).abs() < 0.005) return;
    ambientVolume = next;
    _prefs?.setDouble('ambientVolume', next);
    notifyListeners();
  }

  void setAmbientTimerMinutes(int minutes) {
    final next = minutes.clamp(0, 180);
    if (ambientTimerMinutes == next) return;
    ambientTimerMinutes = next;
    _prefs?.setInt('ambientTimerMinutes', next);
    notifyListeners();
  }

  /// One tap to 夜读 from whatever light theme is on, and back to it from
  /// any dark one.
  void toggleNight() {
    if (theme.isDark) {
      setTheme(
        readingThemes[dayThemeIndex].isDark
            ? defaultThemeIndex
            : dayThemeIndex,
      );
    } else {
      dayThemeIndex = themeIndex;
      _prefs?.setInt('dayThemeIndex', dayThemeIndex);
      setTheme(readingThemes.indexWhere((t) => t.name == '夜读'));
    }
  }

  void setTtsRemote(bool on) {
    ttsRemote = on && ttsServerUrl.trim().isNotEmpty;
    notifyListeners();
    _persist();
  }

  /// Saving an address is itself the decision to use it.
  void setTtsServer({String? url, String? key, String? model, String? voice}) {
    if (url != null) ttsServerUrl = url.trim();
    if (key != null) ttsServerKey = key.trim();
    if (model != null) ttsServerModel = model.trim();
    if (voice != null) ttsServerVoice = voice.trim();
    if (ttsServerUrl.isEmpty) {
      ttsRemote = false;
    } else if (url != null) {
      ttsRemote = true;
    }
    notifyListeners();
    _persist();
  }

  void setTtsSpeed(double v) {
    ttsSpeed = v.clamp(0.5, 2.0);
    notifyListeners();
    _persist();
  }

  void setTheme(int i) {
    themeIndex = i.clamp(0, readingThemes.length - 1);
    notifyListeners();
    _persist();
  }

  void setLanguage(AppLanguage value) {
    if (language == value) return;
    language = value;
    notifyListeners();
    _persist();
  }

  void setFontSize(double v) {
    fontSize = v.clamp(12, 48);
    notifyListeners();
    _persist();
  }

  void setFontFamily(String family) {
    fontFamily = family;
    notifyListeners();
    _persist();
  }

  void setInterfaceFontFamily(String family) {
    interfaceFontFamily = family;
    notifyListeners();
    _persist();
  }

  void setUniformInterfaceWeight(bool value) {
    uniformInterfaceWeight = value;
    notifyListeners();
    _persist();
  }

  void setAccent(int value) {
    accentIndex = value.clamp(0, interfaceAccents.length - 1);
    notifyListeners();
    _persist();
  }

  void setLineHeight(double v) {
    lineHeight = v.clamp(1.2, 2.6);
    notifyListeners();
    _persist();
  }

  void setParagraphSpacing(double v) {
    paragraphSpacing = v.clamp(0, 32);
    notifyListeners();
    _persist();
  }

  void setFirstLineIndent(bool v) {
    firstLineIndent = v;
    notifyListeners();
    _persist();
  }

  void setPaceStrip(bool v) {
    paceStrip = v;
    notifyListeners();
    _persist();
  }

  void setEasterEggs(bool v) {
    easterEggs = v;
    notifyListeners();
    _persist();
  }

  void setEyeCareFilter(bool v) {
    if (eyeCareFilter == v) return;
    eyeCareFilter = v;
    notifyListeners();
    _persist();
  }

  void setEyeCareStrength(double v) {
    eyeCareStrength = v.clamp(0.15, 0.85);
    notifyListeners();
    _persist();
  }

  void setEyeCareReminder(bool v) {
    if (eyeCareReminder == v) return;
    eyeCareReminder = v;
    notifyListeners();
    _persist();
  }

  void setEyeCareReminderMinutes(int minutes) {
    final clamped = minutes.clamp(1, 180);
    if (eyeCareReminderMinutes == clamped) return;
    eyeCareReminderMinutes = clamped;
    notifyListeners();
    _persist();
  }

  void setPageMode(PageMode m) {
    pageMode = m;
    notifyListeners();
    _persist();
  }

  void setPageWidth(double v) {
    pageWidth = v.clamp(520, 1080);
    notifyListeners();
    _persist();
  }

  void setWheelScale(double v) {
    wheelScale = v.clamp(0.2, 1.0);
    notifyListeners();
    _persist();
  }
}

/// The row of background swatches, shared by the reader's typography sheet and
/// the shelf's palette button. Both write to the same [ReadingSettings], so a
/// colour chosen on the shelf is already in force inside the book, and the other
/// way round — the sync is the shared object, not a copy. Listens to `settings`
/// itself so the ring lands on the current pick wherever it is shown.
class ThemeSwatches extends StatelessWidget {
  final ReadingSettings settings;

  const ThemeSwatches({super.key, required this.settings});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: settings,
      builder: (context, _) {
        final t = settings.theme;
        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (
              var i = 0;
              i < (windowsAppearance ? readingThemes.length : 5);
              i++
            )
              GestureDetector(
                onTap: () => settings.setTheme(i),
                child: Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: readingThemes[i].background,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: i == settings.themeIndex
                          ? t.text
                          : t.muted.withValues(alpha: 0.3),
                      width: i == settings.themeIndex ? 2 : 1,
                    ),
                  ),
                  child: Center(
                    child: Text(
                      '文',
                      style: TextStyle(
                        color: readingThemes[i].text,
                        fontSize: 14,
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
}
