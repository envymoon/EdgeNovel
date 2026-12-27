import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

class AmbientScene {
  final String id;
  final String label;
  const AmbientScene(this.id, this.label);
}

/// Minimalist offline ambient soundscape player for reading.
///
/// Generates warm, seamless stereo WAV loops in a background isolate and caches
/// them in the app temp directory so playback starts instantaneously with zero
/// network requests, zero bundled MP3 bloat, and clean mixing alongside TTS.
class AmbientAudio extends ChangeNotifier {
  AmbientAudio._();
  static final instance = AmbientAudio._();

  static const scenes = <AmbientScene>[
    AmbientScene('rain', '夜雨'),
    AmbientScene('wind', '林风'),
    AmbientScene('fire', '壁炉'),
    AmbientScene('stream', '溪流'),
    AmbientScene('pink', '粉噪'),
  ];

  static String labelFor(String id) {
    for (final s in scenes) {
      if (s.id == id) return s.label;
    }
    return scenes.first.label;
  }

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

    final normalized = scenes.any((s) => s.id == scene) ? scene : 'rain';
    final sceneChanged = _activeScene != normalized;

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
    _activeScene = normalized;
    notifyListeners();

    try {
      final path = await _ensureWavFile(normalized);
      if (mySerial != _serial) return;
      final player = await _ensurePlayer();
      if (mySerial != _serial) return;
      _fadeTimer?.cancel();
      await player.stop();
      await player.setVolume(0.0);
      await player.play(DeviceFileSource(path));
      if (mySerial != _serial) {
        await player.stop();
        return;
      }
      _playing = true;
      _loading = false;
      _updateSleepTimer(timerMinutes);
      _fadeVolume(from: 0.0, to: _targetVolume, ms: 420);
      notifyListeners();
    } catch (e) {
      if (mySerial == _serial) {
        _loading = false;
        _playing = false;
        notifyListeners();
      }
    }
  }

  /// Update sleep timer while playing.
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
        // Gentle 8-second fade-out before stopping.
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

  /// Gently stop ambient playback (e.g. leaving reader or turning switch off).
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

  Future<String> _ensureWavFile(String scene) async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}${Platform.pathSeparator}ambient_v1');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final file = File('${dir.path}${Platform.pathSeparator}$scene.wav');
    if (await file.exists() && await file.length() > 4096) {
      return file.path;
    }
    final bytes = await Isolate.run(() => _synthesizeWav(scene));
    final part = File('${file.path}.tmp');
    await part.writeAsBytes(bytes, flush: true);
    await part.rename(file.path);
    return file.path;
  }
}

/// Synthesizes a 12-second seamless stereo 24 kHz 16-bit PCM WAV loop.
Uint8List _synthesizeWav(String scene) {
  const sampleRate = 24000;
  const loopSec = 12;
  const fadeSec = 2;
  const warmupSec = 1;
  const loopSamples = sampleRate * loopSec;
  const fadeSamples = sampleRate * fadeSec;
  const warmupSamples = sampleRate * warmupSec;
  const totalGen = warmupSamples + loopSamples + fadeSamples;

  final rng = math.Random(scene.hashCode ^ 0x5A17C3);
  final rawL = Float64List(totalGen);
  final rawR = Float64List(totalGen);

  switch (scene) {
    case 'rain':
      _genRain(rawL, rawR, sampleRate, rng);
    case 'wind':
      _genWind(rawL, rawR, sampleRate, rng);
    case 'fire':
      _genFire(rawL, rawR, sampleRate, rng);
    case 'stream':
      _genStream(rawL, rawR, sampleRate, rng);
    default:
      _genPink(rawL, rawR, sampleRate, rng);
  }

  // Equal-power crossfade trailing [fadeSamples] onto leading [fadeSamples]
  // after discarding [warmupSamples] so the 12-second loop is seamlessly smooth.
  final outL = Float64List(loopSamples);
  final outR = Float64List(loopSamples);
  for (var i = 0; i < loopSamples; i++) {
    final head = warmupSamples + i;
    if (i < fadeSamples) {
      final t = i / fadeSamples;
      final wHead = math.sin(t * math.pi * 0.5);
      final wTail = math.cos(t * math.pi * 0.5);
      final tail = warmupSamples + loopSamples + i;
      outL[i] = rawL[head] * wHead + rawL[tail] * wTail;
      outR[i] = rawR[head] * wHead + rawR[tail] * wTail;
    } else {
      outL[i] = rawL[head];
      outR[i] = rawR[head];
    }
  }

  // Soft-clip & normalize gently to comfortable reading headroom (~ -8 dBFS peak).
  var peak = 0.001;
  for (var i = 0; i < loopSamples; i++) {
    final a = outL[i].abs();
    final b = outR[i].abs();
    if (a > peak) peak = a;
    if (b > peak) peak = b;
  }
  final gain = 0.62 / peak;

  return _encodeStereoWav16(outL, outR, sampleRate, gain);
}

