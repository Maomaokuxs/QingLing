import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:mingcute_flutter/mingcute_static.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_file.dart';
import 'app_log.dart';
import 'cache_service.dart';
import 'loudness_service.dart';
import 'lyrics_service.dart';
import 'media_tags_service.dart';
import 'online/online_models.dart';
import 'online/online_service.dart';
import 'settings_service.dart';

/// 播放模式：顺序 / 随机 / 列表循环 / 单曲循环，点按轮换。
enum PlayMode { sequential, shuffle, repeatAll, repeatOne }

extension PlayModeLabel on PlayMode {
  String get label => switch (this) {
    PlayMode.sequential => '顺序播放',
    PlayMode.shuffle => '随机播放',
    PlayMode.repeatAll => '列表循环',
    PlayMode.repeatOne => '单曲循环',
  };

  /// 合一按钮图标下小字。
  String get shortLabel => switch (this) {
    PlayMode.sequential => '顺序',
    PlayMode.shuffle => '随机',
    PlayMode.repeatAll => '列表循环',
    PlayMode.repeatOne => '单曲循环',
  };

  PlayMode get next => switch (this) {
    PlayMode.sequential => PlayMode.shuffle,
    PlayMode.shuffle => PlayMode.repeatAll,
    PlayMode.repeatAll => PlayMode.repeatOne,
    PlayMode.repeatOne => PlayMode.sequential,
  };
}

