import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

import 'hosted_download.dart';
import 'model_download.dart';
import 'platform_services.dart';

class AmbientScene {
  final String id;
  final String label;
  final String fileName;
  final int fallbackSeconds;
  const AmbientScene(this.id, this.label, this.fileName, this.fallbackSeconds);
}

/// On-demand real-world ambient audio pack manager & dual-player crossfade
/// seamless loop engine.
///
/// Nothing is bundled in the installer or downloaded by default. When the user
/// downloads the pack in AI 管理, 9 long real-world MP3 recordings (~23 MB) are
/// unpacked into `<support>/ambient/pack/`.
///
/// Playback alternates between two `AudioPlayer` instances using a 3.5-second
/// equal-power (`sin`/`cos`) crossfade starting well before EOF and skipping
/// each file's leading MP3 encoder padding — completely eliminating loop gaps.
class AmbientAudio extends ChangeNotifier {
  AmbientAudio._();
  static final instance = AmbientAudio._();

  static const scenes = <AmbientScene>[
    AmbientScene('rain', '夜雨', 'rain.mp3', 149),
    AmbientScene('rain_leaves', '雨打树叶', 'rain_leaves.mp3', 42),
    AmbientScene('wind', '林间微风', 'wind.mp3', 73),
    AmbientScene('fire', '篝火壁炉', 'fire.mp3', 125),
    AmbientScene('stream', '山涧溪流', 'stream.mp3', 113),
    AmbientScene('night', '夏夜虫鸣', 'night.mp3', 172),
    AmbientScene('waves', '海岸浪声', 'waves.mp3', 98),
    AmbientScene('cafe', '咖啡馆', 'cafe.mp3', 199),
    AmbientScene('library', '安静书房', 'library.mp3', 176),
  ];

  // Skip leading MP3 encoder delay / fade-in and crossfade well before EOF.
  static const _startOffset = Duration(milliseconds: 1200);
  static const _crossfadeDuration = Duration(milliseconds: 3500);
  static const _tailMargin = Duration(milliseconds: 2200);

  static AmbientScene sceneFor(String id) {
    for (final s in scenes) {
      if (s.id == id) return s;
    }
    return scenes.first;
  }

  static String labelFor(String id) => sceneFor(id).label;

  Directory? _dir;
  ResumableFileDownload? _transfer;

  bool _installed = false;
  int _installedBytes = 0;
  int _pendingBytes = 0;
  double? _downloadProgress;
  String? _downloadError;

  AudioPlayer? _playerA;
  AudioPlayer? _playerB;
  bool _aIsPrimary = true;

  String? _activeScene;
  String? _activePath;
  Duration _trackDuration = const Duration(seconds: 60);
  DateTime _segmentStartedAt = DateTime.fromMillisecondsSinceEpoch(0);

  double _baseVolume = 0.35;
  double _fadeInFactor = 1.0;
  double _sleepFactor = 1.0;
  double _primaryGain = 1.0;
  double _secondaryGain = 0.0;

  bool _playing = false;
  bool _loading = false;
  bool _crossfading = false;
  int _serial = 0;

  Timer? _fadeInTimer;
  Timer? _loopPollTimer;
  Timer? _crossfadeTimer;
  Timer? _sleepTimer;
  DateTime? _sleepUntil;
  int _lastTimerMinutes = 0;
  VoidCallback? _onSleepExpired;

  bool get installed => _installed;
  int get installedBytes => _installedBytes;
  int get pendingBytes => _pendingBytes;
  double? get downloadProgress => _downloadProgress;
  String? get downloadError => _downloadError;
  bool get downloading => _transfer != null;

  bool get playing => _playing;
  bool get loading => _loading;
  String? get activeScene => _activeScene;

  AudioPlayer? get _primary => _aIsPrimary ? _playerA : _playerB;
  AudioPlayer? get _secondary => _aIsPrimary ? _playerB : _playerA;