class _PinkState {
  double b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0;

  double next(double white) {
    b0 = 0.99886 * b0 + white * 0.0555179;
    b1 = 0.99332 * b1 + white * 0.0750759;
    b2 = 0.96900 * b2 + white * 0.1538520;
    b3 = 0.86650 * b3 + white * 0.3104856;
    b4 = 0.55000 * b4 + white * 0.5329522;
    b5 = -0.7616 * b5 - white * 0.0168980;
    final out = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362;
    b6 = white * 0.115926;
    return out * 0.11;
  }
}

void _genPink(Float64List l, Float64List r, int sr, math.Random rng) {
  final pl = _PinkState();
  final pr = _PinkState();
  var lpL = 0.0, lpR = 0.0;
  var hpL = 0.0, hpR = 0.0;
  final lpA = 1.0 - math.exp(-2.0 * math.pi * 2600.0 / sr);
  final hpA = 1.0 - math.exp(-2.0 * math.pi * 65.0 / sr);

  for (var i = 0; i < l.length; i++) {
    final wL = rng.nextDouble() * 2.0 - 1.0;
    final wR = rng.nextDouble() * 2.0 - 1.0;
    // Slight stereo blend keeps it cozy and centered rather than jarring.
    final pL = pl.next(wL * 0.82 + wR * 0.18);
    final pR = pr.next(wR * 0.82 + wL * 0.18);
    lpL += lpA * (pL - lpL);
    lpR += lpA * (pR - lpR);
    hpL += hpA * (lpL - hpL);
    hpR += hpA * (lpR - hpR);
    l[i] = lpL - hpL;
    r[i] = lpR - hpR;
  }
}

void _genRain(Float64List l, Float64List r, int sr, math.Random rng) {
  final pl = _PinkState();
  final pr = _PinkState();
  var lpL = 0.0, lpR = 0.0;
  var hpL = 0.0, hpR = 0.0;
  final lpA = 1.0 - math.exp(-2.0 * math.pi * 2100.0 / sr);
  final hpA = 1.0 - math.exp(-2.0 * math.pi * 110.0 / sr);

  for (var i = 0; i < l.length; i++) {
    final t = i / sr;
    final swellL = 0.88 + 0.12 * math.sin(2 * math.pi * 0.14 * t);
    final swellR = 0.88 + 0.12 * math.sin(2 * math.pi * 0.19 * t + 1.1);
    final wL = rng.nextDouble() * 2.0 - 1.0;
    final wR = rng.nextDouble() * 2.0 - 1.0;
    final pL = pl.next(wL * 0.78 + wR * 0.22);
    final pR = pr.next(wR * 0.78 + wL * 0.22);
    lpL += lpA * (pL - lpL);
    lpR += lpA * (pR - lpR);
    hpL += hpA * (lpL - hpL);
    hpR += hpA * (lpR - hpR);
    l[i] = (lpL - hpL) * swellL;
    r[i] = (lpR - hpR) * swellR;
  }

  // Soft scattered window raindrops (fast damped resonant pings).
  final dropCount = (l.length / sr * 18).round();
  for (var d = 0; d < dropCount; d++) {
    final start = rng.nextInt(l.length - 800);
    final freq = 650.0 + rng.nextDouble() * 1650.0;
    final decay = 0.006 + rng.nextDouble() * 0.016;
    final amp = 0.05 + rng.nextDouble() * 0.11;
    final pan = rng.nextDouble();
    final len = math.min(720, l.length - start);
    for (var k = 0; k < len; k++) {
      final dt = k / sr;
      final env = math.exp(-dt / decay) * (1.0 - math.exp(-dt / 0.0012));
      final v = math.sin(2.0 * math.pi * freq * dt) * env * amp;
      l[start + k] += v * (1.0 - pan * 0.7);
      r[start + k] += v * (0.3 + pan * 0.7);
    }
  }
}