/// 轻量播放器服务：just_audio 引擎 + audio_service 后台/通知栏。
///
/// 旧试听（audioplayers 10 秒预览）保留在旧主页里互不干扰；
/// 这里是曲库正式播放：队列、上一首/下一首、进度、模式切换，
/// 后台播放与通知栏控制走 audio_service 的媒体会话。
class PlayerService extends BaseAudioHandler with ChangeNotifier {
  PlayerService._() {
    _player.playbackEventStream.listen(
      _broadcastState,
      onError: _onPlaybackError,
    );
    _player.currentIndexStream.listen((i) {
      if (i != null && i >= 0 && i < _queue.length && i != _index) {
        final wasAfterCurrent = _sleepAfterCurrent;
        _index = i;
        _publishMediaItem(_queue[i]);
        _persistSoon();
        _applyLoudnessForCurrent();
        // 自动切到未解析的在线歌（占位静音源）：解析后换源续播，
        // 解析失败跳下一首不崩；顺带预取后面在线歌的直链。
        if (_queue[i].isOnline && !_isResolved(_queue[i])) {
          unawaited(_resolveCurrentAndPlay(i));
        }
        _prefetchOnline(i);
        if (wasAfterCurrent) {
          // 播完本首自动切下一首才停；手动跳歌（上一首远未播完）
          // 视为改主意，取消定时不打断新歌。
          final remaining = _sleepTrackDuration - _sleepTrackPosition;
          if (remaining <= const Duration(seconds: 3)) {
            _clearSleepTimer();
            unawaited(pause());
          } else {
            _clearSleepTimer();
          }
        }
      }
      notifyListeners();
    });
    // 当前曲真正播起来（ready）就清掉它的换源重试记录：
    // 这条直链已证明能播，后续断流按新一轮失败处理。
    _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.ready) {
        final c = current;
        if (c != null) {
          _sourceRetry.remove(c.path);
          // 真正播起来：连跳计数清零，点播标记完成使命。
          _consecutiveAutoFailures = 0;
          if (_userTappedPath == c.path) _userTappedPath = null;
          if (_failedPath == c.path) _failedPath = null;
        }
      }
    });
    SettingsService.loudnessNormalizationNotifier.addListener(
      _applyLoudnessForCurrent,
    );
    SettingsService.uninterruptedNotifier.addListener(_onUninterruptedChanged);
    _player.playerStateStream.listen((_) => notifyListeners());
    // 播放/暂停的每一次变化都重播通知栏状态：音频焦点被抢时
    // 引擎自己停下，只靠 playbackEventStream 广播会漏掉这次变化，
    // 通知栏还显示"播放中"与实际不同步。
    _player.playingStream.listen((_) {
      _broadcastState(_player.playbackEvent);
      notifyListeners();
    });
    unawaited(_setupAudioFocus());
    // 进度通知降频：positionStream 高频回调会让迷你条/列表行反复重建，
    // FLAC 播放时叠加液态玻璃与均衡器动画抢主线程，听感卡顿。
    _player.positionStream.listen((pos) {
      _sleepTrackPosition = pos;
      _sleepTrackDuration =
          _player.duration ?? Duration(milliseconds: current?.durationMs ?? 0);
      if ((pos - _lastNotifiedPosition).abs() >=
          const Duration(milliseconds: 400)) {
        _lastNotifiedPosition = pos;
        notifyListeners();
      }
      // 进度落盘节流：播放中最多每 5 秒写一次，暂停/切歌另有即时落盘。
      if (_player.playing &&
          DateTime.now().difference(_lastPersistAt) >=
              const Duration(seconds: 5)) {
        _persistSoon();
      }
    });
  }

  static PlayerService? _instance;
  static PlayerService get instance => _instance ??= PlayerService._();

  /// main 里 runApp 前调一次，注册媒体会话与通知渠道。
  static Future<void> init() async {
    _instance = await AudioService.init(
      builder: () => PlayerService._(),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.qingling.app.playback',
        androidNotificationChannelName: '清聆播放',
        androidNotificationIcon: 'drawable/ic_stat_music',
        androidNotificationOngoing: false,
        // 暂停不退出前台：避免 HyperOS 上反复 startForegroundService
        // 触发 ForegroundServiceDidNotStartInTime ANR 杀进程。
        androidStopForegroundOnPause: false,
      ),
    );
    await _instance!._restore();
  }

  // 中断与音频焦点自管（不被打断开关要能动态生效）：
  // 关 just_audio 自带的中断处理与会话激活，改走下方监听。
  final AudioPlayer _player = AudioPlayer(
    handleInterruptions: false,
    handleAudioSessionActivation: false,
  );
  AudioSession? _session;

  /// 被音频焦点打断暂停后，对方结束是否自动续播。
  bool _resumeAfterInterruption = false;

  bool get _uninterrupted => SettingsService.uninterruptedNotifier.value;

  Future<void> _setupAudioFocus() async {
    try {
      final session = await AudioSession.instance;
      _session = session;
      await session.configure(const AudioSessionConfiguration.music());
      session.interruptionEventStream.listen((event) {
        if (event.begin) {
          if (event.type == AudioInterruptionType.duck) return;
          // 不被打断：忽略焦点抢占，音乐照常播（与对方叠加）。
          if (_uninterrupted) return;
          if (_player.playing) {
            _resumeAfterInterruption = true;
            _intendedPlaying = false;
            unawaited(_player.pause());
            _broadcastState(_player.playbackEvent);
            _persistSoon();
            notifyListeners();
          }
        } else {
          if (event.type == AudioInterruptionType.pause &&
              _resumeAfterInterruption &&
              !_uninterrupted) {
            _resumeAfterInterruption = false;
            _intendedPlaying = true;
            unawaited(_playEngine());
          } else if (event.type == AudioInterruptionType.unknown) {
            // 永久失去焦点（对方开始长期播放）：不自动续播。
            _resumeAfterInterruption = false;
          }
        }
      });
      session.becomingNoisyEventStream.listen((_) {
        // 耳机拔出/蓝牙断开：无论不被打断开没开都暂停，防外放。
        if (_player.playing) {
          _resumeAfterInterruption = false;
          _intendedPlaying = false;
          unawaited(_player.pause());
          _broadcastState(_player.playbackEvent);
          _persistSoon();
          notifyListeners();
        }
      });
    } catch (e) {
      AppLog.warn('player audio focus setup failed', e);
    }
  }

  /// 开播前请求音频焦点；不被打断开时不请求，
  /// 不抢别人的、也不被别人抢（两边叠加播放）。
  Future<void> _requestFocus() async {
    if (_uninterrupted) return;
    try {
      final session = _session ??= await AudioSession.instance;
      await session.setActive(true);
    } catch (e) {
      AppLog.warn('player request focus failed', e);
    }
  }

  Future<void> _abandonFocus() async {
    try {
      final session = _session ??= await AudioSession.instance;
      await session.setActive(false);
    } catch (e) {
      AppLog.warn('player abandon focus failed', e);
    }
  }

  Future<void> _playEngine() async {
    await _requestFocus();
    await _player.play();
  }

  /// 不被打断开关切换时即时生效：开→释放焦点不再被抢；
  /// 关→正在播就重新请求焦点，恢复系统惯例。
  void _onUninterruptedChanged() {
    if (_uninterrupted) {
      _resumeAfterInterruption = false;
      unawaited(_abandonFocus());
    } else if (_player.playing) {
      unawaited(_requestFocus());
    }
  }

  List<SongFile> _queue = const [];
  int _index = -1;
  PlayMode _mode = PlayMode.sequential;
  bool _intendedPlaying = false;

  /// 用户亲手点播的当前曲 path：它失败时停在该曲提示、
  /// 不连跳（用户点的就是这首，跳走等于没播）。播起来
  /// （ready）或用户改点别的歌后清除/更换。
  String? _userTappedPath;

  /// 当前曲播放失败的内部标记：值为失败曲 path，播起来/
  /// 改点别的歌即清除。失败呈现走原有提示，不进底栏副标题。
  String? _failedPath;

  /// 前台解析/换源进行中计数：点播起播、跳播、恢复播放、
  /// 直链失败换源都算；后台预取后面歌曲不算，免得正常
  /// 播放时底栏进度条无故变波浪。界面据此把简约播放器
  /// 进度条切成波浪流动，成功/失败都恢复直条。
  int _foregroundResolving = 0;
  bool get resolving => _foregroundResolving > 0;

  Future<T> _trackResolving<T>(Future<T> Function() run) async {
    _foregroundResolving++;
    notifyListeners();
    try {
      return await run();
    } finally {
      _foregroundResolving--;
      notifyListeners();
    }
  }

  /// 自动续播连续失败首数：失败跳下一首找能播的，但
  /// 连跳封顶，免得整队快速刷完、提示被逐首刷掉。
  int _consecutiveAutoFailures = 0;
  Duration _lastNotifiedPosition = Duration.zero;

  // 睡眠定时：到时暂停；或播完本首暂停。进程在后台/锁屏时
  // 前台服务保活，Timer 照常触发。
  Timer? _sleepTimer;
  Timer? _sleepTicker;
  DateTime? _sleepEndsAt;
  bool _sleepAfterCurrent = false;
  Duration _sleepTrackPosition = Duration.zero;
  Duration _sleepTrackDuration = Duration.zero;

  // 响度标准化当前已应用增益与音量渐变代次（防旧渐变覆盖新歌）。
  double? _appliedGainDb;
  int _volumeFadeGen = 0;

  List<SongFile> get songs => _queue;
  int get index => _index;
  PlayMode get mode => _mode;
  SongFile? get current =>
      (_index >= 0 && _index < _queue.length) ? _queue[_index] : null;
  bool get playing => _player.playing;
  Duration get position => _player.position;
  Duration get duration =>
      _player.duration ?? Duration(milliseconds: current?.durationMs ?? 0);
  Stream<Duration> get positionStream => _player.positionStream;

  /// 睡眠定时结束时刻；播完本首模式或未设定时为 null。
  DateTime? get sleepEndsAt => _sleepEndsAt;
  bool get sleepAfterCurrent => _sleepAfterCurrent;
  bool get sleepTimerActive => _sleepEndsAt != null || _sleepAfterCurrent;
  Duration? get sleepRemaining {
    final end = _sleepEndsAt;
    if (end == null) return null;
    final left = end.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  /// 设定睡眠定时：[after] 后暂停；[afterCurrent] 播完本首暂停；
  /// 两者都空即取消。
  void setSleepTimer({Duration? after, bool afterCurrent = false}) {
    _clearSleepTimer();
    if (afterCurrent) {
      _sleepAfterCurrent = true;
      _sleepTrackPosition = _player.position;
      _sleepTrackDuration = duration;
    } else if (after != null && after > Duration.zero) {
      _sleepEndsAt = DateTime.now().add(after);
      _sleepTimer = Timer(after, () {
        _clearSleepTimer();
        unawaited(pause());
        notifyListeners();
      });
      _sleepTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        notifyListeners();
      });
    }
    notifyListeners();
  }

  void cancelSleepTimer() {
    _clearSleepTimer();
    notifyListeners();
  }

  void _clearSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTicker?.cancel();
    _sleepTimer = null;
    _sleepTicker = null;
    _sleepEndsAt = null;
    _sleepAfterCurrent = false;
  }

  /// 响度标准化：按当前歌增益渐变音量，并预取下一首。
  /// 关闭时恢复满音量。分析未就绪先用基准音量，好了再渐变，
  /// 切歌不爆音。
  void _applyLoudnessForCurrent() {
    final song = current;
    // 在线歌不做响度分析（无本地文件），恢复满音量。
    if (song != null && song.isOnline) {
      _appliedGainDb = null;
      _fadeVolumeTo(1.0);
      return;
    }
    if (!SettingsService.loudnessNormalizationNotifier.value) {
      _appliedGainDb = null;
      _fadeVolumeTo(1.0);
      return;
    }
    if (song == null) return;
    final next = _index + 1 < _queue.length ? _queue[_index + 1] : null;
    LoudnessService.prefetch(next);
    final cached = LoudnessService.cachedGain(song);
    if (cached != null) {
      _appliedGainDb = cached;
      _fadeVolumeTo(LoudnessService.volumeForGain(cached));
      return;
    }
    _fadeVolumeTo(LoudnessService.baseVolume);
    unawaited(
      LoudnessService.gainForSong(song).then((gain) {
        if (gain == null || current?.path != song.path) return;
        if (!SettingsService.loudnessNormalizationNotifier.value) return;
        _appliedGainDb = gain;
        _fadeVolumeTo(LoudnessService.volumeForGain(gain));
      }),
    );
  }

  double? get appliedGainDb => _appliedGainDb;

  void _fadeVolumeTo(double target) {
    final gen = ++_volumeFadeGen;
    final from = _player.volume;
    if ((from - target).abs() < 0.01) {
      unawaited(_player.setVolume(target));
      return;
    }
    const steps = 12;
    var step = 0;
    Timer.periodic(const Duration(milliseconds: 50), (timer) {
      if (gen != _volumeFadeGen) {
        timer.cancel();
        return;
      }
      step++;
      final v = from + (target - from) * (step / steps);
      unawaited(_player.setVolume(v.clamp(0.0, 1.0).toDouble()));
      if (step >= steps) timer.cancel();
    });
  }

  static const _stateKey = 'playback_state_v1';
  DateTime _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _restoring = false;

  /// 播放状态编码：队列全量（歌曲 JSON）、当前索引、进度、模式。
  static Map<String, dynamic> encodePlaybackState({
    required List<SongFile> queue,
    required int index,
    required Duration position,
    required PlayMode mode,
  }) => {
    'queue': [for (final s in queue) s.toJson()],
    'index': index,
    'positionMs': position.inMilliseconds,
    'mode': mode.name,
  };

  /// 解码落盘状态；损坏/空队列返回 null，模式未知回退顺序，
  /// 索引与进度钳制到合法范围（贴近结尾视为已播完、从头恢复）。
  static ({List<SongFile> queue, int index, Duration position, PlayMode mode})?
  decodePlaybackState(Object? raw) {
    try {
      if (raw is! String || raw.isEmpty) return null;
      final j = jsonDecode(raw);
      if (j is! Map<String, dynamic>) return null;
      final queue = <SongFile>[
        for (final e in (j['queue'] as List? ?? const []))
          if (e is Map<String, dynamic>) SongFile.fromJson(e),
      ];
      if (queue.isEmpty) return null;
      final index = ((j['index'] as num?)?.toInt() ?? 0).clamp(
        0,
        queue.length - 1,
      );
      var positionMs = ((j['positionMs'] as num?)?.toInt() ?? 0).clamp(
        0,
        1 << 62,
      );
      final durMs = queue[index].durationMs;
      if (durMs > 0 && positionMs >= durMs - 500) positionMs = 0;
      final mode = PlayMode.values.firstWhere(
        (m) => m.name == j['mode'],
        orElse: () => PlayMode.sequential,
      );
      return (
        queue: queue,
        index: index,
        position: Duration(milliseconds: positionMs),
        mode: mode,
      );
    } catch (_) {
      return null;
    }
  }

  /// 落盘当前队列/当前歌/进度/模式；队列空则清掉旧状态。
  Future<void> persistNow() async {
    if (_restoring) return;
    _lastPersistAt = DateTime.now();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_queue.isEmpty || current == null) {
        await prefs.remove(_stateKey);
        return;
      }
      await prefs.setString(
        _stateKey,
        jsonEncode(
          encodePlaybackState(
            queue: _queue,
            index: _index,
            position: _player.position,
            mode: _mode,
          ),
        ),
      );
    } catch (e) {
      AppLog.warn('player persist failed', e);
    }
  }

  void _persistSoon() => unawaited(persistNow());

  /// 启动恢复上次队列/当前歌/进度/模式，停在暂停态不自动播；
  /// 文件已不存在的曲目剔除，当前歌被剔则指向顶上来的下一首从头。
  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = decodePlaybackState(prefs.getString(_stateKey));
      if (saved == null) return;
      final existing = <bool>[
        // 在线歌不查本地文件，音源失效也不剔除，播放时再解析。
        for (final s in saved.queue) s.isOnline || await File(s.path).exists(),
      ];
      final queue = <SongFile>[
        for (var i = 0; i < saved.queue.length; i++)
          if (existing[i]) saved.queue[i],
      ];
      if (queue.isEmpty) {
        await prefs.remove(_stateKey);
        return;
      }
      final currentKept = existing[saved.index];
      final index = existing
          .take(saved.index)
          .where((e) => e)
          .length
          .clamp(0, queue.length - 1);
      _restoring = true;
      _queue = List.unmodifiable(queue);
      _index = index;
      _mode = saved.mode;
      _intendedPlaying = false;
      _publishMediaItem(current!);
      // 恢复不加载在线直链（可能已过期/网络慢，会卡住启动白屏）：
      // 在线歌先占位，点播放时再解析。整段加超时兜底。
      await _player
          .setAudioSources(
            [for (final s in queue) _sourceOf(s, forRestore: true)],
            initialIndex: _index,
            initialPosition: currentKept ? saved.position : Duration.zero,
          )
          .timeout(
            const Duration(seconds: 8),
            onTimeout: () {
              AppLog.event('player', 'restore_timeout');
              return null;
            },
          );
      await _applyMode();
      await _player.pause();
      _restoring = false;
      notifyListeners();
      AppLog.info(
        'player restored index=$_index queue=${queue.length} '
        'posMs=${_player.position.inMilliseconds} mode=${_mode.name}',
      );
      // 剔除过失效曲目时把清理后的队列写回。
      if (queue.length != saved.queue.length) _persistSoon();
    } catch (e) {
      _restoring = false;
      AppLog.warn('player restore failed', e);
    }
  }

  MediaItem _mediaItemOf(SongFile s, {Uri? artUri}) {
    // lyricInfo：歌词缓存命中直接带进 extras（audio_service 写进
    // MediaMetadata extras，HyperLyric 读它上超级岛）；未命中先
    // 发无歌词版，_attachLyrics 加载完再补发，不阻塞切歌。
    final cached = LyricsService.cached(s);
    final lyricInfo = cached == null ? null : buildLyricInfoJson(s, cached);
    return MediaItem(
      id: s.path,
      title: s.title.isEmpty ? s.displayName : s.title,
      artist: s.artist.isEmpty ? null : s.artist,
      album: s.album.isEmpty ? null : s.album,
      duration: Duration(milliseconds: s.durationMs),
      artUri: artUri,
      extras: lyricInfo == null ? null : {'lyricInfo': lyricInfo},
    );
  }

  /// 广播当前曲目到媒体会话/通知栏：先发无封面版不阻塞切歌，
  /// 封面字节异步落缓存文件后带 file Uri 补发（audio_service
  /// 原生层 decodeFile 读图）；切歌后旧封面结果丢弃不串歌。
  Uri? _placeholderUri;
  Future<Uri?>? _placeholderFuture;

  /// 通知栏无封面占位 A：浅灰底深灰音符位图，生成一次落缓存复用。
  Future<Uri?> _placeholderCoverUri() {
    if (_placeholderUri != null) return Future.value(_placeholderUri);
    return _placeholderFuture ??= () async {
      try {
        final dir = await CacheService.cacheDir();
        final coverDir = Directory('${dir.path}/notification_cover');
        if (!await coverDir.exists()) await coverDir.create(recursive: true);
        final file = File('${coverDir.path}/placeholder_a.png');
        if (!await file.exists()) {
          const size = 512.0;
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder);
          canvas.drawRect(
            const ui.Rect.fromLTWH(0, 0, size, size),
            ui.Paint()..color = const ui.Color(0xFFEDF1F4),
          );
          const icon = MingCuteFilledConst.music;
          final painter = TextPainter(
            text: TextSpan(
              text: String.fromCharCode(icon.codePoint),
              style: TextStyle(
                fontSize: size * 0.42,
                fontFamily: icon.fontFamily,
                package: icon.fontPackage,
                color: const ui.Color(0xFF6D7D8B),
              ),
            ),
            textDirection: ui.TextDirection.ltr,
          )..layout();
          painter.paint(
            canvas,
            ui.Offset((size - painter.width) / 2, (size - painter.height) / 2),
          );
          final image = await recorder.endRecording().toImage(512, 512);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          if (data == null) return null;
          await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
        }
        return _placeholderUri = file.uri;
      } catch (e) {
        AppLog.warn('player placeholder cover failed', e);
        return null;
      }
    }();
  }

  void _publishMediaItem(SongFile s) {
    // 先发占位 A（已生成时）不阻塞切歌，真封面异步补发替换。
    mediaItem.add(_mediaItemOf(s, artUri: _placeholderUri));
    unawaited(_attachCover(s));
    unawaited(_attachLyrics(s));
  }

  /// 歌词未缓存时异步加载，完成后仍是当前歌才补发带 lyricInfo
  /// 的媒体项（保留已补发的封面 Uri），切歌后旧结果丢弃不串歌。
  Future<void> _attachLyrics(SongFile s) async {
    if (LyricsService.cached(s) != null) return;
    try {
      final lines = await LyricsService.load(s);
      if (current?.path != s.path) return;
      if (buildLyricInfoJson(s, lines) == null) return;
      mediaItem.add(_mediaItemOf(s, artUri: mediaItem.value?.artUri));
    } catch (e) {
      AppLog.warn('player lyrics attach failed', e);
    }
  }

  Future<void> _attachCover(SongFile s) async {
    try {
      // 在线歌封面走 artworkUrl 下载落缓存，与本地同口径补发。
      final bytes = s.isOnline
          ? await OnlineService.coverBytes(s.artworkUrl)
          : await CoverArtService.load(
              s.id,
              s.path,
              s.sizeBytes,
              mtime: s.dateModified,
            );
      if (bytes == null || bytes.isEmpty) {
        final uri = await _placeholderCoverUri();
        if (uri != null && current?.path == s.path) {
          mediaItem.add(_mediaItemOf(s, artUri: uri));
        }
        return;
      }
      final dir = await CacheService.cacheDir();
      final coverDir = Directory('${dir.path}/notification_cover');
      if (!await coverDir.exists()) await coverDir.create(recursive: true);
      final file = File(
        '${coverDir.path}/${s.isOnline ? s.path.hashCode.abs() : s.id}_${s.sizeBytes}.jpg',
      );
      if (!await file.exists() || await file.length() != bytes.length) {
        await file.writeAsBytes(bytes, flush: true);
      }
      if (current?.path != s.path) return;
      mediaItem.add(_mediaItemOf(s, artUri: file.uri));
    } catch (e) {
      AppLog.warn('player cover attach failed', e);
    }
  }

  ProcessingState? _lastLoggedState;

  void _broadcastState(PlaybackEvent event) {
    // 播放日志：状态变化/播完/解码错误落 app.log（诊断导出可见），
    // 只记格式/时长/位置/错误码，不记路径与歌名。
    if (event.processingState != _lastLoggedState) {
      _lastLoggedState = event.processingState;
      AppLog.info(
        'player state=${event.processingState.name} '
        'index=$_index posMs=${event.updatePosition.inMilliseconds} '
        'durMs=${event.duration?.inMilliseconds} '
        'fmt=${current?.extension} playing=$_intendedPlaying',
      );
    }
    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          // 左模式（点按轮换顺序/随机/列表循环/单曲循环，图标随模式变）、
          // 中间上/播/下、右关闭（停播并收起通知栏）。
          MediaControl(
            androidIcon: switch (_mode) {
              PlayMode.sequential => 'drawable/ic_stat_mode_sequential',
              PlayMode.shuffle => 'drawable/ic_stat_mode_shuffle',
              PlayMode.repeatAll => 'drawable/ic_stat_mode_repeat',
              PlayMode.repeatOne => 'drawable/ic_stat_mode_repeat_one',
            },
            label: _mode.label,
            action: MediaAction.custom,
            customAction: const CustomMediaAction(name: 'cycle_mode'),
          ),
          MediaControl.skipToPrevious,
          if (_player.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
          const MediaControl(
            androidIcon: 'drawable/ic_stat_close',
            label: '关闭',
            action: MediaAction.stop,
          ),
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [1, 2, 3],
        processingState: switch (_player.processingState) {
          ProcessingState.idle => AudioProcessingState.idle,
          ProcessingState.loading => AudioProcessingState.loading,
          ProcessingState.buffering => AudioProcessingState.buffering,
          ProcessingState.ready => AudioProcessingState.ready,
          ProcessingState.completed => AudioProcessingState.completed,
        },
        playing:
            _intendedPlaying &&
            (_player.playing ||
                _player.processingState == ProcessingState.loading ||
                _player.processingState == ProcessingState.buffering) &&
            _player.processingState != ProcessingState.completed,
        // 切歌 loading/buffering 期间 just_audio playing 短暂变 false，
        // 若如实广播，audio_service 会退出再进入前台服务，
        // HyperOS 上该循环触发 ANR 杀进程；这段按意图广播。
        // ready 后以实际为准：音频焦点被抢引擎停下时，
        // 通知栏必须同步显示暂停，不能还报播放中。
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: _index,
      ),
    );
  }

  // ---- 在线歌曲播放源 ----
  // 队列里在线歌先占位静音源（时长对齐），解析出直链后
  // 原位换源；起播/跳播的那首同步解析，后面的预取解析。
  // 音源被删/停用/直链过期都只影响该曲：跳过不崩。

  bool _isResolved(SongFile s) =>
      s.onlineUrl != null &&
      s.onlineUrl!.isNotEmpty &&
      DateTime.now().millisecondsSinceEpoch - s.onlineUrlAtMs <
          OnlineService.mediaUrlTtl.inMilliseconds;

  AudioSource _sourceOf(SongFile s, {bool forRestore = false}) {
    if (!s.isOnline) return AudioSource.file(s.path);
    if (!forRestore && _isResolved(s)) {
      return AudioSource.uri(Uri.parse(s.onlineUrl!), headers: s.onlineHeaders);
    }
    return SilenceAudioSource(
      duration: Duration(
        milliseconds: s.durationMs > 0 ? s.durationMs : 180000,
      ),
    );
  }

  /// 播放失败提示（全换源失败才发）：界面监听弹提示条，
  /// seq 递增保证同一文案连发也触发。
  final playbackErrorNotifier = ValueNotifier<({int seq, String message})?>(
    null,
  );
  int _playbackErrorSeq = 0;

  /// 在线歌直链失败的重试记录（按歌曲 path）：已试链接
  /// 集合 + 已重解析次数 + 处理中防重入。
  final _sourceRetry =
      <String, ({Set<String> tried, int reResolves, bool handling})>{};

  /// 直链失败后的下一步（纯逻辑可测）：升级的 https 先
  /// 回退原 http 试一次；否则排除已试链接换源重解析，
  /// 上限 [maxReResolves] 次；再失败放弃并提示。
  static const maxReResolves = 2;
  static ({String? retryUrl, bool reResolve}) planSourceRetry({
    required String failedUrl,
    required bool upgraded,
    required Set<String> triedUrls,
    required int reResolveAttempts,
  }) {
    if (upgraded && failedUrl.toLowerCase().startsWith('https://')) {
      final http = downgradeMediaUrl(failedUrl);
      if (!triedUrls.contains(http)) {
        return (retryUrl: http, reResolve: false);
      }
    }
    if (reResolveAttempts < maxReResolves) {
      return (retryUrl: null, reResolve: true);
    }
    return (retryUrl: null, reResolve: false);
  }

  /// 引擎报错入口：在线歌的 Source error（code 0 =
  /// TYPE_SOURCE，明文被拦/直链失效/网络断都在这类）
  /// 不直接判死——失效该直链缓存，自动回退原链接或
  /// 换下一个来源重新解析再播，全失败才提示并跳下一首。
  /// 本地歌与解码类错误保持原日志行为。
  void _onPlaybackError(Object e) {
    final song = current;
    final isSourceError = e is PlayerException && e.code == 0;
    if (!isSourceError || song == null || !song.isOnline) {
      AppLog.warn(
        'player decoder error fmt=${song?.extension} '
        'posMs=${_player.position.inMilliseconds}',
        e,
      );
      return;
    }
    final failedUrl = song.onlineUrl ?? '';
    final state =
        _sourceRetry[song.path] ??
        (tried: <String>{}, reResolves: 0, handling: false);
    if (state.handling) return;
    final tried = {...state.tried, if (failedUrl.isNotEmpty) failedUrl};
    AppLog.event(
      'player',
      'playback_source_error',
      fields: {
        'host': Uri.tryParse(failedUrl)?.host ?? '',
        'source': song.sourceName ?? '',
        'code': e.code,
        'reResolves': state.reResolves,
      },
      warn: true,
    );
    _sourceRetry[song.path] = (
      tried: tried,
      reResolves: state.reResolves,
      handling: true,
    );
    unawaited(_trackResolving(() => _retryAfterSourceError(song, failedUrl)));
  }

  Future<void> _retryAfterSourceError(SongFile song, String failedUrl) async {
    final index = _index;
    final position = _player.position;
    try {
      final state = _sourceRetry[song.path]!;
      final plan = planSourceRetry(
        failedUrl: failedUrl,
        upgraded: song.onlineUrlUpgraded,
        triedUrls: state.tried,
        reResolveAttempts: state.reResolves,
      );
      if (plan.retryUrl != null) {
        // 升级的 https 播不了：回退原 http 直链（明文
        // 兜底已放行），不换源、不重新解析。
        song.onlineUrl = plan.retryUrl;
        song.onlineUrlUpgraded = false;
        song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
        _sourceRetry[song.path] = (
          tried: {...state.tried, plan.retryUrl!},
          reResolves: state.reResolves,
          handling: false,
        );
        await _swapAndResume(index, song, position);
        return;
      }
      if (plan.reResolve) {
        // 失效直链缓存，排除已试链接换下一个来源重解析
        // （竞速候选里同链接自动落败、下一个接手）。
        song.onlineUrl = null;
        song.onlineHeaders = null;
        song.onlineUrlAtMs = 0;
        song.onlineUrlUpgraded = false;
        _sourceRetry[song.path] = (
          tried: state.tried,
          reResolves: state.reResolves + 1,
          handling: false,
        );
        await OnlineService.resolveMedia(
          song,
          force: true,
          excludeUrls: state.tried,
        );
        await _swapAndResume(index, song, position);
        return;
      }
      await _giveUpSourceError(index, song);
    } catch (err) {
      AppLog.warn(
        'player source retry failed source=${song.sourceName}',
        err is OnlineException ? err.message : err,
      );
      await _giveUpSourceError(index, song);
    } finally {
      final s = _sourceRetry[song.path];
      if (s != null && s.handling) {
        _sourceRetry[song.path] = (
          tried: s.tried,
          reResolves: s.reResolves,
          handling: false,
        );
      }
    }
  }

  /// 换源后原位换播放源并续播（位置尽量接上失败前）。
  Future<void> _swapAndResume(
    int index,
    SongFile song,
    Duration position,
  ) async {
    if (_index != index || current?.path != song.path) return;
    await _player.removeAudioSourceAt(index);
    await _player.insertAudioSource(index, _sourceOf(song));
    _persistSoon();
    await _player.seek(position, index: index);
    if (_intendedPlaying) await _playEngine();
    notifyListeners();
  }

  /// 自动续播最多连跳首数：连失败这么多首仍跳下一首
  /// 找能播的，再失败停下提示，不整队刷完。
  static const maxConsecutiveAutoSkips = 3;

  /// 失败后是否跳下一首（纯逻辑可测）：用户点播的歌
  /// 永远不跳（停在该曲提示）；自动续播在连跳上限内
  /// 且有下一首才跳。consecutiveFailures 为含本首在内
  /// 的连续失败首数。
  static bool shouldSkipAfterFailure({
    required bool userTapped,
    required int consecutiveFailures,
    required bool hasNext,
  }) {
    if (userTapped || !hasNext) return false;
    return consecutiveFailures <= maxConsecutiveAutoSkips;
  }

  void _notifyPlaybackError(String message) {
    playbackErrorNotifier.value = (seq: ++_playbackErrorSeq, message: message);
  }

  /// 单曲播放失败统一收尾（解析失败/直链换源全失败）：
  /// 点播的歌停在该曲明确提示；自动续播连跳封顶，
  /// 跳的过程中不逐首弹提示（免得被刷掉看不见），
  /// 停下时才提示一次。
  Future<void> _handleTrackFailure(
    int index,
    SongFile song, {
    String message = '这首歌暂时无法播放，已尝试更换来源',
  }) async {
    if (_index != index || current?.path != song.path) return;
    final userTapped = _userTappedPath == song.path;
    if (!userTapped) _consecutiveAutoFailures++;
    final hasNext = index + 1 < _queue.length;
    AppLog.event(
      'player',
      'track_failure',
      fields: {
        'userTapped': userTapped,
        'consecutive': _consecutiveAutoFailures,
        'hasNext': hasNext,
      },
      warn: true,
    );
    if (_intendedPlaying &&
        shouldSkipAfterFailure(
          userTapped: userTapped,
          consecutiveFailures: _consecutiveAutoFailures,
          hasNext: hasNext,
        )) {
      await jumpTo(index + 1, userInitiated: false);
      return;
    }
    _failedPath = song.path;
    _notifyPlaybackError(
      !userTapped && _consecutiveAutoFailures > 1 ? '连续多首无法播放，已停下' : message,
    );
    _intendedPlaying = false;
    try {
      await _player.pause();
    } catch (_) {}
    notifyListeners();
  }

  /// 换源全失败：走统一收尾（点播停曲/自动连跳封顶）。
  Future<void> _giveUpSourceError(int index, SongFile song) async {
    _sourceRetry.remove(song.path);
    song.onlineUrl = null;
    song.onlineHeaders = null;
    song.onlineUrlAtMs = 0;
    song.onlineUrlUpgraded = false;
    await _handleTrackFailure(index, song);
  }

  final _resolving = <String, Future<bool>>{};

  /// 解析第 [i] 首在线歌并原位换源；队列已变/解析失败返回
  /// false。换源期间引擎索引可能抖动，调用方负责 seek 纠正。
  Future<bool> _resolveAndSwap(int i) {
    if (i < 0 || i >= _queue.length) return Future.value(false);
    final song = _queue[i];
    if (!song.isOnline) return Future.value(true);
    if (_isResolved(song)) return Future.value(true);
    return _resolving.putIfAbsent(song.path, () async {
      try {
        await OnlineService.resolveMedia(song);
        final at = _queue.indexWhere((s) => s.path == song.path);
        if (at < 0) return false;
        await _player.removeAudioSourceAt(at);
        await _player.insertAudioSource(at, _sourceOf(song));
        _persistSoon();
        return true;
      } catch (e) {
        AppLog.warn(
          'player online resolve failed source=${song.sourceName}',
          e is OnlineException ? e.message : e,
        );
        return false;
      } finally {
        _resolving.remove(song.path);
      }
    });
  }

  /// 自动切到未解析在线歌时补解析续播；失败跳下一首。
  Future<void> _resolveCurrentAndPlay(int i) async {
    final ok = await _trackResolving(() => _resolveAndSwap(i));
    if (_index != i) return;
    if (!ok) {
      // 自动切过来的歌解析失败：统一收尾，连跳封顶。
      await _handleTrackFailure(i, _queue[i], message: '这首歌暂时无法播放');
      return;
    }
    try {
      await _player.seek(Duration.zero, index: i);
      if (_intendedPlaying) await _playEngine();
    } catch (e) {
      AppLog.warn('player online resume failed', e);
    }
    notifyListeners();
  }

  /// 预取当前之后两首在线歌的直链并换源，切歌不等待。
  void _prefetchOnline(int from) {
    for (var i = from + 1; i <= from + 2 && i < _queue.length; i++) {
      final song = _queue[i];
      if (song.isOnline && !_isResolved(song)) {
        unawaited(_resolveAndSwap(i));
      }
    }
  }

  /// 以 [songs] 为队列从第 [start] 首开始播。
  Future<void> playQueue(List<SongFile> songs, int start) async {
    if (songs.isEmpty) return;
    _intendedPlaying = true;
    // 用户点播即新一轮：清换源记录与连跳计数，标记
    // 点播曲——它失败停在该曲，不连跳整队。
    _consecutiveAutoFailures = 0;
    _failedPath = null;
    _userTappedPath = songs[start.clamp(0, songs.length - 1)].path;
    _sourceRetry.remove(songs[start.clamp(0, songs.length - 1)].path);
    _queue = List.unmodifiable(songs);
    _index = start.clamp(0, songs.length - 1);
    try {
      _publishMediaItem(current!);
      // 起播的在线歌先解析直链再设源，不让用户先听占位静音；
      // 其余在线歌占位 + 预取，整队不逐首等解析。
      if (current!.isOnline && !_isResolved(current!)) {
        await _trackResolving(() => OnlineService.resolveMedia(current!));
      }
      // 先关/开随机再设源：上一队列的随机序不能带进新队列，
      // 顺序模式下队列就是列表原序、下一首即列表下一首。
      await _applyMode();
      await _player.setAudioSources([
        for (final s in songs) _sourceOf(s),
      ], initialIndex: _index);
      _prefetchOnline(_index);
      await _applyMode();
      AppLog.event(
        'player',
        'queue_build',
        fields: {
          'count': songs.length,
          'start': _index,
          'mode': _mode.name,
          'online': songs.where((e) => e.isOnline).length,
        },
      );
      _applyLoudnessForCurrent();
      notifyListeners();
      AppLog.info(
        'player start index=$_index queue=${songs.length} fmt=${current?.extension} durMs=${current?.durationMs}',
      );
      _persistSoon();
      await _playEngine();
    } catch (e) {
      AppLog.warn('player playQueue failed', e);
      // 点播曲解析失败：停在该曲提示，不连跳、也不再
      // 抛给界面重复提示。队列已指向该曲，用户可重试
      // 或手动下一首。非解析类异常保持原样抛出。
      final c = current;
      if (c != null && c.isOnline && !_isResolved(c)) {
        _failedPath = c.path;
        _notifyPlaybackError(e is OnlineException ? e.message : '这首歌暂时无法播放');
        _intendedPlaying = false;
        notifyListeners();
        return;
      }
      rethrow;
    }
  }

  /// 顺序类模式的下一首索引：严格按队列（即列表）顺序，
  /// 不受引擎随机序残留影响；末尾顺序停住返回 null，
  /// 列表循环回第一首。随机/单曲返回 null 走引擎。
  static int? sequentialNextIndex({
    required PlayMode mode,
    required int current,
    required int length,
  }) {
    if (length <= 0 || current < 0) return null;
    return switch (mode) {
      PlayMode.sequential => current + 1 < length ? current + 1 : null,
      PlayMode.repeatAll => (current + 1) % length,
      _ => null,
    };
  }

  static int? sequentialPrevIndex({
    required PlayMode mode,
    required int current,
    required int length,
  }) {
    if (length <= 0 || current < 0) return null;
    return switch (mode) {
      PlayMode.sequential => current - 1 >= 0 ? current - 1 : null,
      PlayMode.repeatAll => (current - 1 + length) % length,
      _ => null,
    };
  }

  /// 模式→just_audio 循环方式。顺序/随机播到队列末尾停住，
  /// 列表循环整队 LoopMode.all，单曲循环 LoopMode.one。
  static LoopMode loopModeFor(PlayMode mode) => switch (mode) {
    PlayMode.repeatOne => LoopMode.one,
    PlayMode.repeatAll => LoopMode.all,
    _ => LoopMode.off,
  };

  Future<void> _applyMode() async {
    await _player.setShuffleModeEnabled(_mode == PlayMode.shuffle);
    await _player.setLoopMode(loopModeFor(_mode));
  }

  Future<void> cycleMode() async {
    _mode = _mode.next;
    await _applyMode();
    _persistSoon();
    notifyListeners();
    if (current != null) _broadcastState(_player.playbackEvent);
  }

  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == 'cycle_mode') await cycleMode();
  }

  Future<void> setMode(PlayMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    await _applyMode();
    _persistSoon();
    notifyListeners();
    if (current != null) _broadcastState(_player.playbackEvent);
  }

  /// 删除歌曲后同步播放队列：被删的从队列剔除；正在播的被删则
  /// 停播并指向下一首（不自动播），队列空则清空当前曲目。
  Future<void> removePaths(Set<String> paths) async {
    if (_queue.isEmpty || paths.isEmpty) return;
    final removedIdx = <int>[
      for (var i = 0; i < _queue.length; i++)
        if (paths.contains(_queue[i].path)) i,
    ];
    if (removedIdx.isEmpty) return;
    final curRemoved = removedIdx.contains(_index);
    final removedBeforeCur = removedIdx.where((i) => i < _index).length;
    try {
      for (final i in removedIdx.reversed) {
        await _player.removeAudioSourceAt(i);
      }
    } catch (e) {
      AppLog.warn('player removePaths failed', e);
    }
    _queue = List.unmodifiable(
      _queue.where((s) => !paths.contains(s.path)).toList(),
    );
    if (_queue.isEmpty) {
      _index = -1;
      _intendedPlaying = false;
      try {
        await _player.stop();
      } catch (_) {}
      mediaItem.add(null);
    } else if (curRemoved) {
      _index = (_index - removedBeforeCur).clamp(0, _queue.length - 1);
      _intendedPlaying = false;
      try {
        await _player.pause();
        await _player.seek(Duration.zero, index: _index);
      } catch (_) {}
      _publishMediaItem(_queue[_index]);
    } else {
      _index -= removedBeforeCur;
    }
    _persistSoon();
    notifyListeners();
  }

  // ---- 播放队列操作（队列弹层）----
  // 本地队列与当前索引先同步更新并通知（拖拽/左滑手势要求数据
  // 立即变更），再把同一操作下发 just_audio 引擎，两边始终同序。

  /// 队列内移动后当前索引落点：移动的正是当前曲跟随它，
  /// 跨过当前曲时当前索引反向挪一位，其余不变。
  static int indexAfterMove({
    required int current,
    required int from,
    required int to,
  }) {
    if (from == current) return to;
    if (from < current && to >= current) return current - 1;
    if (from > current && to <= current) return current + 1;
    return current;
  }

  /// 队列内移除后当前索引落点：队列空返回 -1；移除当前曲时
  /// 指向顶上来的下一首（移除的是末尾则指向新的末尾），
  /// 移除当前曲之前的曲目时索引前移一位。
  static int indexAfterRemove({
    required int current,
    required int removed,
    required int newLength,
  }) {
    if (newLength <= 0) return -1;
    if (removed < current) return current - 1;
    if (removed == current) return removed.clamp(0, newLength - 1);
    return current;
  }

  /// 「设为下一首」的目标落点：当前曲与已是下一首返回 null
  /// 表示无须移动；其余返回移动后的最终索引（当前曲之后一位）。
  static int? playNextTarget({required int current, required int from}) {
    if (current < 0 || from == current || from == current + 1) return null;
    // 从当前曲之前挪走时当前索引先前移一位，落点随之少一。
    return from < current ? current : current + 1;
  }

  /// 搜索点歌的落点：当前曲之后一位；队列空为 0。
  static int insertAfterCurrentTarget({
    required int current,
    required int length,
  }) => length <= 0 ? 0 : (current + 1).clamp(0, length);

  /// 搜索点歌：插入当前播放之后并立即播放，不清空原队列，
  /// 播完接着原队列后面的歌。已在队列里的挪到当前之后
  /// 不重复插入；点的就是当前曲则从头播。单曲循环下
  /// 手动点歌即切回顺序，免得插入的歌一直循环。
  Future<void> insertAndPlay(SongFile song) async {
    if (_queue.isEmpty) {
      await playQueue([song], 0);
      return;
    }
    if (current?.path == song.path) {
      await jumpTo(_index);
      return;
    }
    // 搜索点歌同属用户点播：失败停在该曲不连跳。
    _consecutiveAutoFailures = 0;
    _userTappedPath = song.path;
    if (_mode == PlayMode.repeatOne) {
      _mode = PlayMode.sequential;
      try {
        await _applyMode();
      } catch (e) {
        AppLog.warn('player insertAndPlay mode failed', e);
      }
    }
    final existing = _queue.indexWhere((s) => s.path == song.path);
    if (existing >= 0) {
      final target = playNextTarget(current: _index, from: existing);
      if (target != null) await moveInQueue(existing, target);
      await jumpTo(_index + 1);
      return;
    }
    // 在线歌插入前先解析，解析失败直接抛给界面提示，不进队列。
    if (song.isOnline && !_isResolved(song)) {
      try {
        await _trackResolving(() => OnlineService.resolveMedia(song));
      } catch (_) {
        if (_userTappedPath == song.path) _userTappedPath = null;
        rethrow;
      }
    }
    final target = insertAfterCurrentTarget(
      current: _index,
      length: _queue.length,
    );
    final list = List<SongFile>.of(_queue)..insert(target, song);
    _queue = List.unmodifiable(list);
    notifyListeners();
    try {
      await _player.insertAudioSource(target, _sourceOf(song));
    } catch (e) {
      AppLog.warn('player insertAndPlay insert failed', e);
      rethrow;
    }
    await jumpTo(target);
  }

  /// 跳到队列第 [i] 首从头播放（点当前曲即重播）。
  /// [userInitiated] 为用户亲手点选/手动下一首：该曲
  /// 失败停在该曲提示；失败连跳链内部传 false。
  Future<void> jumpTo(int i, {bool userInitiated = true}) async {
    if (i < 0 || i >= _queue.length) return;
    _intendedPlaying = true;
    if (userInitiated) {
      _consecutiveAutoFailures = 0;
      _failedPath = null;
      _userTappedPath = _queue[i].path;
      _sourceRetry.remove(_queue[i].path);
    }
    _index = i;
    _publishMediaItem(_queue[i]);
    _applyLoudnessForCurrent();
    notifyListeners();
    try {
      // 跳到未解析的在线歌：先解析换源再 seek；失败走
      // 统一收尾（点播停曲，自动连跳封顶），不递归刷队。
      if (_queue[i].isOnline && !_isResolved(_queue[i])) {
        final ok = await _trackResolving(() => _resolveAndSwap(i));
        if (!ok) {
          await _handleTrackFailure(i, _queue[i], message: '这首歌暂时无法播放');
          return;
        }
      }
      await _player.seek(Duration.zero, index: i);
      _prefetchOnline(i);
      _persistSoon();
      await _playEngine();
    } catch (e) {
      AppLog.warn('player jumpTo failed', e);
    }
    notifyListeners();
  }

  /// 拖动排序：[to] 为移动后的最终索引。随机播放下队列顺序
  /// 不决定实际播放次序，手动排序即切回顺序播放让新顺序生效；
  /// 返回是否因此切换了模式。
  Future<bool> moveInQueue(int from, int to) async {
    if (from < 0 || from >= _queue.length) return false;
    final target = to.clamp(0, _queue.length - 1);
    if (target == from) return false;
    final list = List<SongFile>.of(_queue);
    list.insert(target, list.removeAt(from));
    _queue = List.unmodifiable(list);
    _index = indexAfterMove(current: _index, from: from, to: target);
    final switched = _mode == PlayMode.shuffle;
    if (switched) _mode = PlayMode.sequential;
    notifyListeners();
    try {
      await _player.moveAudioSource(from, target);
      if (switched) await _applyMode();
    } catch (e) {
      AppLog.warn('player moveInQueue failed', e);
    }
    _persistSoon();
    notifyListeners();
    return switched;
  }

  /// 长按设为下一首播放：把第 [i] 首挪到当前曲之后。
  /// 随机/单曲循环下「下一首」都不会按队列走，手动指定即
  /// 切回顺序播放；返回是否因此切换了模式。
  Future<bool> playNextInQueue(int i) async {
    if (i < 0 || i >= _queue.length) return false;
    final target = playNextTarget(current: _index, from: i);
    if (target == null) return false;
    final switched = _mode == PlayMode.shuffle || _mode == PlayMode.repeatOne;
    // moveInQueue 只处理随机切换，这里先把单曲循环也归到顺序，
    // 再走统一移动（其内部随机判断此时已是顺序，不重复切换）。
    // 列表循环仍按队列顺序走，不切换。
    if (_mode == PlayMode.repeatOne) {
      _mode = PlayMode.sequential;
      try {
        await _applyMode();
      } catch (e) {
        AppLog.warn('player playNextInQueue mode failed', e);
      }
    }
    await moveInQueue(i, target);
    return switched;
  }

  /// 左滑移除队列第 [i] 首。移除正在播的：有下一首则顶上来
  /// 从头播（原本暂停则停在开头不自动播）；移除的是队列末尾
  /// 正在播的则停播指向新末尾；队列移除空则停播清空当前曲。
  Future<void> removeFromQueue(int i) async {
    if (i < 0 || i >= _queue.length) return;
    final wasCurrent = i == _index;
    final wasIntendedPlaying = _intendedPlaying;
    final list = List<SongFile>.of(_queue)..removeAt(i);
    _queue = List.unmodifiable(list);
    _index = indexAfterRemove(
      current: _index,
      removed: i,
      newLength: _queue.length,
    );
    final hasSuccessor = wasCurrent && i < _queue.length;
    if (_queue.isEmpty || (wasCurrent && !hasSuccessor)) {
      _intendedPlaying = false;
    }
    if (wasCurrent && _queue.isNotEmpty) {
      _publishMediaItem(_queue[_index]);
    }
    notifyListeners();
    try {
      await _player.removeAudioSourceAt(i);
      if (_queue.isEmpty) {
        await _player.stop();
        mediaItem.add(null);
      } else if (wasCurrent) {
        await _player.seek(Duration.zero, index: _index);
        if (hasSuccessor && wasIntendedPlaying) {
          await _playEngine();
        } else {
          await _player.pause();
        }
      }
    } catch (e) {
      AppLog.warn('player removeFromQueue failed', e);
    }
    _persistSoon();
    notifyListeners();
  }

  Future<void> toggle() async {
    if (current == null) return;
    if (_player.playing) {
      _intendedPlaying = false;
      _resumeAfterInterruption = false;
      AppLog.info(
        'player pause index=$_index posMs=${_player.position.inMilliseconds}',
      );
      await _player.pause();
      unawaited(_abandonFocus());
      _persistSoon();
    } else {
      // 恢复态的在线歌可能还没解析（占位源）：先解析换源，
      // 保住恢复进度再播；解析失败停在暂停态不崩。
      if (current!.isOnline && !_isResolved(current!)) {
        final pos = _player.position;
        final ok = await _trackResolving(() => _resolveAndSwap(_index));
        if (!ok) {
          _failedPath = current!.path;
          _notifyPlaybackError('这首歌暂时无法播放');
          notifyListeners();
          return;
        }
        await _player.seek(pos, index: _index);
      } else if (_player.processingState == ProcessingState.completed) {
        // 队列播完停在 completed，直接 play 不会从头播，先回到开头。
        await _player.seek(Duration.zero, index: _index);
      }
      _intendedPlaying = true;
      await _playEngine();
    }
    notifyListeners();
  }

  Future<void> seekTo(Duration pos) async {
    await _player.seek(pos);
    _persistSoon();
  }

  @override
  Future<void> play() async {
    _intendedPlaying = true;
    final song = current;
    if (song != null && song.isOnline && !_isResolved(song)) {
      final pos = _player.position;
      final ok = await _trackResolving(() => _resolveAndSwap(_index));
      if (!ok) {
        _intendedPlaying = false;
        _failedPath = song.path;
        _notifyPlaybackError('这首歌暂时无法播放');
        notifyListeners();
        return;
      }
      await _player.seek(pos, index: _index);
    } else if (_player.processingState == ProcessingState.completed) {
      await _player.seek(Duration.zero, index: _index);
    }
    await _playEngine();
  }

  @override
  Future<void> pause() async {
    _intendedPlaying = false;
    _resumeAfterInterruption = false;
    await _player.pause();
    unawaited(_abandonFocus());
    _persistSoon();
  }

  @override
  Future<void> seek(Duration position) async {
    await _player.seek(position);
    _persistSoon();
  }

  @override
  Future<void> skipToNext() async {
    final next = sequentialNextIndex(
      mode: _mode,
      current: _index,
      length: _queue.length,
    );
    if (next != null) {
      await jumpTo(next);
      return;
    }
    if (_mode == PlayMode.sequential) return; // 末尾停住
    _consecutiveAutoFailures = 0;
    await _player.seekToNext();
  }

  @override
  Future<void> skipToPrevious() async {
    final prev = sequentialPrevIndex(
      mode: _mode,
      current: _index,
      length: _queue.length,
    );
    if (prev != null) {
      await jumpTo(prev);
      return;
    }
    if (_mode == PlayMode.sequential) return;
    _consecutiveAutoFailures = 0;
    await _player.seekToPrevious();
  }

  /// 通知栏右「关闭」：暂停并收起通知栏/前台服务，
  /// 队列与进度保留，回应用点播放可续播（不销毁引擎）。
  @override
  Future<void> stop() async {
    _clearSleepTimer();
    _intendedPlaying = false;
    _resumeAfterInterruption = false;
    await _player.pause();
    unawaited(_abandonFocus());
    _persistSoon();
    await super.stop();
    notifyListeners();
  }
}