  /// Remaining sleep-timer minutes (rounded up), or null if no timer is set.
  int? get remainingMinutes {
    final until = _sleepUntil;
    if (!_playing || until == null) return null;
    final secs = until.difference(DateTime.now()).inSeconds;
    if (secs <= 0) return null;
    return (secs / 60).ceil();
  }

  Future<Directory> _folder() async =>
      _dir ??= AppServices.instance.storage.supportChild('ambient');

  Future<Directory> _packDir() async {
    final root = await _folder();
    return Directory(
      '${root.path}${Platform.pathSeparator}$ambientPackFolder',
    );
  }

  Future<File> _sceneFile(String id) async {
    final pack = await _packDir();
    final scene = sceneFor(id);
    return File('${pack.path}${Platform.pathSeparator}${scene.fileName}');
  }

  /// Inspect whether the ambient pack is installed on disk.
  Future<void> check() async {
    try {
      final root = await _folder();
      final pack = await _packDir();
      var ok = await pack.exists();
      var bytes = 0;
      if (ok) {
        for (final s in scenes) {
          final f = File('${pack.path}${Platform.pathSeparator}${s.fileName}');
          if (!await f.exists()) {
            ok = false;
            break;
          }
          bytes += await f.length();
        }
      }
      final pending = ok
          ? 0
          : await pendingDownloadBytes(root.path, [ambientPackZip]);
      _installed = ok;
      _installedBytes = ok ? bytes : 0;
      _pendingBytes = pending;
      notifyListeners();
    } catch (_) {}
  }

  /// Download & unpack the ambient sound pack into `<support>/ambient/pack/`.
  Future<void> install() async {
    if (_transfer != null) return;
    final transfer = _transfer = ResumableFileDownload();
    _downloadError = null;
    _downloadProgress = 0.0;
    notifyListeners();
    try {
      final root = await _folder();
      await root.create(recursive: true);
      await downloadEngineZip(
        root.path,
        ambientPackZip,
        ambientPackFolder,
        (p) {
          _downloadProgress = p.clamp(0.0, 1.0);
          notifyListeners();
        },
        transfer: transfer,
      );
      await check();
    } on DownloadStopped {
      await check();
    } catch (e) {
      _downloadError = '$e';
      await check();
    } finally {
      _transfer = null;
      _downloadProgress = null;
      notifyListeners();
    }
  }

  void pauseDownload() => _transfer?.pause();

  Future<void> cancelDownload() async {
    _transfer?.pause();
    final root = await _folder();
    await discardHostedDownload(root.path, [ambientPackZip]);
    _downloadError = null;
    await check();
  }

  /// Stop playback and delete the downloaded ambient pack to reclaim space.
  Future<void> remove() async {
    await stop();
    _transfer?.pause();
    final root = await _folder();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
    _installed = false;
    _installedBytes = 0;
    _pendingBytes = 0;
    _downloadError = null;
    notifyListeners();
  }

