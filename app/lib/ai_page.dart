import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart' hide Text;

import 'ai_cache_page.dart';
import 'ambient_audio.dart';
import 'app_localizations.dart';
import 'ai_runtime_page.dart';
import 'bloom.dart';
import 'hosted_download.dart';
import 'model_download.dart';
import 'model_manager.dart';
import 'platform_support.dart';
import 'src/rust/api/ai.dart';
import 'src/rust/api/image.dart';
import 'src/rust/api/tts.dart';
import 'theme.dart';
import 'tts_chapters_page.dart';
import 'tts_server_page.dart';

// Keep the desktop engine on the same llama.cpp revision as the Android build
// and the validated Q8-weight/Q8-KV configuration. Following GitHub's
// `releases/latest` is unsafe: stable releases can contain no Windows assets.
const _llamaBuild = 'b9957';
const _llamaVulkanFile = 'llama-$_llamaBuild-bin-win-vulkan-x64.zip';
const _llamaCpuFile = 'llama-$_llamaBuild-bin-win-cpu-x64.zip';
const _llamaEngineUrls = [
  'https://github.com/ggml-org/llama.cpp/releases/download/$_llamaBuild/$_llamaVulkanFile',
  'https://ghfast.top/https://github.com/ggml-org/llama.cpp/releases/download/$_llamaBuild/$_llamaVulkanFile',
  'https://github.com/ggml-org/llama.cpp/releases/download/$_llamaBuild/$_llamaCpuFile',
  'https://ghfast.top/https://github.com/ggml-org/llama.cpp/releases/download/$_llamaBuild/$_llamaCpuFile',
];

/// Install and inspect the local AI engine: llama.cpp's server binary plus one
/// small GGUF model, both plain files in one directory. Everything is also
/// installable by hand — the download buttons are convenience, not magic.
class AiPage extends StatefulWidget {
  final ReadingSettings settings;

  /// Opened for the reading voice (听书 found none): scroll to its download.
  final bool showVoice;

  const AiPage({super.key, required this.settings, this.showVoice = false});

  @override
  State<AiPage> createState() => _AiPageState();
}

class _AiPageState extends State<AiPage> {
  static const _models = ModelManager();
  AiStatus? _status;
  TtsStatus? _ts;
  ImageStatus? _img;
  ManagedModelState? _chatModel;
  ManagedModelState? _embeddingModel;
  // Downloads go on when the page is left; whichever page is open shows
  // them (_live).
  static double? _engineProgress;
  static double? _modelProgress;
  static double? _embedProgress;
  static double? _ttsEngineProgress;
  static double? _voiceProgress;
  static String? _engineError;
  static String? _modelError;
  static String? _embedError;
  static String? _modelStage;
  static String? _embedStage;
  static String? _ttsEngineError;
  static String? _voiceError;
  static int _voicePendingBytes = 0;
  static ResumableFileDownload? _voiceTransfer;
  static var _voiceCancelled = false;
  static double? _lightProgress;
  static String? _lightError;
  static int _lightPendingBytes = 0;
  static ResumableFileDownload? _lightTransfer;
  static var _lightCancelled = false;
  static Map<String, int> _chatPendingById = const {};
  static String? _downloadingChatId;
  static int _embedPendingBytes = 0;
  static ResumableFileDownload? _chatTransfer;
  static ResumableFileDownload? _embedTransfer;
  static double? _imgEngineProgress;
  static String? _imgEngineError;
  static double? _imgModelProgress;
  static String? _imgModelError;
  static int _imgPendingBytes = 0;
  static ResumableFileDownload? _imgTransfer;
  static var _imgCancelled = false;

  Timer? _poll;
  final _voiceRow = GlobalKey();
  bool _shownVoice = false;

  @override
  void initState() {
    super.initState();
    _live = this;
    _refresh();
    // The engine starts and dies outside this page (enrichment runs, crashes,
    // orphans); a status painted once at initState quietly turns into a lie.
    _poll = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    if (identical(_live, this)) _live = null;
    super.dispose();
  }

  static _AiPageState? _live;

  /// Changes the download state and repaints the page open now, if any.
  void _paint(VoidCallback fn) {
    final page = _live;
    if (page != null && page.mounted) {
      page.setState(fn);
    } else {
      fn();
    }
  }

  Future<void> _refreshLive() async {
    final page = _live;
    if (page != null && page.mounted) await page._refresh();
  }

