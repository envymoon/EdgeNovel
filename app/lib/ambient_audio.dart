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
  const AmbientScene(this.id, this.label, this.fileName);
}

/// On-demand real-world ambient audio pack manager & seamless loop player.
///
/// Nothing is bundled in the installer or downloaded by default. When the user
/// downloads the pack in AI 管理, 9 long real-world MP3 recordings (~23 MB) are
/// unpacked into `<support>/ambient/pack/` and played via hardware AAC/MP3
/// decoding alongside reading or TTS.
class AmbientAudio extends ChangeNotifier {
  AmbientAudio._();
  static final instance = AmbientAudio._();

  static const scenes = <AmbientScene>[
    AmbientScene('rain', '夜雨', 'rain.mp3'),
    AmbientScene('rain_leaves', '雨打树叶', 'rain_leaves.mp3'),
    AmbientScene('wind', '林间微风', 'wind.mp3'),
    AmbientScene('fire', '篝火壁炉', 'fire.mp3'),
    AmbientScene('stream', '山涧溪流', 'stream.mp3'),
    AmbientScene('night', '夏夜虫鸣', 'night.mp3'),
    AmbientScene('waves', '海岸浪声', 'waves.mp3'),
    AmbientScene('cafe', '咖啡馆', 'cafe.mp3'),
    AmbientScene('library', '安静书房', 'library.mp3'),
  ];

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

  AudioPlayer? _player;
  String? _activeScene;
  double _targetVolume = 0.35;
  bool _playing = false;
  bool _loading = false;
  int _serial = 0;

  Timer? _fadeTimer;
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

  Future<AudioPlayer> _ensurePlayer() async {
    final existing = _player;
    if (existing != null) return existing;
    final p = AudioPlayer(playerId: 'zhiyue_ambient');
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
    await p.setReleaseMode(ReleaseMode.loop);
    _player = p;
    return p;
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
    _targetVolume = volume.clamp(0.05, 1.0);
    if (!enabled) {
      await stop();
      return;
    }

    if (!_installed) {
      await check();
      if (!_installed) return;
    }

    final resolved = sceneFor(scene).id;
    final sceneChanged = _activeScene != resolved;

    if (_playing && !sceneChanged) {
      if (timerMinutes != _lastTimerMinutes) {
        _updateSleepTimer(timerMinutes);
      }
      if (_fadeTimer == null) {
        await _player?.setVolume(_targetVolume);
      }
      notifyListeners();
      return;
    }

    final mySerial = ++_serial;
    _loading = true;
    _activeScene = resolved;
    notifyListeners();

    try {
      final file = await _sceneFile(resolved);
      if (!await file.exists()) {
        _installed = false;
        _loading = false;
        _playing = false;
        notifyListeners();
        return;
      }
      if (mySerial != _serial) return;
      final player = await _ensurePlayer();
      if (mySerial != _serial) return;
      _fadeTimer?.cancel();
      await player.stop();
      await player.setVolume(0.0);
      await player.play(DeviceFileSource(file.path));
      if (mySerial != _serial) {
        await player.stop();
        return;
      }
      _playing = true;
      _loading = false;
      _updateSleepTimer(timerMinutes);
      _fadeVolume(from: 0.0, to: _targetVolume, ms: 420);
      notifyListeners();
    } catch (_) {
      if (mySerial == _serial) {
        _loading = false;
        _playing = false;
        notifyListeners();
      }
    }
  }

  void _updateSleepTimer(int minutes) {
    _lastTimerMinutes = minutes;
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
        final factor = (left / 8.0).clamp(0.0, 1.0);
        unawaited(_player?.setVolume(_targetVolume * factor));
        notifyListeners();
      } else if (left % 15 == 0) {
        notifyListeners();
      }
    });
  }

  void _fadeVolume({required double from, required double to, required int ms}) {
    _fadeTimer?.cancel();
    const steps = 12;
    final stepMs = math.max(16, ms ~/ steps);
    var i = 0;
    _fadeTimer = Timer.periodic(Duration(milliseconds: stepMs), (t) {
      i++;
      final frac = (i / steps).clamp(0.0, 1.0);
      final vol = from + (to - from) * frac;
      unawaited(_player?.setVolume(vol));
      if (i >= steps) {
        t.cancel();
        _fadeTimer = null;
      }
    });
  }

  /// Gently stop ambient playback.
  Future<void> stop() async {
    _serial++;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepUntil = null;
    _lastTimerMinutes = 0;
    _loading = false;
    final wasPlaying = _playing;
    _playing = false;
    if (wasPlaying) {
      try {
        await _player?.setVolume(0.0);
        await _player?.stop();
      } catch (_) {}
    }
    notifyListeners();
  }
}