void _genWind(Float64List l, Float64List r, int sr, math.Random rng) {
  final pl = _PinkState();
  final pr = _PinkState();
  // State-variable bandpass filters per channel for organic sweeping canopy wind.
  var low1L = 0.0, band1L = 0.0;
  var low1R = 0.0, band1R = 0.0;
  var low2L = 0.0, band2L = 0.0;
  var low2R = 0.0, band2R = 0.0;

  for (var i = 0; i < l.length; i++) {
    final t = i / sr;
    final wL = pl.next(rng.nextDouble() * 2.0 - 1.0);
    final wR = pr.next(rng.nextDouble() * 2.0 - 1.0);

    final f1L = 320.0 + 145.0 * math.sin(2 * math.pi * 0.11 * t);
    final f1R = 320.0 + 145.0 * math.sin(2 * math.pi * 0.11 * t + 1.3);
    final f2L = 820.0 + 240.0 * math.sin(2 * math.pi * 0.17 * t + 0.5);
    final f2R = 820.0 + 240.0 * math.sin(2 * math.pi * 0.17 * t + 2.1);

    final c1L = 2.0 * math.sin(math.pi * f1L / sr);
    final c1R = 2.0 * math.sin(math.pi * f1R / sr);
    final c2L = 2.0 * math.sin(math.pi * f2L / sr);
    final c2R = 2.0 * math.sin(math.pi * f2R / sr);

    const q1 = 0.45;
    const q2 = 0.55;

    final hi1L = wL - low1L - q1 * band1L;
    band1L += c1L * hi1L;
    low1L += c1L * band1L;

    final hi1R = wR - low1R - q1 * band1R;
    band1R += c1R * hi1R;
    low1R += c1R * band1R;

    final hi2L = wL - low2L - q2 * band2L;
    band2L += c2L * hi2L;
    low2L += c2L * band2L;

    final hi2R = wR - low2R - q2 * band2R;
    band2R += c2R * hi2R;
    low2R += c2R * band2R;

    final gustL = 0.72 + 0.28 * math.sin(2 * math.pi * 0.08 * t + 0.4);
    final gustR = 0.72 + 0.28 * math.sin(2 * math.pi * 0.08 * t + 1.6);

    l[i] = (band1L * 0.78 + band2L * 0.26) * gustL;
    r[i] = (band1R * 0.78 + band2R * 0.26) * gustR;
  }
}

void _genFire(Float64List l, Float64List r, int sr, math.Random rng) {
  var brownL = 0.0, brownR = 0.0;
  var lpL = 0.0, lpR = 0.0;
  var hpL = 0.0, hpR = 0.0;
  final lpA = 1.0 - math.exp(-2.0 * math.pi * 220.0 / sr);
  final hpA = 1.0 - math.exp(-2.0 * math.pi * 38.0 / sr);
  final pl = _PinkState();
  final pr = _PinkState();
  var emberL = 0.0, emberR = 0.0;
  final emberA = 1.0 - math.exp(-2.0 * math.pi * 900.0 / sr);

  for (var i = 0; i < l.length; i++) {
    final t = i / sr;
    final flicker = 0.75 +
        0.15 * math.sin(2 * math.pi * 0.55 * t) +
        0.10 * math.sin(2 * math.pi * 1.35 * t + 0.8);
    final wL = rng.nextDouble() * 2.0 - 1.0;
    final wR = rng.nextDouble() * 2.0 - 1.0;

    brownL = (brownL + 0.04 * wL).clamp(-1.0, 1.0);
    brownR = (brownR + 0.04 * wR).clamp(-1.0, 1.0);
    lpL += lpA * (brownL - lpL);
    lpR += lpA * (brownR - lpR);
    hpL += hpA * (lpL - hpL);
    hpR += hpA * (lpR - hpR);

    emberL += emberA * (pl.next(wL) - emberL);
    emberR += emberA * (pr.next(wR) - emberR);

    l[i] = ((lpL - hpL) * 2.2 + emberL * 0.24) * flicker;
    r[i] = ((lpR - hpR) * 2.2 + emberR * 0.24) * flicker;
  }

  // Crisp, warm wood crackles & ember pops.
  final crackleCount = (l.length / sr * 7).round();
  for (var c = 0; c < crackleCount; c++) {
    final start = rng.nextInt(l.length - 500);
    final decay = 0.002 + rng.nextDouble() * 0.007;
    final amp = 0.14 + rng.nextDouble() * 0.34;
    final pan = rng.nextDouble();
    final len = math.min(420, l.length - start);
    var prev = 0.0;
    for (var k = 0; k < len; k++) {
      final dt = k / sr;
      final env = math.exp(-dt / decay);
      final n = rng.nextDouble() * 2.0 - 1.0;
      // High-pass burst for crisp woody snap.
      final snap = (n - prev * 0.75) * env * amp;
      prev = n;
      l[start + k] += snap * (1.0 - pan * 0.75);
      r[start + k] += snap * (0.25 + pan * 0.75);
    }
  }
}