  Future<void> _refresh() async {
    final s = await aiStatus();
    unawaited(AmbientAudio.instance.check());
    final ts = AppPlatformSupport.hasAiVoice ? await ttsStatus() : null;
    final img = await imageStatus();
    final imgPending = await pendingDownloadBytes(img.dir, imageModelFiles);
    final voicePending = ts == null
        ? 0
        : await pendingDownloadBytes(ts.dir, ttsModelFiles);
    final lightPending = ts == null || !AppPlatformSupport.hasLightVoice
        ? 0
        : await pendingDownloadBytes(lightVoiceDir(ts.dir), lightVoiceFiles);
    final states = await Future.wait([
      _models.inspect(s.dir, chatModelStandardPackage),
      _models.inspect(s.dir, embeddingModelPackage),
    ]);
    final pending = await Future.wait([
      _models.pendingDownloadBytes(s.dir, chatModelStandardPackage),
      _models.pendingDownloadBytes(s.dir, chatModelHighPackage),
      _models.pendingDownloadBytes(s.dir, embeddingModelPackage),
    ]);
    if (mounted) {
      setState(() {
        _status = s;
        _ts = ts;
        _img = img;
        _imgPendingBytes = imgPending;
        _voicePendingBytes = voicePending;
        _lightPendingBytes = lightPending;
        _chatModel = states[0];
        _embeddingModel = states[1];
        _chatPendingById = {
          chatModelStandardPackage.id: pending[0],
          chatModelHighPackage.id: pending[1],
        };
        _embedPendingBytes = pending[2];
      });
      if (widget.showVoice && !_shownVoice) {
        _shownVoice = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final row = _voiceRow.currentContext;
          if (row != null && row.mounted) {
            Scrollable.ensureVisible(
              row,
              alignment: 0.3,
              duration: const Duration(milliseconds: 300),
            );
          }
        });
      }
    }
  }

  /// Stream a URL to a file, reporting progress. Downloads to `.part` and
  /// renames on success so a torn download never masquerades as an install.
  Future<void> _fetch(
    String url,
    File out,
    void Function(double?) onProgress,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    final part = File('${out.path}.part');
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', 'novel-reader');
      final resp = await req.close();
      if (resp.statusCode != 200) throw 'HTTP ${resp.statusCode}';
      final total = resp.contentLength;
      final sink = part.openWrite();
      var got = 0;
      try {
        await for (final chunk in resp) {
          sink.add(chunk);
          got += chunk.length;
          onProgress(total > 0 ? got / total : null);
        }
      } finally {
        await sink.close();
      }
      if (await out.exists()) await out.delete();
      await part.rename(out.path);
    } catch (_) {
      if (await part.exists()) await part.delete();
      rethrow;
    } finally {
      client.close();
    }
  }

  Future<void> _downloadEngine() async {
    _paint(() {
      _engineProgress = 0;
      _engineError = null;
    });
    File? zip;
    try {
      final dir = _status!.dir;
      zip = File('$dir${Platform.pathSeparator}engine.zip');
      await _fetchFirst(
        _llamaEngineUrls,
        zip,
        (p) => _paint(() => _engineProgress = p),
      );

      final archive = ZipDecoder().decodeBytes(await zip.readAsBytes());
      final hasServer = archive.any(
        (file) =>
            file.isFile &&
            file.name.replaceAll('\\', '/').split('/').last.toLowerCase() ==
                'llama-server.exe',
      );
      if (!hasServer) throw '引擎压缩包不完整';

      await stopAi();
      for (final f in archive) {
        if (!f.isFile) continue;
        final safeName = f.name.replaceAll('\\', '/');
        if (safeName.startsWith('/') || safeName.split('/').contains('..')) {
          throw '引擎压缩包包含非法路径';
        }
        final out = File('$dir${Platform.pathSeparator}$safeName');
        await out.create(recursive: true);
        await out.writeAsBytes(f.content as List<int>);
      }
    } catch (e) {
      _engineError = '$e';
    } finally {
      if (zip != null && await zip.exists()) await zip.delete();
      _engineProgress = null;
      await _refreshLive();
    }
  }

  Future<void> _downloadImageEngine() async {
    _paint(() {
      _imgEngineProgress = 0;
      _imgEngineError = null;
    });
    try {
      await downloadEngineZip(_img!.dir, imageEngineZip, imageEngineFolder, (
        p,
      ) {
        _paint(() => _imgEngineProgress = p);
      });
    } catch (e) {
      _imgEngineError = '$e';
    } finally {
      _imgEngineProgress = null;
      await _refreshLive();
    }
  }

  /// The model is 740 MB: it can be paused, and picks up where it stopped.
  Future<void> _downloadImageModel() async {
    if (_imgTransfer != null) return;
    final transfer = _imgTransfer = ResumableFileDownload();
    _imgCancelled = false;
    _paint(() {
      _imgModelProgress = 0;
      _imgModelError = null;
    });
    final dir = _img!.dir;
    try {
      await downloadHostedFiles(dir, imageModelFiles, transfer, (p) {
        _paint(() => _imgModelProgress = p);
      });
    } on DownloadStopped {
      // Paused or cancelled; what is left is shown on the button.
    } catch (e) {
      _imgModelError = '$e';
    } finally {
      _imgTransfer = null;
      _imgModelProgress = null;
      if (_imgCancelled) await discardHostedDownload(dir, imageModelFiles);
      await _refreshLive();
    }
  }

  Future<void> _cancelImageModel() async {
    final transfer = _imgTransfer;
    if (transfer != null) {
      // The download throws it away once it has stopped writing.
      _imgCancelled = true;
      transfer.pause();
    } else {
      await discardHostedDownload(_img!.dir, imageModelFiles);
      await _refreshLive();
    }
  }

  Future<void> _downloadChatModel(ManagedModelPackage package) async {
    if (_chatTransfer != null) return;
    _downloadingChatId = package.id;
    try {
      await _downloadManagedModel(
        package,
        onProgress: (value) => _modelProgress = value,
        onError: (value) => _modelError = value,
        onStage: (value) => _modelStage = value,
      );
    } finally {
      _downloadingChatId = null;
    }
  }

  Future<void> _switchChatToRollback(ManagedModelPackage target) async {
    try {
      await _models.rollback(
        directory: _status!.dir,
        package: target,
        stopEngine: stopAi,
      );
      await _refresh();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已切换至 ${target.displayName}')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('切换失败：$e')));
      }
    }
  }

  Future<void> _downloadEmbed() => _downloadManagedModel(
    embeddingModelPackage,
    onProgress: (value) => _embedProgress = value,
    onError: (value) => _embedError = value,
    onStage: (value) => _embedStage = value,
  );

  Future<void> _downloadManagedModel(
    ManagedModelPackage package, {
    required void Function(double?) onProgress,
    required void Function(String?) onError,
    required void Function(String?) onStage,
  }) async {
    if (_transferFor(package) != null) return;
    final transfer = ResumableFileDownload();
    _setTransfer(package, transfer);
    _paint(() {
      onProgress(0);
      onError(null);
      onStage('正在下载');
    });
    final directory = _status!.dir;
    final out = _models.downloadTarget(directory, package);
    try {
      await transfer.downloadFirst(
        package.urls,
        out,
        onProgress: (received, total) {
          _paint(
            () =>
                onProgress(total == null || total <= 0 ? 0 : received / total),
          );
        },
      );
      _paint(() => onStage('正在校验并切换'));
      await _models.installDownloaded(
        directory: directory,
        package: package,
        download: out,
        stopEngine: stopAi,
      );
    } on DownloadStopped catch (stopped) {
      _paint(() {
        onError(null);
        onStage(stopped.kind == DownloadStopKind.paused ? '已暂停，可继续' : null);
      });
    } catch (e) {
      // A completed but invalid file cannot be resumed. Anything else (a busy
      // engine, a full disk while switching) leaves a good file: kept, the
      // next try installs it without downloading again.
      if (e is ModelFileInvalid && await out.exists()) await out.delete();
      _paint(() {
        onError('$e');
        onStage('下载中断，可继续');
      });
    } finally {
      _setTransfer(package, null);
      _paint(() {
        onProgress(null);
      });
      await _refreshLive();
    }
  }

  ResumableFileDownload? _transferFor(ManagedModelPackage package) =>
      package.role == ManagedModelRole.chat ? _chatTransfer : _embedTransfer;

  void _setTransfer(
    ManagedModelPackage package,
    ResumableFileDownload? transfer,
  ) {
    if (package.role == ManagedModelRole.chat) {
      _chatTransfer = transfer;
    } else {
      _embedTransfer = transfer;
    }
  }

  void _pauseModelDownload(ManagedModelPackage package) {
    _transferFor(package)?.pause();
  }

  Future<void> _cancelModelDownload(
    ManagedModelPackage package, {
    required void Function(double?) onProgress,
    required void Function(String?) onError,
    required void Function(String?) onStage,
  }) async {
    final directory = _status!.dir;
    final target = _models.downloadTarget(directory, package);
    final transfer = _transferFor(package);
    if (transfer == null) {
      await _models.discardPendingDownload(directory, package);
    } else {
      await transfer.cancel(target);
    }
    _paint(() {
      onProgress(null);
      onError(null);
      onStage(null);
    });
    await _refreshLive();
  }

  String _withPending(String subtitle, int bytes) =>
      bytes <= 0 ? subtitle : '$subtitle · 已下载 ${_size(bytes)}，可继续';

  /// Try each mirror in turn for a single file.
  Future<void> _fetchFirst(
    List<String> urls,
    File out,
    void Function(double?) onProgress,
  ) async {
    Object? lastError;
    for (final url in urls) {
      try {
        await _fetch(url, out, onProgress);
        return;
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? '下载失败';
  }

  Future<void> _downloadTtsEngine() async {
    _paint(() {
      _ttsEngineProgress = 0;
      _ttsEngineError = null;
    });
    try {
      await downloadEngineZip(_ts!.dir, ttsEngineZip, ttsEngineFolder, (p) {
        _paint(() => _ttsEngineProgress = p);
      });
    } catch (e) {
      _ttsEngineError = '$e';
    } finally {
      _ttsEngineProgress = null;
      await _refreshLive();
    }
  }

  /// The voice is 1.17 GB: it can be paused, and picks up where it stopped.
  Future<void> _downloadTtsVoice() async {
    if (_voiceTransfer != null) return;
    final transfer = _voiceTransfer = ResumableFileDownload();
    _voiceCancelled = false;
    _paint(() {
      _voiceProgress = 0;
      _voiceError = null;
    });
    final dir = _ts!.dir;
    try {
      await downloadHostedFiles(dir, ttsModelFiles, transfer, (p) {
        _paint(() => _voiceProgress = p);
      });
    } on DownloadStopped {
      // Paused or cancelled; what is left is shown on the button.
    } catch (e) {
      _voiceError = '$e';
    } finally {
      _voiceTransfer = null;
      _voiceProgress = null;
      if (_voiceCancelled) await discardHostedDownload(dir, ttsModelFiles);
      await _refreshLive();
    }
  }

  /// The light voice, about 200 MB, the same way.
  Future<void> _downloadLightVoice() async {
    if (_lightTransfer != null) return;
    final transfer = _lightTransfer = ResumableFileDownload();
    _lightCancelled = false;
    _paint(() {
      _lightProgress = 0;
      _lightError = null;
    });
    final dir = lightVoiceDir(_ts!.dir);
    try {
      await Directory(dir).create(recursive: true);
      await downloadHostedFiles(dir, lightVoiceFiles, transfer, (p) {
        _paint(() => _lightProgress = p);
      });
    } on DownloadStopped {
      // Paused or cancelled; what is left is shown on the button.
    } catch (e) {
      _lightError = '$e';
    } finally {
      _lightTransfer = null;
      _lightProgress = null;
      if (_lightCancelled) await discardHostedDownload(dir, lightVoiceFiles);
      await _refreshLive();
    }
  }

  Future<void> _cancelLightVoice() async {
    final transfer = _lightTransfer;
    if (transfer != null) {
      _lightCancelled = true;
      transfer.pause();
    } else {
      await discardHostedDownload(lightVoiceDir(_ts!.dir), lightVoiceFiles);
      await _refreshLive();
    }
  }

  Future<void> _cancelTtsVoice() async {
    final transfer = _voiceTransfer;
    if (transfer != null) {
      _voiceCancelled = true;
      transfer.pause();
    } else {
      await discardHostedDownload(_ts!.dir, ttsModelFiles);
      await _refreshLive();
    }
  }

  static String _chatTierTitle(ManagedModelPackage package) =>
      package.id == chatModelHighPackage.id
      ? '分析模型 · 高配 1.7B'
      : '分析模型 · 标准 0.6B';

  String _chatTierSubtitle(
    ManagedModelPackage package,
    ManagedModelState? state,
    String? detectedName,
    int activeBytes,
  ) {
    final isVerifiedActive = state?.isVerifiedCurrent(package) == true;
    final isLegacyStandard =
        package.id == chatModelStandardPackage.id &&
        (state?.installed == true || detectedName != null) &&
        state?.activePackageFrom(chatModelPackages) == null;
    if (isVerifiedActive) {
      return '当前使用 · 已校验 · ${_size(activeBytes)}';
    }
    if (isLegacyStandard) {
      return '当前使用（旧版）· ${_size(activeBytes)}';
    }
    if (state?.isVerifiedRollback(package) == true) {
      return '已下载 · ${package.estimatedLabel}';
    }
    return package.estimatedLabel;
  }

  String _modelSubtitle(
    ManagedModelPackage package,
    ManagedModelState? state,
    String? detectedName,
    int bytes,
  ) {
    if (state?.installed != true && detectedName == null) {
      return package.estimatedLabel.isNotEmpty
          ? package.estimatedLabel
          : (package.role == ManagedModelRole.chat ? '约 482 MB' : '约 48 MB');
    }
    final verified = state?.isVerifiedCurrent(package) == true
        ? '已校验'
        : '未记录校验';
    final rollback = state?.canRollback == true ? ' · 可恢复旧版' : '';
    return '$verified · ${_size(bytes)}$rollback';
  }

  Future<void> _rollbackModel(ManagedModelPackage package, String label) async {
    final t = widget.settings.theme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: t.raisedSurface,
        title: Text('恢复旧版$label？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _models.rollback(
        directory: _status!.dir,
        package: package,
        stopEngine: stopAi,
      );
      await _refresh();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$label已切换')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('恢复失败：$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings.theme;
    final s = _status;
    final compact =
        AppPlatformSupport.layoutForWidth(MediaQuery.sizeOf(context).width) ==
        AppLayoutClass.compact;
    final chatInstalled = _chatModel?.installed ?? s?.model != null;
    final embeddingInstalled =
        _embeddingModel?.installed ?? s?.embedModel != null;
    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        backgroundColor: t.topBar,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: t.muted),
        title: Text('AI 管理', style: TextStyle(color: t.text, fontSize: 17)),
      ),
      body: s == null
          ? Center(child: Bloom(color: t.muted, size: 34))
          : SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: ListView(
                    padding: EdgeInsets.all(compact ? 16 : 20),
                    children: [
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.tune, size: 20, color: t.muted),
                        title: Text(
                          'AI 运行与设备',
                          style: TextStyle(color: t.text, fontSize: 14),
                        ),
                        trailing: Icon(Icons.chevron_right, color: t.muted),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                AiRuntimePage(settings: widget.settings),
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),
                      if (AppPlatformSupport.hasBundledAiEngine)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            s.engine
                                ? Icons.check_circle_outline
                                : Icons.error_outline,
                            color: t.muted,
                          ),
                          title: const Text('AI 引擎'),
                          subtitle: Text(
                            !s.engine ? '内置引擎缺失，请重新安装应用' : '应用内置',
                          ),
                        ),
                      if (AppPlatformSupport.canDownloadAiEngine)
                        _item(
                          t,
                          ok: s.engine,
                          title: 'AI 引擎',
                          subtitle: s.engine
                              ? '已安装 · ${_size(s.engineBytes)}'
                              : '约 30–90 MB',
                          progress: _engineProgress,
                          error: _engineError,
                          onDownload: _downloadEngine,
                          onDelete: s.engine
                              ? () => _delete('AI 引擎', deleteEngine)
                              : null,
                        ),
                      for (final pkg in chatModelPackages)
                        () {
                          final isVerifiedActive =
                              _chatModel?.isVerifiedCurrent(pkg) == true;
                          final isLegacyStandard =
                              pkg.id == chatModelStandardPackage.id &&
                              chatInstalled &&
                              _chatModel?.activePackageFrom(
                                    chatModelPackages,
                                  ) ==
                                  null;
                          final isActive = isVerifiedActive || isLegacyStandard;
                          final isCached =
                              _chatModel?.isVerifiedRollback(pkg) == true;
                          final isInstalled = isActive || isCached;
                          final isDownloadingThis =
                              _downloadingChatId == pkg.id;
                          final pending = _chatPendingById[pkg.id] ?? 0;
                          final title = _chatTierTitle(pkg);
                          return _item(
                            t,
                            ok: isInstalled,
                            title: title,
                            subtitle: _withPending(
                              _chatTierSubtitle(
                                pkg,
                                _chatModel,
                                s.model,
                                s.modelBytes,
                              ),
                              pending,
                            ),
                            progress: isDownloadingThis ? _modelProgress : null,
                            progressText: isDownloadingThis
                                ? _modelStage
                                : null,
                            error: isDownloadingThis ? _modelError : null,
                            onDownload: () => _downloadChatModel(pkg),
                            downloadLabel: pending > 0 ? '继续' : '下载',
                            actionLabel: isCached ? '切换' : null,
                            onAction: isCached
                                ? () => _switchChatToRollback(pkg)
                                : null,
                            hasPendingDownload: pending > 0,
                            onPause: isDownloadingThis
                                ? () => _pauseModelDownload(pkg)
                                : null,
                            onCancel: () => _cancelModelDownload(
                              pkg,
                              onProgress: (value) => _modelProgress = value,
                              onError: (value) => _modelError = value,
                              onStage: (value) => _modelStage = value,
                            ),
                            onReinstall: isInstalled
                                ? () => _downloadChatModel(pkg)
                                : null,
                            onDelete: isInstalled
                                ? () => _delete(
                                    title,
                                    () => _models.deletePackage(
                                      directory: s.dir,
                                      package: pkg,
                                      stopEngine: stopAi,
                                    ),
                                  )
                                : null,
                          );
                        }(),
                      _item(
                        t,
                        ok: embeddingInstalled,
                        title: '检索模型',
                        subtitle: _withPending(
                          _modelSubtitle(
                            embeddingModelPackage,
                            _embeddingModel,
                            s.embedModel,
                            s.embedBytes,
                          ),
                          _embedPendingBytes,
                        ),
                        progress: _embedProgress,
                        progressText: _embedStage,
                        error: _embedError,
                        onDownload: _downloadEmbed,
                        downloadLabel: _embedPendingBytes > 0 ? '继续' : '下载',
                        hasPendingDownload: _embedPendingBytes > 0,
                        onPause: () =>
                            _pauseModelDownload(embeddingModelPackage),
                        onCancel: () => _cancelModelDownload(
                          embeddingModelPackage,
                          onProgress: (value) => _embedProgress = value,
                          onError: (value) => _embedError = value,
                          onStage: (value) => _embedStage = value,
                        ),
                        onReinstall: embeddingInstalled ? _downloadEmbed : null,
                        onRollback: _embeddingModel?.canRollback == true
                            ? () =>
                                  _rollbackModel(embeddingModelPackage, '检索模型')
                            : null,
                        onDelete: embeddingInstalled
                            ? () => _delete(
                                '检索模型',
                                () => _models.deleteInstalled(
                                  directory: s.dir,
                                  package: embeddingModelPackage,
                                  stopEngine: stopAi,
                                ),
                              )
                            : null,
                      ),
                      // Pictures: covers and 章间立绘. On a phone the engine is
                      // in the app and only the model is a download.
                      if (AppPlatformSupport.hasImageGen) ...[
                        if (!AppPlatformSupport.hasBundledImageEngine)
                          _item(
                            t,
                            ok: _img?.engine ?? false,
                            title: '生图引擎',
                            subtitle: (_img?.engine ?? false)
                                ? '已安装 · ${_size(_img!.engineBytes)}'
                                : '约 29 MB',
                            progress: _imgEngineProgress,
                            error: _imgEngineError,
                            onDownload: _downloadImageEngine,
                            onDelete: (_img?.engine ?? false)
                                ? () => _delete('生图引擎', deleteImageEngine)
                                : null,
                          ),
                        _item(
                          t,
                          ok: _img?.model != null && _img!.decoder,
                          title: '生图模型',
                          subtitle: _withPending(
                            _img?.model != null && _img!.decoder
                                ? '已安装 · ${_size(_img!.modelBytes)}'
                                : '约 740 MB',
                            _imgPendingBytes,
                          ),
                          progress: _imgModelProgress,
                          progressText: _imgModelProgress == null
                              ? null
                              : '正在下载',
                          error: _imgModelError,
                          onDownload: _downloadImageModel,
                          downloadLabel: _imgPendingBytes > 0 ? '继续' : '下载',
                          hasPendingDownload: _imgPendingBytes > 0,
                          onPause: () => _imgTransfer?.pause(),
                          onCancel: _cancelImageModel,
                          onDelete: (_img?.modelBytes ?? 0) > 0
                              ? () => _delete('生图模型', deleteImageModel)
                              : null,
                        ),
                      ],
                      ListenableBuilder(
                        listenable: AmbientAudio.instance,
                        builder: (context, _) {
                          final amb = AmbientAudio.instance;
                          return _item(
                            t,
                            ok: amb.installed,
                            title: '白噪音音效包',
                            subtitle: _withPending(
                              amb.installed
                                  ? '已安装 · 9 种自然实录 · ${_size(amb.installedBytes)}'
                                  : '9 种自然实录 · 约 23 MB',
                              amb.pendingBytes,
                            ),
                            progress: amb.downloadProgress,
                            progressText: amb.downloading ? '正在下载' : null,
                            error: amb.downloadError,
                            onDownload: () => unawaited(amb.install()),
                            downloadLabel: amb.pendingBytes > 0 ? '继续' : '下载',
                            hasPendingDownload: amb.pendingBytes > 0,
                            onPause: amb.downloading ? amb.pauseDownload : null,
                            onCancel: () => unawaited(amb.cancelDownload()),
                            onDelete: amb.installed
                                ? () => _delete('白噪音音效包', () async {
                                    widget.settings.setAmbientEnabled(false);
                                    await amb.remove();
                                  })
                                : null,
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.storage_outlined,
                          size: 20,
                          color: t.muted,
                        ),
                        title: Text(
                          'AI 生成数据',
                          style: TextStyle(color: t.text, fontSize: 14),
                        ),
                        trailing: Icon(Icons.chevron_right, color: t.muted),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                AiCachePage(settings: widget.settings),
                          ),
                        ),
                      ),
                      if (AppPlatformSupport.hasAiVoice) ...[
                        const Divider(height: 32),
                        // Voice, pace and a server elsewhere are one page away; the
                        // engine and the voice it runs are the two rows below.
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            Icons.headset_mic_outlined,
                            size: 20,
                            color: t.muted,
                          ),
                          // On a phone voice and pace are in the reader's
                          // 听书 panel; what was spoken is kept here.
                          title: Text(
                            AppPlatformSupport.speaksByChapter
                                ? '已合成'
                                : '听书服务',
                            style: TextStyle(color: t.text, fontSize: 14),
                          ),
                          trailing: Icon(Icons.chevron_right, color: t.muted),
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => AppPlatformSupport.speaksByChapter
                                  ? TtsChaptersPage(settings: widget.settings)
                                  : TtsServerPage(settings: widget.settings),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        if (!AppPlatformSupport.hasBundledTtsEngine)
                          _item(
                            t,
                            ok: _ts?.engine ?? false,
                            title: '朗读引擎',
                            subtitle: (_ts?.engine ?? false)
                                ? '已安装 · ${_size(_ts!.engineBytes)}'
                                : '约 15 MB',
                            progress: _ttsEngineProgress,
                            error: _ttsEngineError,
                            onDownload: _downloadTtsEngine,
                            onDelete: (_ts?.engine ?? false)
                                ? () => _delete('朗读引擎', deleteTtsEngine)
                                : null,
                          ),
                        _item(
                          t,
                          key: _voiceRow,
                          ok: _ts?.voice != null,
                          title: '中文语音',
                          subtitle: _withPending(
                            _ts?.voice == null
                                ? '约 1.17 GB'
                                : '已安装 · ${_size(_ts!.voiceBytes)}',
                            _voicePendingBytes,
                          ),
                          progress: _voiceProgress,
                          progressText: _voiceProgress == null
                              ? null
                              : '正在下载',
                          error: _voiceError,
                          onDownload: _downloadTtsVoice,
                          downloadLabel: _voicePendingBytes > 0 ? '继续' : '下载',
                          hasPendingDownload: _voicePendingBytes > 0,
                          onPause: () => _voiceTransfer?.pause(),
                          onCancel: _cancelTtsVoice,
                          onDelete: (_ts?.voiceBytes ?? 0) > 0
                              ? () => _delete('中文语音', deleteTtsVoice)
                              : null,
                        ),
                        if (AppPlatformSupport.hasLightVoice)
                          _item(
                            t,
                            ok: _ts?.light ?? false,
                            title: '轻量语音',
                            subtitle: _withPending(
                              (_ts?.light ?? false)
                                  ? '已安装 · ${_size(_ts!.lightBytes)}'
                                  : '约 200 MB',
                              _lightPendingBytes,
                            ),
                            progress: _lightProgress,
                            progressText: _lightProgress == null
                                ? null
                                : '正在下载',
                            error: _lightError,
                            onDownload: _downloadLightVoice,
                            downloadLabel: _lightPendingBytes > 0
                                ? '继续'
                                : '下载',
                            hasPendingDownload: _lightPendingBytes > 0,
                            onPause: () => _lightTransfer?.pause(),
                            onCancel: _cancelLightVoice,
                            onDelete: (_ts?.light ?? false)
                                ? () => _delete('轻量语音', deleteTtsLight)
                                : null,
                          ),
                      ],
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Icon(
                            s.running ? Icons.circle : Icons.circle_outlined,
                            size: 10,
                            color: s.running
                                ? const Color(0xFF2E7D32)
                                : t.muted,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            s.running ? '引擎运行中' : '引擎未运行',
                            style: TextStyle(color: t.muted, fontSize: 12),
                          ),
                          const Spacer(),
                          if (s.running)
                            TextButton(
                              onPressed: () async {
                                await stopAi();
                                await _refresh();
                              },
                              child: const Text(
                                '停止',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                        ],
                      ),
                      const Divider(height: 32),
                      Row(
                        children: [
                          Expanded(
                            child: SelectableText(
                              s.dir,
                              style: TextStyle(color: t.muted, fontSize: 11),
                            ),
                          ),
                          if (Platform.isWindows)
                            TextButton(
                              onPressed: () => Process.run('explorer', [s.dir]),
                              child: const Text(
                                '打开目录',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  /// Deleting is the user's right, not a trap: say plainly what it costs, then
  /// do it. Everything here is re-downloadable.
  Future<void> _delete(String what, Future<void> Function() go) async {
    final t = widget.settings.theme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: t.raisedSurface,
        title: Text('删除$what？', style: TextStyle(color: t.text, fontSize: 16)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除', style: TextStyle(color: Color(0xFFB3574D))),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await go();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('删除失败：$e')));
      }
    }
    await _refresh();
  }

  static String _size(int bytes) {
    if (bytes <= 0) return '';
    final mb = bytes / (1024 * 1024);
    return mb >= 1024
        ? '${(mb / 1024).toStringAsFixed(1)} GB'
        : '${mb.round()} MB';
  }

  Widget _item(
    ReadingTheme t, {
    Key? key,
    required bool ok,
    required String title,
    required String subtitle,
    required double? progress,
    String? progressText,
    required String? error,
    required VoidCallback onDownload,
    String downloadLabel = '下载',
    String? actionLabel,
    VoidCallback? onAction,
    bool hasPendingDownload = false,
    VoidCallback? onPause,
    VoidCallback? onCancel,
    VoidCallback? onDelete,
    VoidCallback? onReinstall,
    VoidCallback? onRollback,
  }) {
    final progressLabel = progressText == '正在下载' && progress != null
        ? progress == 0
              ? '正在连接…'
              : '正在下载 · ${(progress * 100).round()}%'
        : progressText ??
              (progress == 0
                  ? '正在连接…'
                  : progress == null
                  ? null
                  : '${(progress * 100).round()}%');
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // The flower stands in for the icon while the bytes are coming
              // down, so the row itself is alive and not just the bar under it.
              if (progress != null)
                Bloom(color: t.muted, size: 20)
              else
                Icon(
                  ok ? Icons.check_circle : Icons.download_outlined,
                  size: 20,
                  color: ok ? const Color(0xFF2E7D32) : t.muted,
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: TextStyle(color: t.text, fontSize: 14)),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(color: t.muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
              if (!ok && progress == null) ...[
                FilledButton.tonal(
                  onPressed: onDownload,
                  child: Text(downloadLabel),
                ),
                if (hasPendingDownload && onCancel != null)
                  IconButton(
                    tooltip: context.tr('取消下载'),
                    onPressed: onCancel,
                    icon: const Icon(Icons.close),
                  ),
              ],
              if (ok &&
                  progress == null &&
                  onAction != null &&
                  actionLabel != null) ...[
                FilledButton.tonal(
                  onPressed: onAction,
                  child: Text(actionLabel),
                ),
                const SizedBox(width: 2),
              ],
              if (ok &&
                  progress == null &&
                  (onReinstall != null || onRollback != null))
                PopupMenuButton<String>(
                  tooltip: context.tr('管理版本'),
                  icon: Icon(Icons.more_horiz, size: 20, color: t.muted),
                  onSelected: (value) {
                    switch (value) {
                      case 'reinstall':
                        onReinstall?.call();
                        return;
                      case 'rollback':
                        onRollback?.call();
                        return;
                      case 'delete':
                        onDelete?.call();
                        return;
                      case 'cancelDownload':
                        onCancel?.call();
                        return;
                    }
                  },
                  itemBuilder: (_) => [
                    if (onReinstall != null)
                      PopupMenuItem(
                        value: 'reinstall',
                        child: Text(hasPendingDownload ? '继续下载' : '重新下载并校验'),
                      ),
                    if (hasPendingDownload && onCancel != null)
                      const PopupMenuItem(
                        value: 'cancelDownload',
                        child: Text('取消未完成下载'),
                      ),
                    if (onRollback != null)
                      const PopupMenuItem(
                        value: 'rollback',
                        child: Text('恢复旧版'),
                      ),
                    if (onDelete != null)
                      const PopupMenuItem(value: 'delete', child: Text('删除模型')),
                  ],
                )
              else if (ok && progress == null && onDelete != null)
                IconButton(
                  tooltip: context.tr('删除'),
                  icon: Icon(Icons.delete_outline, size: 20, color: t.muted),
                  onPressed: onDelete,
                ),
            ],
          ),
          if (progress != null) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                // 0 means the request is out but no bytes have landed: the
                // server has not told us the size yet, so the bar sweeps rather
                // than claiming 0%.
                value: progress == 0 ? null : progress,
                minHeight: 4,
                backgroundColor: t.muted.withValues(alpha: 0.12),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              progressLabel ?? '',
              style: TextStyle(color: t.muted, fontSize: 11),
            ),
            if (onPause != null || onCancel != null)
              Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  spacing: 4,
                  children: [
                    if (onPause != null)
                      TextButton(onPressed: onPause, child: const Text('暂停')),
                    if (onCancel != null)
                      TextButton(
                        onPressed: onCancel,
                        child: const Text('取消下载'),
                      ),
                  ],
                ),
              ),
          ],
          if (error != null) ...[
            const SizedBox(height: 6),
            Text(
              '下载失败：$error',
              style: const TextStyle(color: Color(0xFFB3574D), fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}