  Future<AudioPlayer> _createPlayer(String id) async {
    final p = AudioPlayer(playerId: id);
    await p.setAudioContext(
      AudioContext(
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.playback,
          options: const {AVAudioSessionOptions.mixWithOthers},
        ),
        android: const AudioContextAndroid(
          isSpeakerphoneOn: false,
          stayAwake: false,
          contentType: AndroidContentType.music,
          usageType: AndroidUsageType.media,
          audioFocus: AndroidAudioFocus.none,
        ),
      ),
    );
    await p.setReleaseMode(ReleaseMode.stop);
    return p;
  }

  Future<void> _ensurePlayers() async {
    _playerA ??= await _createPlayer('zhiyue_ambient_a');
    _playerB ??= await _createPlayer('zhiyue_ambient_b');
  }

  void _applyVolumes() {
    final master = (_baseVolume * _fadeInFactor * _sleepFactor).clamp(0.0, 1.0);
    final p = _primary;
    if (p != null) {
      unawaited(p.setVolume((master * _primaryGain).clamp(0.0, 1.0)));
    }
    final s = _secondary;
    if (s != null && _crossfading) {
      unawaited(s.setVolume((master * _secondaryGain).clamp(0.0, 1.0)));
    }
  }

  /// Sync playback with the user's current settings while in the reader.
  Future<void> sync({
    required bool enabled,
    required String scene,
    required double volume,
    required int timerMinutes,
    VoidCallback? onSleepExpired,
  }) async {
    _onSleepExpired = onSleepExpired;
    _baseVolume = volume.clamp(0.05, 1.0);
    if (!enabled) {
      await stop();
      return;
    }

    if (!_installed) {
      await check();
      if (!_installed) return;
    }

    final sceneObj = sceneFor(scene);
    final sceneChanged = _activeScene != sceneObj.id;

    if (_playing && !sceneChanged) {
      if (timerMinutes != _lastTimerMinutes) {
        _updateSleepTimer(timerMinutes);
      }
      _applyVolumes();
      notifyListeners();
      return;
    }

    final mySerial = ++_serial;
    _loading = true;
    _activeScene = sceneObj.id;
    notifyListeners();

    try {
      final file = await _sceneFile(sceneObj.id);
      if (!await file.exists()) {
        _installed = false;
        _loading = false;
        _playing = false;
        notifyListeners();
        return;
      }
      if (mySerial != _serial) return;
      await _ensurePlayers();
      if (mySerial != _serial) return;

      _stopLoopTimers();
      _crossfading = false;
      _aIsPrimary = true;
      _activePath = file.path;
      _sleepFactor = 1.0;
      _primaryGain = 1.0;
      _secondaryGain = 0.0;
      _fadeInFactor = 0.0;

      await _playerA?.stop();
      await _playerB?.stop();
      await _playerA?.setVolume(0.0);
      await _playerA?.play(DeviceFileSource(file.path), position: _startOffset);
      if (mySerial != _serial) {
        await _playerA?.stop();
        return;
      }

      // Query actual track duration; fall back to known MP3 length if pending.
      final queried = await _playerA?.getDuration();
      _trackDuration = (queried != null && queried.inSeconds >= 10)
          ? queried
          : Duration(seconds: sceneObj.fallbackSeconds);
      _segmentStartedAt = DateTime.now();

      _playing = true;
      _loading = false;
      _updateSleepTimer(timerMinutes);
      _startFadeIn();
      _startLoopMonitor(mySerial);
      notifyListeners();
    } catch (_) {
      if (mySerial == _serial) {
        _loading = false;
        _playing = false;
        notifyListeners();
      }
    }
  }

  void _startFadeIn() {
    _fadeInTimer?.cancel();
    const steps = 12;
    var i = 0;
    _fadeInTimer = Timer.periodic(const Duration(milliseconds: 35), (t) {
      i++;
      _fadeInFactor = (i / steps).clamp(0.0, 1.0);
      _applyVolumes();
      if (i >= steps) {
        t.cancel();
        _fadeInTimer = null;
      }
    });
  }

  void _startLoopMonitor(int serial) {
    _loopPollTimer?.cancel();
    _loopPollTimer = Timer.periodic(const Duration(milliseconds: 350), (_) {
      unawaited(_checkLoopSeam(serial));
    });
  }

  Future<void> _checkLoopSeam(int serial) async {
    if (serial != _serial || !_playing || _crossfading) return;
    final primary = _primary;
    final path = _activePath;
    if (primary == null || path == null) return;

    // Refresh duration once metadata is ready if it fell back initially.
    final queried = await primary.getDuration();
    if (serial != _serial || !_playing || _crossfading) return;
    if (queried != null && queried.inSeconds >= 10) {
      _trackDuration = queried;
    }

    final triggerMs = math.max(
      6000,
      _trackDuration.inMilliseconds -
          _tailMargin.inMilliseconds -
          _crossfadeDuration.inMilliseconds,
    );

    final pos = await primary.getCurrentPosition();
    if (serial != _serial || !_playing || _crossfading) return;
    final elapsedMs =
        _startOffset.inMilliseconds +
        DateTime.now().difference(_segmentStartedAt).inMilliseconds;
    final currentMs = (pos != null && pos.inMilliseconds > 0)
        ? pos.inMilliseconds
        : elapsedMs;

    if (currentMs >= triggerMs) {
      await _beginCrossfade(serial, path);
    }
  }

  Future<void> _beginCrossfade(int serial, String path) async {
    if (serial != _serial || !_playing || _crossfading) return;
    final incoming = _secondary;
    final outgoing = _primary;
    if (incoming == null || outgoing == null) return;

    _crossfading = true;
    _primaryGain = 1.0;
    _secondaryGain = 0.0;

    try {
      await incoming.stop();
      await incoming.setVolume(0.0);
      await incoming.play(DeviceFileSource(path), position: _startOffset);
      if (serial != _serial || !_playing) {
        await incoming.stop();
        _crossfading = false;
        return;
      }
    } catch (_) {
      _crossfading = false;
      return;
    }

    final incomingStartedAt = DateTime.now();
    const steps = 35;
    final stepMs = _crossfadeDuration.inMilliseconds ~/ steps;
    var i = 0;
    _crossfadeTimer?.cancel();
    _crossfadeTimer = Timer.periodic(Duration(milliseconds: stepMs), (t) {
      if (serial != _serial || !_playing) {
        t.cancel();
        _crossfadeTimer = null;
        _crossfading = false;
        return;
      }
      i++;
      final frac = (i / steps).clamp(0.0, 1.0);
      // Equal-power sin/cos crossfade keeps perceived loudness completely flat.
      _primaryGain = math.cos(frac * math.pi * 0.5);
      _secondaryGain = math.sin(frac * math.pi * 0.5);
      _applyVolumes();

      if (i >= steps) {
        t.cancel();
        _crossfadeTimer = null;
        unawaited(outgoing.stop());
        _aIsPrimary = !_aIsPrimary;
        _primaryGain = 1.0;
        _secondaryGain = 0.0;
        _segmentStartedAt = incomingStartedAt;
        _crossfading = false;
        _applyVolumes();
      }
    });
  }

  void _updateSleepTimer(int minutes) {
    _lastTimerMinutes = minutes;
    _sleepFactor = 1.0;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (minutes <= 0) {
      _sleepUntil = null;
      return;
    }
    _sleepUntil = DateTime.now().add(Duration(minutes: minutes));
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final until = _sleepUntil;
      if (until == null || !_playing) {
        _sleepTimer?.cancel();
        _sleepTimer = null;
        return;
      }
      final left = until.difference(DateTime.now()).inSeconds;
      if (left <= 0) {
        _sleepTimer?.cancel();
        _sleepTimer = null;
        _sleepUntil = null;
        unawaited(stop());
        _onSleepExpired?.call();
      } else if (left <= 8) {
        _sleepFactor = (left / 8.0).clamp(0.0, 1.0);
        _applyVolumes();
        notifyListeners();
      } else if (left % 15 == 0) {
        notifyListeners();
      }
    });
  }

  void _stopLoopTimers() {
    _fadeInTimer?.cancel();
    _fadeInTimer = null;
    _loopPollTimer?.cancel();
    _loopPollTimer = null;
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
  }

  /// Gently stop ambient playback.
  Future<void> stop() async {
    _serial++;
    _stopLoopTimers();
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepUntil = null;
    _lastTimerMinutes = 0;
    _sleepFactor = 1.0;
    _crossfading = false;
    _loading = false;
    final wasPlaying = _playing;
    _playing = false;
    if (wasPlaying) {
      try {
        await _playerA?.setVolume(0.0);
        await _playerB?.setVolume(0.0);
        await _playerA?.stop();
        await _playerB?.stop();
      } catch (_) {}
    }
    notifyListeners();
  }
}