void _genStream(Float64List l, Float64List r, int sr, math.Random rng) {
  final pl = _PinkState();
  final pr = _PinkState();
  var lpL = 0.0, lpR = 0.0;
  var hpL = 0.0, hpR = 0.0;
  final lpA = 1.0 - math.exp(-2.0 * math.pi * 2200.0 / sr);
  final hpA = 1.0 - math.exp(-2.0 * math.pi * 240.0 / sr);

  for (var i = 0; i < l.length; i++) {
    final t = i / sr;
    final flowL = 0.85 + 0.15 * math.sin(2 * math.pi * 0.31 * t);
    final flowR = 0.85 + 0.15 * math.sin(2 * math.pi * 0.27 * t + 1.5);
    final pL = pl.next(rng.nextDouble() * 2.0 - 1.0);
    final pR = pr.next(rng.nextDouble() * 2.0 - 1.0);
    lpL += lpA * (pL - lpL);
    lpR += lpA * (pR - lpR);
    hpL += hpA * (lpL - hpL);
    hpR += hpA * (lpR - hpR);
    l[i] = (lpL - hpL) * flowL * 0.75;
    r[i] = (lpR - hpR) * flowR * 0.75;
  }

  // Upward-chirping resonant water bubbles (classic trickling brook texture).
  final bubbleCount = (l.length / sr * 22).round();
  for (var b = 0; b < bubbleCount; b++) {
    final start = rng.nextInt(l.length - 1200);
    final f0 = 420.0 + rng.nextDouble() * 880.0;
    final fEnd = f0 * (1.28 + rng.nextDouble() * 0.35);
    final dur = 0.018 + rng.nextDouble() * 0.028;
    final len = math.min((dur * sr).round(), l.length - start);
    final amp = 0.04 + rng.nextDouble() * 0.09;
    final pan = rng.nextDouble();
    var phase = 0.0;
    for (var k = 0; k < len; k++) {
      final frac = k / len;
      final freq = f0 + (fEnd - f0) * frac;
      phase += 2.0 * math.pi * freq / sr;
      final env = math.sin(math.pi * frac) * math.exp(-frac * 1.4);
      final v = math.sin(phase) * env * amp;
      l[start + k] += v * (1.0 - pan * 0.7);
      r[start + k] += v * (0.3 + pan * 0.7);
    }
  }
}

double _softClip(double x) {
  final c = x.clamp(-6.0, 6.0);
  final e = math.exp(2.0 * c);
  return (e - 1.0) / (e + 1.0);
}

Uint8List _encodeStereoWav16(
  Float64List l,
  Float64List r,
  int sampleRate,
  double gain,
) {
  final frames = l.length;
  final dataBytes = frames * 4;
  final out = Uint8List(44 + dataBytes);
  final bd = ByteData.view(out.buffer);

  void writeStr(int off, String s) {
    for (var i = 0; i < s.length; i++) {
      out[off + i] = s.codeUnitAt(i);
    }
  }

  writeStr(0, 'RIFF');
  bd.setUint32(4, 36 + dataBytes, Endian.little);
  writeStr(8, 'WAVE');
  writeStr(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little); // PCM
  bd.setUint16(22, 2, Endian.little); // Stereo
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * 4, Endian.little);
  bd.setUint16(32, 4, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  writeStr(36, 'data');
  bd.setUint32(40, dataBytes, Endian.little);

  var pos = 44;
  for (var i = 0; i < frames; i++) {
    final vl = (_softClip(l[i] * gain) * 32767.0).round().clamp(-32768, 32767);
    final vr = (_softClip(r[i] * gain) * 32767.0).round().clamp(-32768, 32767);
    bd.setInt16(pos, vl, Endian.little);
    bd.setInt16(pos + 2, vr, Endian.little);
    pos += 4;
  }
  return out;
}
