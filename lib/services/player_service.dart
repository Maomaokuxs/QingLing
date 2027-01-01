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
import 'online/plugin_host.dart';
import 'settings_service.dart';

/// 播放模式：顺序 / 随机 / 列表循环 / 单曲循环，点按轮换。
enum PlayMode { sequential, shuffle, repeatAll, repeatOne }

/// 在线当前曲副标题状态：点播解析中加载、直链失败
/// 换源重试中换源、全失败播放失败、成功/本地无状态
/// 恢复歌手·格式。失败原有提示照常发，不互相替代。
enum OnlineResolveState { none, loading, switching, failed }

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
    _player.playbackEventStream.listen(_broadcastState);
    // 引擎错误走 errorStream（事件里带 errorCode），
    // playbackEventStream 本身不发 error，挂 onError 永远
    // 收不到，换源重试会整条失效。
    _player.errorStream.listen(_onPlaybackError);
    _player.currentIndexStream.listen(_onEngineIndexChanged);
    // ready 不清任何失败状态：占位静音源也会 ready，
    // 直链也可能 ready 后立刻断流。清连跳计数/重试记录
    // 只认真实源持续播放（见 _noteSustainedPlayback），
    // 点播标记只在自然切走/用户改点时清（见
    // _onEngineIndexChanged 与各点播入口）。
    SettingsService.loudnessNormalizationNotifier.addListener(
      _applyLoudnessForCurrent,
    );
    SettingsService.uninterruptedNotifier.addListener(_onUninterruptedChanged);
    _player.playerStateStream.listen((_) {
      _reconcileEngineIndex();
      notifyListeners();
    });
    // 播放/暂停的每一次变化都重播通知栏状态：音频焦点被抢时
    // 引擎自己停下，只靠 playbackEventStream 广播会漏掉这次变化，
    // 通知栏还显示"播放中"与实际不同步。
    _player.playingStream.listen((_) {
      _reconcileEngineIndex();
      _broadcastState(_player.playbackEvent);
      notifyListeners();
    });
    // 自然播完（顺序末尾/随机末尾）：清播放意图。只靠
    // 通知广播特判 completed 不够——意图不清，第一次点
    // 播放会被 toggle 当成暂停、第二次才重播。单曲/列表
    // 循环不进 completed，不受影响。
    _player.processingStateStream.listen((state) {
      if (state != ProcessingState.completed) return;
      if (_suppressIndexEvents > 0 || _restoring) {
        // 抑制期播完不能丢弃：记下待补处理，抑制解除后
        // 复核引擎仍 completed 且仍是同一首才清意图，
        // 换源续播已恢复播放的不会误清。
        _pendingCompletedSong = current;
        return;
      }
      _handleCompleted();
    });
    // 引擎时长回填通知栏：媒体项时长先用元数据（在线歌
    // 常缺失/不准），引擎解析出真实时长后补发。身份校验
    // 认引擎当前索引与界面索引一致且不在抑制期，换源/
    // 跳播途中下一首的时长不串到当前曲。
    _player.durationStream.listen((dur) {
      if (dur == null || dur <= Duration.zero) return;
      if (_suppressIndexEvents > 0 || _restoring) {
        // 抑制期时长不丢弃：记下歌曲身份与时长，抑制
        // 解除后仍是当前曲才补发，换歌了不串时长。
        _pendingDurationSong = current;
        _pendingDuration = dur;
        return;
      }
      _applyEngineDuration(dur);
    });
    unawaited(_setupAudioFocus());
    // 进度通知降频：positionStream 高频回调会让迷你条/列表行反复重建，
    // FLAC 播放时叠加液态玻璃与均衡器动画抢主线程，听感卡顿。
    _player.positionStream.listen((pos) {
      // 索引对账兜底：自动续播的切歌事件若在换源抑制期
      // 被吞，引擎已切到下一首而界面还停在上一首的元数据；
      // 发现不一致就补走切歌处理刷新全部元数据（判定与
      // 跳播在飞守卫见 shouldReconcileEngineIndex）。
      _reconcileEngineIndex();
      _noteSustainedPlayback(pos);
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
            unawaited(_pauseEngineUrgent());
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
          unawaited(_pauseEngineUrgent());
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

  /// 起播前复查代次与意图：请求焦点是异步的，等待期间
  /// 用户暂停/改点（代次递增、意图清零）后旧起播必须
  /// 作废，否则暂停会被在途 play 覆盖、旧歌自己响起来。
  /// play 本身进串行队列，执行时再复查一次：排队期间
  /// 用户暂停（旁路直达引擎）后，排队的旧 play 不许
  /// 把暂停覆盖掉。
  Future<void> _playEngine({int? generation}) async {
    final gen = generation ?? _generation;
    await _requestFocus();
    if (gen != _generation || !_intendedPlaying) return;
    await _serializedEngine(() => _playNow(generation: gen));
  }

  /// 已在串行队列内时直接起播（队列内不得再调
  /// [_playEngine] 排队，防自死锁）；焦点由调用方在
  /// 入队前请求。执行时复查代次与意图。
  Future<void> _playNow({int? generation}) async {
    final gen = generation ?? _generation;
    if (gen != _generation || !_intendedPlaying) return;
    // play() 的 Future 播完/暂停才完成，await 它会堵死
    // 串行队列、后续切歌全排队。不等待，只挂错误处理。
    unawaited(
      _player.play().catchError((Object e) {
        AppLog.error('player play failed', e);
      }),
    );
  }

  /// 暂停旁路：不进串行队列，长操作（设源/换源加载）
  /// 在飞时暂停也要立刻直达引擎，不被堵在队尾；
  /// 排队中的旧操作靠代次/意图/身份复查作废或对齐，
  /// 不会把这次暂停覆盖掉。
  Future<void> _pauseEngineUrgent() async {
    try {
      await _player.pause();
    } catch (e) {
      AppLog.warn('player pause failed', e);
    }
  }

  /// 引擎变更串行队列：换源/对齐/队列增删移/暂停/seek
  /// 等直接动引擎的操作统一排队逐个执行，不再并发交错
  /// （并发 remove+insert 会让引擎队列与本地队列错位）。
  /// 解析等长等待不进队列，用户暂停不会被解析堵住；
  /// 队列内操作不得再调用本方法（防自死锁），失败重建
  /// 走 [_scheduleEngineRebuild] 排到队尾。
  Future<void> _engineTail = Future.value();

  Future<T> _serializedEngine<T>(Future<T> Function() op) {
    final result = _engineTail.then((_) => op());
    _engineTail = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// 引擎队列影子：与引擎里实际源顺序同步的歌曲对象
  /// 列表，只在串行队列内（或恢复期）更新。本地队列
  /// 先行变更、引擎操作排队时，排队操作按歌曲身份在
  /// 影子里重定位落点，不拿入队时的旧索引去删/移/
  /// seek——期间别的增删移已让旧索引指向另一首。
  List<SongFile> _engineQueue = [];

  /// 按对象身份找索引（同 path 重复出现互不串），
  /// 找不到返回 -1。纯逻辑可测。
  static int indexOfIdentity(List<SongFile> songs, SongFile song) {
    for (var i = 0; i < songs.length; i++) {
      if (identical(songs[i], song)) return i;
    }
    return -1;
  }

  int _engineIndexOf(SongFile song) => indexOfIdentity(_engineQueue, song);

  /// 同一对象在队列里重复出现时克隆后续出现：身份
  /// 标记（点播/失败/重试/引擎真实源）按对象认，
  /// 共用一个对象会让第二处占位源被误认已换源、
  /// 标记互相串。同 path 不同对象本就各认各的。
  static SongFile cloneSong(SongFile s) => SongFile.fromJson(s.toJson());

  static List<SongFile> dedupeQueueSongs(List<SongFile> songs) {
    final seen = <SongFile>{};
    return [for (final s in songs) seen.add(s) ? s : cloneSong(s)];
  }

  /// 引擎操作失败后按本地队列重建引擎（排队尾执行，
  /// 用执行时的最新本地队列/索引/意图）：本地队列是
  /// 地面真值，引擎错位时整队重设比逐项回滚可靠。
  void _scheduleEngineRebuild() {
    unawaited(
      _serializedEngine(() async {
        if (_queue.isEmpty || _index < 0 || _index >= _queue.length) {
          return;
        }
        final pos = _player.position;
        _beginSuppressIndexEvents();
        try {
          _engineQueue = List.of(_queue);
          _recordEngineSources(_queue);
          await _player.setAudioSources([
            for (final s in _queue) _sourceOf(s),
          ], initialIndex: _index);
          if (_player.currentIndex != null && _player.currentIndex != _index) {
            await _player.seek(pos, index: _index);
          } else if (pos > Duration.zero) {
            await _player.seek(pos);
          }
          _lastQueueBuildAt = DateTime.now();
          if (_intendedPlaying) {
            await _playNow();
          } else {
            await _player.pause();
          }
        } catch (e) {
          AppLog.warn('player engine rebuild failed', e);
        } finally {
          _endSuppressIndexEvents();
        }
        _reconcileEngineIndex();
        notifyListeners();
      }),
    );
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

  /// 用户亲手点播的当前曲对象（按身份认，队列里同 path 重复出现不串）：它失败时停在该曲提示、
  /// 不连跳（用户点的就是这首，跳走等于没播）。ready
  /// 不清（占位静音/刚起播就断流都算这首失败）；只在
  /// 这首自然播完切走、或用户改点别的歌时清除/更换。
  SongFile? _userTappedSong;

  /// 当前曲播放失败标记：值为失败曲对象（按身份认），真实源持续
  /// 播起来/改点别的歌即清除。副标题显示「播放失败」，
  /// 原有失败提示照常发。
  SongFile? _failedSong;

  /// 播放代次：用户每次点播/手动切歌/暂停/恢复都递增。
  /// 异步解析/换源/失败连跳链启动时记下代次，完成时
  /// 代次已变说明用户改了主意，旧链直接作废，不再动
  /// 队列与引擎（连点多首时旧解析后完成会盖掉新点播）。
  int _generation = 0;

  /// 引擎索引事件抑制计数：建队列/换源 remove+insert/
  /// 移动队列期间引擎索引会瞬时抖动（删当前源会先落到
  /// 下一首），这些事件不能当自然切歌处理，否则会误清
  /// 点播标记、误触发下一首解析与连跳链。
  int _suppressIndexEvents = 0;
  DateTime? _suppressSince;

  void _beginSuppressIndexEvents() {
    if (_suppressIndexEvents == 0) _suppressSince = DateTime.now();
    _suppressIndexEvents += 1;
  }

  void _endSuppressIndexEvents() {
    _suppressIndexEvents -= 1;
    if (_suppressIndexEvents <= 0) {
      _suppressIndexEvents = 0;
      _suppressSince = null;
      // 抑制期吞掉的自动切歌在抑制解除时统一对账补处理，
      // 不依赖位置流下一次回调（暂停/报错时位置流会停发，
      // 界面/歌词/通知会一直卡在旧歌）。pending 守卫仍在，
      // 跳播在飞不会被拽回。抑制期记下的播完/时长一并
      // 补处理（各自复核身份与引擎状态）。微任务执行，
      // 避开调用方收尾中途。
      scheduleMicrotask(() {
        _reconcileEngineIndex();
        _processPendingCompleted();
        _processPendingDuration();
      });
    }
  }

  /// 抑制租约过期判定：正常抑制都是建队列/换源的短窗口，
  /// 超过 30 秒还没释放说明某条异步链挂死/泄漏，继续抑制
  /// 会永久吞掉自动切歌事件、信息停在旧歌。过期即强制释放，
  /// 让引擎索引重新成为地面真值。
  static bool isSuppressStale({
    required int suppressCount,
    required Duration age,
  }) => suppressCount > 0 && age > const Duration(seconds: 30);

  void _releaseStaleSuppress() {
    final since = _suppressSince;
    if (since == null) return;
    final age = DateTime.now().difference(since);
    if (!isSuppressStale(suppressCount: _suppressIndexEvents, age: age)) {
      return;
    }
    AppLog.warn(
      'player suppress stale released count=$_suppressIndexEvents '
      'ageMs=${age.inMilliseconds}',
    );
    _suppressIndexEvents = 0;
    _suppressSince = null;
  }

  /// 抑制/恢复期到达的播完与引擎时长：不丢弃，记下
  /// 当时当前曲身份，抑制解除后复核补处理。
  SongFile? _pendingCompletedSong;
  SongFile? _pendingDurationSong;
  Duration? _pendingDuration;

  void _handleCompleted() {
    if (!_intendedPlaying) return;
    _intendedPlaying = false;
    _userTappedSong = null;
    _resetUserTappedSkips();
    _broadcastState(_player.playbackEvent);
    _persistSoon();
    notifyListeners();
  }

  void _processPendingCompleted() {
    final song = _pendingCompletedSong;
    _pendingCompletedSong = null;
    if (song == null || !identical(current, song)) return;
    // 换源/跳播已把引擎带离 completed 就不补清意图；
    // 仍 completed 且引擎索引与界面一致才是真播完。
    if (_player.processingState != ProcessingState.completed) return;
    if (_player.currentIndex != null && _player.currentIndex != _index) {
      return;
    }
    _handleCompleted();
  }

  /// 引擎时长回填媒体项：认当前曲身份与引擎索引，
  /// 同 path 重复出现时靠 occurrence 区分是哪一处。
  void _applyEngineDuration(Duration dur) {
    final c = current;
    if (c == null || _player.currentIndex != _index) return;
    final item = mediaItem.value;
    if (item == null || item.id != c.path) return;
    if (item.extras?['occurrence'] != identityHashCode(c)) return;
    if (item.duration == dur) return;
    mediaItem.add(_mediaItemOf(c, durationOverride: dur));
  }

  void _processPendingDuration() {
    final song = _pendingDurationSong;
    final dur = _pendingDuration;
    _pendingDurationSong = null;
    _pendingDuration = null;
    if (song == null || dur == null) return;
    if (!identical(current, song)) return;
    // 引擎当前时长已不是记下的那个（换源后真实时长
    // 已变）就不补旧值，等新时长事件。
    if (_player.duration != dur) return;
    _applyEngineDuration(dur);
  }

  /// 最近一次建队列/跳播完成时刻：其后短窗口内到达的
  /// 非自然推进索引事件按陈旧事件处理（见
  /// [isStaleIndexEvent]），不许把点播索引改回第一首。
  DateTime? _lastQueueBuildAt;

  /// 跳播/建队列已把界面索引先切到目标、引擎还没落点的
  /// 在飞目标：这段引擎索引仍是旧歌，对账不能把界面索引
  /// 拽回去；引擎落点事件到达或跳播收尾即清，超时后引擎
  /// 实际索引为地面真值（见 shouldReconcileEngineIndex）。
  int? _pendingEngineIndex;
  DateTime? _pendingEngineSince;

  /// pending 唯一令牌：每条跳播/建队列链标记时领一个，
  /// 收尾只能清自己领的那个。旧链 finally 按全局索引清
  /// 会把新链刚标记的 pending 误清，对账随即把界面索引
  /// 拽回旧歌（连点两首时第二首被第一首收尾清掉）。
  int _pendingEngineToken = 0;
  int _pendingEngineSeq = 0;

  int _markPendingEngine(int i) {
    _pendingEngineIndex = i;
    _pendingEngineSince = DateTime.now();
    return _pendingEngineToken = ++_pendingEngineSeq;
  }

  /// 清 pending：带 token 时只有领 token 的那条链能清
  /// （索引已因队列增删移位也不怕，token 对上即清）；
  /// 不带 token 只认索引相等（引擎落点事件用）。
  void _clearPendingEngineIf(int i, {int? token}) {
    if (token != null) {
      if (token != _pendingEngineToken) return;
    } else if (_pendingEngineIndex != i) {
      return;
    }
    _pendingEngineIndex = null;
    _pendingEngineSince = null;
  }

  /// 作废当前 pending 并让旧 token 全部失效（暂停/
  /// 停止/当前曲被删时用）。
  void _invalidatePendingEngine() {
    _pendingEngineIndex = null;
    _pendingEngineSince = null;
    _pendingEngineToken = ++_pendingEngineSeq;
  }

  /// 队列增删移后 pending 落点跟随移位，不指向错歌：
  /// 移除 pending 之前的曲目落点前移，移除的正是
  /// pending 曲目则作废；插入在落点之前（含落点处）
  /// 落点后移；移动按 indexAfterMove 同口径。
  void _adjustPendingForRemove(int removed) {
    final pending = _pendingEngineIndex;
    if (pending == null) return;
    if (removed == pending) {
      _invalidatePendingEngine();
    } else if (removed < pending) {
      _pendingEngineIndex = pending - 1;
    }
  }

  void _adjustPendingForInsert(int inserted) {
    final pending = _pendingEngineIndex;
    if (pending != null && inserted <= pending) {
      _pendingEngineIndex = pending + 1;
    }
  }

  void _adjustPendingForMove(int from, int to) {
    final pending = _pendingEngineIndex;
    if (pending != null) {
      _pendingEngineIndex = indexAfterMove(
        current: pending,
        from: from,
        to: to,
      );
    }
  }

  /// 随机/单曲下手动下一首/上一首走引擎 seek，落点索引
  /// 事先不知道：先记标记，索引事件到达时把落点认作
  /// 用户点播（失败零跳），而不是自动续播。用计数不用
  /// 布尔：连按两次下一首产生两次落点事件，布尔只认
  /// 第一次，第二次会被误判自动续播（失败连跳/清标记）。
  /// 计数带时效，事件被合并少到时过期作废不误认自然切歌。
  int _pendingUserTappedSkips = 0;
  DateTime? _userTappedSkipAt;

  bool get _nextIndexUserTapped {
    if (_pendingUserTappedSkips <= 0) return false;
    final at = _userTappedSkipAt;
    if (at != null &&
        DateTime.now().difference(at) > const Duration(seconds: 15)) {
      _pendingUserTappedSkips = 0;
      _userTappedSkipAt = null;
      return false;
    }
    return true;
  }

  void _resetUserTappedSkips() {
    _pendingUserTappedSkips = 0;
    _userTappedSkipAt = null;
  }

  void _consumeUserTappedSkip() {
    if (_pendingUserTappedSkips > 0) _pendingUserTappedSkips--;
    if (_pendingUserTappedSkips == 0) _userTappedSkipAt = null;
  }

  /// 引擎里已是真实源（本地文件/已解析直链）的歌曲对象
  /// 集合（按对象身份，队列里同 path 重复出现互不串）：
  /// 在线歌不在集合里就是占位静音源。直链已解析但引擎
  /// 还是占位（预取与建队列竞态）时也要补换源，不能只
  /// 看解析缓存就放行静音源播完整首。
  final _engineRealSources = <SongFile>{};

  /// 正在原位换当前源（remove+insert+seek 之间）：这段
  /// 到达的引擎错误先记待处理，换源收尾后再走重试，
  /// 免得与换源并发再开一条重试链互相删插源。
  bool _swappingCurrentSource = false;
  SongFile? _pendingSourceErrorSong;

  // 真实源持续播放锚点：从锚点位置往后真实播满
  // [sustainedPlaybackThreshold] 才清连跳计数/重试记录。
  SongFile? _sustainAnchorSong;
  Duration _sustainAnchorPos = Duration.zero;

  /// 前台解析/换源进行中计数：点播起播、跳播、恢复播放、
  /// 直链失败换源都算；后台预取后面歌曲不算，免得正常
  /// 播放时底栏进度条无故变波浪。界面据此把简约播放器
  /// 进度条切成波浪流动，成功/失败都恢复直条。
  int _foregroundResolving = 0;
  int _foregroundSwitching = 0;
  bool get resolving => _foregroundResolving > 0;

  /// 副标题状态：换源重试优先于普通解析，失败只认
  /// 当前曲的失败标记，改点别的歌即恢复。
  OnlineResolveState get resolveState {
    if (_foregroundSwitching > 0) return OnlineResolveState.switching;
    if (resolving) return OnlineResolveState.loading;
    final c = current;
    if (c != null && identical(_failedSong, c)) {
      return OnlineResolveState.failed;
    }
    return OnlineResolveState.none;
  }

  Future<T> _trackResolving<T>(
    Future<T> Function() run, {
    bool switching = false,
  }) async {
    _foregroundResolving++;
    if (switching) _foregroundSwitching++;
    notifyListeners();
    try {
      return await run();
    } finally {
      _foregroundResolving--;
      if (switching) _foregroundSwitching--;
      notifyListeners();
    }
  }

  /// 自动续播连续失败首数：失败跳下一首找能播的，但
  /// 连跳封顶，免得整队快速刷完、提示被逐首刷掉。
  int _consecutiveAutoFailures = 0;
  Duration _lastNotifiedPosition = Duration.zero;

  /// 真实源持续播放多久才算「真播起来」：清连跳计数与
  /// 换源重试记录。占位静音与刚起播就断流都不够格，
  /// 否则每跳一首计数就被 ready/静音清零、封顶永不触发。
  static const sustainedPlaybackThreshold = Duration(seconds: 8);

  /// 纯逻辑可测：位置相对锚点是否已持续播满阈值。
  static bool reachedSustainedPlayback({
    required Duration anchor,
    required Duration position,
  }) => position - anchor >= sustainedPlaybackThreshold;

  /// 纯逻辑可测：在线歌是否还需要解析/换源才能真播。
  /// 直链已解析但引擎里还是占位静音源时同样需要换源。
  static bool needsResolveOrSwap({
    required bool isOnline,
    required bool resolved,
    required bool engineReal,
  }) => isOnline && (!resolved || !engineReal);

  /// 陈旧索引事件判定（纯逻辑可测）：建队列/跳播后
  /// 短窗口内，顺序类模式下引擎报来的索引若不是自然
  /// 推进的下一首、也不是手动切歌落点，就是上一队列
  /// 或建队列过程残留的事件（如切本地点任意首却报
  /// 第一首），必须忽略，不能改点播索引。随机模式
  /// 自然推进落点不可预测，不做此判定。
  static bool isStaleIndexEvent({
    required PlayMode mode,
    required int current,
    required int event,
    required int length,
    required bool nextUserTapped,
    required Duration sinceBuild,
  }) {
    if (nextUserTapped) return false;
    if (sinceBuild > const Duration(seconds: 15)) return false;
    if (mode != PlayMode.sequential && mode != PlayMode.repeatAll) {
      return false;
    }
    final expected = sequentialNextIndex(
      mode: mode,
      current: current,
      length: length,
    );
    return event != expected;
  }

  /// 引擎索引对账判定（纯逻辑可测）：引擎实际索引与界面
  /// 索引不一致时是否认引擎为地面真值补走切歌。抑制期/
  /// 恢复期不认（索引抖动中）；跳播在飞（界面已切目标、
  /// 引擎未落点）未超时不认，免得把点播索引拽回旧歌；
  /// 其余一律认——含自动推进后引擎暂停/报错、位置流停发
  /// 的情形，旧对账要求 playing 会漏掉这一路。
  static bool shouldReconcileEngineIndex({
    required int? engineIndex,
    required int currentIndex,
    required int queueLength,
    required int suppressCount,
    required bool restoring,
    required int? pendingIndex,
    required Duration pendingAge,
  }) {
    if (engineIndex == null || engineIndex == currentIndex) return false;
    if (engineIndex < 0 || engineIndex >= queueLength) return false;
    if (suppressCount > 0 || restoring) return false;
    if (pendingIndex != null &&
        pendingIndex == currentIndex &&
        pendingAge <= const Duration(seconds: 30)) {
      return false;
    }
    return true;
  }

  /// 对账入口：位置/状态/播放流与换源收尾共用。认引擎
  /// 索引时绕过陈旧事件否决——引擎真在播那首，陈旧判定
  /// 把它 seek 回旧歌只会让信息与声音继续对不上。
  void _reconcileEngineIndex() {
    _releaseStaleSuppress();
    final engineIndex = _player.currentIndex;
    final since = _pendingEngineSince;
    if (!shouldReconcileEngineIndex(
      engineIndex: engineIndex,
      currentIndex: _index,
      queueLength: _queue.length,
      suppressCount: _suppressIndexEvents,
      restoring: _restoring,
      pendingIndex: _pendingEngineIndex,
      pendingAge: since == null
          ? Duration.zero
          : DateTime.now().difference(since),
    )) {
      return;
    }
    AppLog.warn(
      'player reconcile engine index engine=$engineIndex current=$_index',
    );
    _onEngineIndexChanged(engineIndex, fromReconcile: true);
  }

  bool _needsResolveOrSwap(SongFile s) => needsResolveOrSwap(
    isOnline: s.isOnline,
    resolved: _isResolved(s),
    engineReal: _engineRealSources.contains(s),
  );

  void _resetSustainAnchor() {
    _sustainAnchorSong = current;
    _sustainAnchorPos = _player.position;
  }

  /// 进度回调里判持续播放：真实源播满阈值才清连跳计数、
  /// 失败标记与该曲换源重试记录，并把锚点前移，下一轮
  /// 清除还要再真播满一段（断流重试后只播一两秒又断，
  /// 重试预算不刷新，最终封顶停下）。
  void _noteSustainedPlayback(Duration pos) {
    if (_suppressIndexEvents > 0 || _restoring || !_player.playing) return;
    final c = current;
    if (c == null) return;
    if (_needsResolveOrSwap(c)) {
      // 占位静音在播：锚点跟着走，永不累计。
      _sustainAnchorSong = c;
      _sustainAnchorPos = pos;
      return;
    }
    if (!identical(_sustainAnchorSong, c) || pos < _sustainAnchorPos) {
      _sustainAnchorSong = c;
      _sustainAnchorPos = pos;
      return;
    }
    if (!reachedSustainedPlayback(anchor: _sustainAnchorPos, position: pos)) {
      return;
    }
    _consecutiveAutoFailures = 0;
    if (identical(_failedSong, c)) _failedSong = null;
    final retry = _sourceRetry[c];
    if (retry != null && !retry.handling) _sourceRetry.remove(c);
    _sustainAnchorPos = pos;
  }

  /// 引擎索引变化（自然播完切下一首/手动 seek 落点）：
  /// 建队列与换源期间的抖动事件在抑制计数里直接忽略。
  void _onEngineIndexChanged(int? i, {bool fromReconcile = false}) {
    AppLog.info(
      'player index_event event=$i current=$_index '
      'suppress=$_suppressIndexEvents restoring=$_restoring '
      'pending=$_pendingEngineIndex reconcile=$fromReconcile '
      'engine=${_player.currentIndex} playing=${_player.playing} '
      'posMs=${_player.position.inMilliseconds}',
    );
    _releaseStaleSuppress();
    if (_suppressIndexEvents > 0 || _restoring) {
      // 抑制期索引抖动不许清 pending：跳播在飞的落点
      // 标记被抖动事件清掉后，对账会把界面索引拽回旧歌。
      notifyListeners();
      return;
    }
    if (i != null) _clearPendingEngineIf(i);
    if (i == null || i < 0 || i >= _queue.length || i == _index) {
      notifyListeners();
      return;
    }
    final builtAt = _lastQueueBuildAt;
    if (!fromReconcile &&
        builtAt != null &&
        isStaleIndexEvent(
          mode: _mode,
          current: _index,
          event: i,
          length: _queue.length,
          nextUserTapped: _nextIndexUserTapped,
          sinceBuild: DateTime.now().difference(builtAt),
        )) {
      // 陈旧事件：不改点播索引。若引擎真落在错误索引
      // （音频也串到第一首），seek 回点播曲；引擎已在
      // 点播曲只是事件迟到则不动，免得重播开头。
      AppLog.info('player stale index event ignored event=$i current=$_index');
      if (_player.currentIndex == i) {
        // seek 回点播曲进串行队列，执行时按身份重定位：
        // 排队期间用户已改点别的歌就不再 seek 回旧曲。
        final song = current;
        if (song != null) {
          unawaited(
            _serializedEngine(() async {
              if (!identical(current, song)) return;
              final at = _engineIndexOf(song);
              if (at < 0) return;
              await _player.seek(Duration.zero, index: at);
            }).catchError((_) {}),
          );
        }
      }
      notifyListeners();
      return;
    }
    final wasAfterCurrent = _sleepAfterCurrent;
    AppLog.info('player track index=$i from=$_index reconcile=$fromReconcile');
    _index = i;
    _resetSustainAnchor();
    if (_nextIndexUserTapped) {
      // 手动下一首/上一首的落点：认作用户点播，零跳。
      _consumeUserTappedSkip();
      _userTappedSong = _queue[i];
      _consecutiveAutoFailures = 0;
      _failedSong = null;
      _sourceRetry.remove(_queue[i]);
    } else if (_userTappedSong != null &&
        !identical(_userTappedSong, _queue[i])) {
      // 点播曲自然播完切走：后面是自动续播，恢复连跳封顶口径。
      _userTappedSong = null;
    }
    _publishMediaItem(_queue[i]);
    _persistSoon();
    _applyLoudnessForCurrent();
    // 切歌即获取元数据：当前歌词/封面预热，下一首一并
    // 预取，自动续播切过去时标题歌手封面歌词都已到位。
    LyricsService.prefetch(_queue[i]);
    if (_queue[i].isOnline) {
      unawaited(OnlineService.coverBytes(_queue[i].artworkUrl));
    }
    if (i + 1 < _queue.length) {
      LyricsService.prefetch(_queue[i + 1]);
      if (_queue[i + 1].isOnline) {
        unawaited(OnlineService.coverBytes(_queue[i + 1].artworkUrl));
      }
    }
    if (_intendedPlaying) {
      // 自动切到未解析/未换源的在线歌（占位静音源）：先暂停
      // 引擎再解析，免得静音源自己播完又推进一首、连跳链
      // 与引擎推进叠加刷完整队；失败走统一收尾封顶。
      if (_needsResolveOrSwap(_queue[i])) {
        unawaited(_resolveCurrentAndPlay(i, generation: _generation));
      }
      _prefetchOnline(i);
    }
    if (wasAfterCurrent) {
      // 播完本首自动切下一首才停；手动跳歌（上一首远未播完）
      // 视为改主意，取消定时不打断新歌。
      final remaining = _sleepTrackDuration - _sleepTrackPosition;
      _clearSleepTimer();
      if (remaining <= const Duration(seconds: 3)) {
        unawaited(pause());
      }
    }
    notifyListeners();
  }

  /// 换源期间记下的待处理引擎错误：收尾后仍是当前曲
  /// 才补走重试入口（同码同索引的重复错误事件会被
  /// errorStream 去重，不补这一下会卡在错误态没人管）。
  void _processPendingSourceError() {
    final song = _pendingSourceErrorSong;
    _pendingSourceErrorSong = null;
    if (song != null && identical(current, song)) {
      _onPlaybackError(PlayerException(0, 'source error', _index));
    }
  }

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
        if (gain == null || !identical(current, song)) return;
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
      AppLog.error('player persist failed', e);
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
      // 恢复队列同曲克隆：同一对象重复出现时克隆后续
      // 出现，身份标记不串（与 playQueue 同口径）。
      final queue = dedupeQueueSongs([
        for (var i = 0; i < saved.queue.length; i++)
          if (existing[i]) saved.queue[i],
      ]);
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
      _beginSuppressIndexEvents();
      _queue = List.unmodifiable(queue);
      _index = index;
      _mode = saved.mode;
      _intendedPlaying = false;
      _userTappedSong = null;
      _recordEngineSources(queue, forRestore: true);
      _publishMediaItem(current!);
      // 恢复设源/模式/暂停进串行队列，与启动后立刻
      // 到达的用户操作排队不交错。恢复不加载在线直链
      // （可能已过期/网络慢，会卡住启动白屏）：在线歌
      // 先占位，点播放时再解析。整段加超时兜底。
      await _serializedEngine(() async {
        _engineQueue = List.of(queue);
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
        await _applyModeNow();
        await _player.pause();
      });
      _restoring = false;
      _endSuppressIndexEvents();
      _resetSustainAnchor();
      notifyListeners();
      AppLog.info(
        'player restored index=$_index queue=${queue.length} '
        'posMs=${_player.position.inMilliseconds} mode=${_mode.name}',
      );
      // 剔除过失效曲目时把清理后的队列写回。
      if (queue.length != saved.queue.length) _persistSoon();
    } catch (e) {
      if (_restoring) {
        _restoring = false;
        _endSuppressIndexEvents();
      }
      AppLog.warn('player restore failed', e);
    }
  }

  /// 媒体项重建统一保留（纯逻辑可测）：同一首歌（同
  /// path）的重建默认保留上一版的时长/封面/歌词，
  /// 显式传入的新值才覆盖——封面补发不许把引擎时长
  /// 打回元数据、歌词补发不许丢封面、时长回填不许
  /// 丢歌词。occurrence 区分同 path 重复出现的哪一处，
  /// 随新版走不保留旧的。
  static MediaItem preservedMediaItem({
    required MediaItem base,
    MediaItem? previous,
    Duration? durationOverride,
    Uri? artUri,
    String? lyricInfo,
  }) {
    final same = previous != null && previous.id == base.id;
    final keptLyric =
        lyricInfo ?? (same ? (previous.extras?['lyricInfo'] as String?) : null);
    return MediaItem(
      id: base.id,
      title: base.title,
      artist: base.artist,
      album: base.album,
      duration:
          durationOverride ??
          (same && previous.duration != null
              ? previous.duration
              : base.duration),
      artUri: artUri ?? (same ? previous.artUri : null) ?? base.artUri,
      extras: {...?base.extras, 'lyricInfo': ?keptLyric},
    );
  }

  MediaItem _mediaItemOf(
    SongFile s, {
    Uri? artUri,
    Duration? durationOverride,
  }) {
    // lyricInfo：歌词缓存命中直接带进 extras（audio_service 写进
    // MediaMetadata extras，HyperLyric 读它上超级岛）；未命中先
    // 发无歌词版，_attachLyrics 加载完再补发，不阻塞切歌。
    // 重建统一走 preservedMediaItem 保留时长/封面/歌词；
    // occurrence 按对象身份区分同 path 重复出现。
    final cached = LyricsService.cached(s);
    final lyricInfo = cached == null ? null : buildLyricInfoJson(s, cached);
    return preservedMediaItem(
      base: MediaItem(
        id: s.path,
        title: s.title.isEmpty ? s.displayName : s.title,
        artist: s.artist.isEmpty ? null : s.artist,
        album: s.album.isEmpty ? null : s.album,
        duration: Duration(milliseconds: s.durationMs),
        artUri: _placeholderUri,
        extras: {'occurrence': identityHashCode(s)},
      ),
      previous: mediaItem.value,
      durationOverride: durationOverride,
      artUri: artUri,
      lyricInfo: lyricInfo,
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
    // 先发占位 A（已生成时）不阻塞切歌，真封面异步补发替换；
    // 同 path 重复出现时保留上一处已补发的封面/时长/歌词。
    mediaItem.add(_mediaItemOf(s));
    unawaited(_attachCover(s));
    unawaited(_attachLyrics(s));
  }

  /// 歌词未缓存时异步加载，完成后仍是当前歌才补发带 lyricInfo
  /// 的媒体项（保留已补发的封面 Uri），切歌后旧结果丢弃不串歌。
  Future<void> _attachLyrics(SongFile s) async {
    if (LyricsService.cached(s) != null) return;
    try {
      final lines = await LyricsService.load(s);
      if (!identical(current, s)) return;
      if (buildLyricInfoJson(s, lines) == null) return;
      mediaItem.add(_mediaItemOf(s));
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
        if (uri != null && identical(current, s)) {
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
      if (!identical(current, s)) return;
      mediaItem.add(_mediaItemOf(s, artUri: file.uri));
    } catch (e) {
      AppLog.warn('player cover attach failed', e);
    }
  }

  ProcessingState? _lastLoggedState;

  /// 通知栏播放态单一派生判据：图标（播放/暂停钮）与
  /// 广播 playing 字段共用。切歌 loading/buffering 期间
  /// 引擎 playing 短暂变 false，按意图广播免得前台服务
  /// 反复进出触发 ANR；ready 后以引擎实际为准，焦点被
  /// 抢停下时通知同步暂停；播完恒为暂停。
  bool get _broadcastPlaying =>
      _intendedPlaying &&
      (_player.playing ||
          _player.processingState == ProcessingState.loading ||
          _player.processingState == ProcessingState.buffering) &&
      _player.processingState != ProcessingState.completed;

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
          if (_broadcastPlaying) MediaControl.pause else MediaControl.play,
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
        playing: _broadcastPlaying,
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
      PluginHost.validateDirectUrl(s.onlineUrl) != null &&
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

  /// 整队设源后记录哪些歌曲在引擎里已是真实源：
  /// 本地歌恒真，在线歌看当时是否已解析（恢复态在线歌
  /// 一律占位，不算真实源）。
  void _recordEngineSources(List<SongFile> songs, {bool forRestore = false}) {
    _engineRealSources
      ..clear()
      ..addAll([
        for (final s in songs)
          if (!s.isOnline || (!forRestore && _isResolved(s))) s,
      ]);
  }

  /// 原位换第 [at] 首的播放源（占位→直链/死链→新直链）：
  /// remove+insert 期间抑制索引事件；换的正是当前曲时
  /// 引擎会先落到下一首，换完把索引与位置 seek 回来，
  /// 调用方随后再按自己的位置 seek 一次也无妨。
  /// [deferPendingError] 为真时换源期间记下的引擎错误
  /// 不在这里补处理，留给调用方收尾（重试链）统一补。
  Future<void> _swapSourceAt(
    int at,
    SongFile song, {
    bool deferPendingError = false,
  }) async {
    var wasCurrent = false;
    await _serializedEngine(() async {
      // 排队期间队列增删移可能已让旧索引指向另一首：
      // 按身份在引擎影子里重定位落点；影子里没有这首
      // （已被删/整队已换）才整队重建对齐。
      final relocated = _engineIndexOf(song);
      if (relocated < 0) {
        _scheduleEngineRebuild();
        return;
      }
      at = relocated;
      wasCurrent = identical(current, song);
      final pos = wasCurrent ? _player.position : Duration.zero;
      _beginSuppressIndexEvents();
      if (wasCurrent) _swappingCurrentSource = true;
      try {
        await _player.removeAudioSourceAt(at);
        await _player.insertAudioSource(at, _sourceOf(song));
        if (!song.isOnline || _isResolved(song)) {
          _engineRealSources.add(song);
        } else {
          _engineRealSources.remove(song);
        }
        // 换源期间用户已跳走：不再 seek 回旧落点盖掉新点播。
        if (wasCurrent &&
            identical(current, song) &&
            _player.currentIndex != at) {
          await _player.seek(pos, index: at);
        }
      } catch (e) {
        AppLog.warn('player swap source failed', e);
        _scheduleEngineRebuild();
      } finally {
        if (wasCurrent) _swappingCurrentSource = false;
        _endSuppressIndexEvents();
      }
    });
    // 换源期间引擎自然推进过（切歌事件在抑制期被吞）：
    // 收尾对账补处理那次切歌，当前/非当前源都查——并发
    // 换源时先收尾的因抑制未清跳过，后收尾的若是当前源
    // 旧代码不再对账，界面元数据会一直停在上一首。
    // 跳播在飞由 pending 守卫挡住，不会拽回点播索引。
    _reconcileEngineIndex();
    if (wasCurrent && !deferPendingError) {
      _processPendingSourceError();
    }
  }

  /// 失败停下时把引擎对齐到当前队列/索引并暂停：解析
  /// 失败时引擎里还是上一队列，不对齐的话界面曲目与
  /// 引擎进度/时长对不上，点播放还会先播错歌。
  Future<void> _alignEnginePaused(int index, {int? generation}) async {
    // 落点按歌曲身份记，排队执行时重定位，不拿旧索引。
    final song = (index >= 0 && index < _queue.length) ? _queue[index] : null;
    if (song == null) return;
    await _serializedEngine(() async {
      // 排队期间用户已改点/恢复（代次变化）：旧对齐作废，
      // 不许把新点播的引擎整队重置并暂停。
      if (generation != null && generation != _generation) return;
      final at = indexOfIdentity(_queue, song);
      if (at < 0) return;
      _beginSuppressIndexEvents();
      try {
        _engineQueue = List.of(_queue);
        _recordEngineSources(_queue);
        await _player.setAudioSources([
          for (final s in _queue) _sourceOf(s),
        ], initialIndex: at);
        if (_player.currentIndex != null && _player.currentIndex != at) {
          await _player.seek(Duration.zero, index: at);
        }
        _lastQueueBuildAt = DateTime.now();
        await _player.pause();
      } catch (e) {
        AppLog.warn('player align engine failed', e);
      } finally {
        _endSuppressIndexEvents();
      }
      // pending 由领 token 的入口链收尾清，这里不清，
      // 免得误清新链的落点标记。
      _resetSustainAnchor();
    });
  }

  /// 播放失败提示（全换源失败才发）：界面监听弹提示条，
  /// seq 递增保证同一文案连发也触发。
  final playbackErrorNotifier = ValueNotifier<({int seq, String message})?>(
    null,
  );
  int _playbackErrorSeq = 0;

  /// 在线歌直链失败的重试记录（按歌曲对象身份，SongFile 未重写 ==）：已试链接
  /// 集合 + 已重解析次数 + 处理中防重入 + 换源期间又来
  /// 错误的待处理标记。记录只在真实源持续播满后清，
  /// ready 不清，否则重解析次数永远到不了上限、无限换源。
  final _sourceRetry =
      <
        SongFile,
        ({Set<String> tried, int reResolves, bool handling, bool pending})
      >{};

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

  /// 引擎报错入口（errorStream）：在线歌的 Source error
  /// （code 0 = TYPE_SOURCE，明文被拦/直链失效/网络断都
  /// 在这类）不直接判死——失效该直链缓存，自动回退原
  /// 链接或换下一个来源重新解析再播，全失败才走统一
  /// 收尾（点播停曲/自动连跳封顶）。本地歌与解码类
  /// 错误保持原日志行为。
  void _onPlaybackError(Object e) {
    // 错误事件带的索引与当前不一致：多半是用户已改点
    // 别的歌后迟到的旧错误，或预载下一首的错误，不拿
    // 它去重试当前曲。手动下一首/上一首的落点错误除外：
    // 先把索引事件补处理了再按落点曲处理。
    if (e is PlayerException && e.index != null && e.index != _index) {
      if (_nextIndexUserTapped && e.index! >= 0 && e.index! < _queue.length) {
        _onEngineIndexChanged(e.index);
      } else {
        AppLog.warn(
          'player stale source error index=${e.index} current=$_index',
          e,
        );
        return;
      }
    }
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
    // 已停下提示过的失败曲/用户已暂停/引擎里还是占位
    // 静音源：不启动重试，免得暂停态自己换源开播。
    if (!_intendedPlaying || identical(_failedSong, song)) return;
    if (!_engineRealSources.contains(song)) {
      AppLog.warn('player source error on placeholder index=$_index', e);
      return;
    }
    final failedUrl = song.onlineUrl ?? '';
    final state =
        _sourceRetry[song] ??
        (tried: <String>{}, reResolves: 0, handling: false, pending: false);
    if (state.handling) {
      // 重试进行中又来错误：换源窗口内的先记待处理，
      // 收尾补走；解析阶段的重复事件直接忽略。
      if (_swappingCurrentSource && !state.pending) {
        _sourceRetry[song] = (
          tried: state.tried,
          reResolves: state.reResolves,
          handling: true,
          pending: true,
        );
      }
      return;
    }
    final tried = {...state.tried, if (failedUrl.isNotEmpty) failedUrl};
    AppLog.event(
      'player',
      'playback_source_error',
      fields: {
        'host': Uri.tryParse(failedUrl)?.host ?? '',
        'source': song.sourceName ?? '',
        'code': e.code,
        'index': _index,
        'userTapped': identical(_userTappedSong, song),
        'reResolves': state.reResolves,
      },
      warn: true,
    );
    _sourceRetry[song] = (
      tried: tried,
      reResolves: state.reResolves,
      handling: true,
      pending: false,
    );
    final generation = _generation;
    unawaited(
      _trackResolving(
        () => _retryAfterSourceError(song, failedUrl, generation),
        switching: true,
      ),
    );
  }

  Future<void> _retryAfterSourceError(
    SongFile song,
    String failedUrl,
    int generation,
  ) async {
    final index = _index;
    final position = _player.position;
    bool stillCurrent() =>
        generation == _generation &&
        _index == index &&
        identical(current, song);
    try {
      final state = _sourceRetry[song]!;
      final plan = planSourceRetry(
        failedUrl: failedUrl,
        upgraded: song.onlineUrlUpgraded,
        triedUrls: state.tried,
        reResolveAttempts: state.reResolves,
      );
      if (plan.retryUrl != null) {
        // 升级的 https 播不了：回退原 http 直链（明文
        // 兜底已放行），不换源、不重新解析。handling
        // 保持到换源续播完成，期间的错误记待处理。
        song.onlineUrl = plan.retryUrl;
        song.onlineUrlUpgraded = false;
        song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
        _sourceRetry[song] = (
          tried: {...state.tried, plan.retryUrl!},
          reResolves: state.reResolves,
          handling: true,
          pending: state.pending,
        );
        if (stillCurrent()) {
          await _swapAndResume(index, song, position, generation);
        }
        return;
      }
      if (plan.reResolve) {
        // 失效直链缓存，排除已试链接换下一个来源重解析
        // （竞速候选里同链接自动落败、下一个接手）。
        song.onlineUrl = null;
        song.onlineHeaders = null;
        song.onlineUrlAtMs = 0;
        song.onlineUrlUpgraded = false;
        _engineRealSources.remove(song);
        _sourceRetry[song] = (
          tried: state.tried,
          reResolves: state.reResolves + 1,
          handling: true,
          pending: state.pending,
        );
        await OnlineService.resolveMedia(
          song,
          force: true,
          excludeUrls: state.tried,
        );
        if (stillCurrent()) {
          await _swapAndResume(index, song, position, generation);
        }
        return;
      }
      if (stillCurrent()) {
        await _giveUpSourceError(index, song, generation);
      }
    } catch (err) {
      AppLog.warn(
        'player source retry failed source=${song.sourceName}',
        err is OnlineException ? err.message : err,
      );
      if (stillCurrent()) {
        await _giveUpSourceError(index, song, generation);
      }
    } finally {
      final s = _sourceRetry[song];
      if (s != null && s.handling) {
        _sourceRetry[song] = (
          tried: s.tried,
          reResolves: s.reResolves,
          handling: false,
          pending: false,
        );
        // 换源窗口内又报过错：新源大概率也已判死，补走
        // 一次入口计入重试预算，而不是卡在错误态。
        if (s.pending && stillCurrent() && _intendedPlaying) {
          _onPlaybackError(PlayerException(0, 'source error', index));
        }
      }
    }
  }

  /// 换源后原位换播放源并续播（位置尽量接上失败前）。
  Future<void> _swapAndResume(
    int index,
    SongFile song,
    Duration position,
    int generation,
  ) async {
    if (generation != _generation ||
        _index != index ||
        !identical(current, song)) {
      return;
    }
    await _swapSourceAt(index, song, deferPendingError: true);
    _persistSoon();
    if (generation != _generation || !identical(current, song)) return;
    await _requestFocus();
    await _serializedEngine(() async {
      // seek+续播进串行队列，执行时按身份重定位并
      // 复查代次/意图，排队期间暂停/改点不被覆盖。
      if (generation != _generation || !identical(current, song)) return;
      final at = _engineIndexOf(song);
      if (at < 0) return;
      await _player.seek(position, index: at);
      _resetSustainAnchor();
      await _playNow(generation: generation);
    });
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
  /// 点播的歌停在该曲明确提示、绝不换歌；自动续播连跳
  /// 封顶（最多连跳 [maxConsecutiveAutoSkips] 首），跳的
  /// 过程中不逐首弹提示（免得被刷掉看不见），停下时
  /// 明确提示一次。代次已变（用户改点/暂停）直接作废。
  Future<void> _handleTrackFailure(
    int index,
    SongFile song, {
    required int generation,
    String message = '这首歌暂时无法播放，已尝试更换来源',
  }) async {
    if (generation != _generation ||
        _index != index ||
        !identical(current, song)) {
      return;
    }
    final userTapped = identical(_userTappedSong, song);
    if (!userTapped) _consecutiveAutoFailures++;
    final hasNext = index + 1 < _queue.length;
    AppLog.event(
      'player',
      'track_failure',
      fields: {
        'index': index,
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
    _failedSong = song;
    _intendedPlaying = false;
    // 停在该曲：引擎对齐到该曲暂停（解析失败时引擎里
    // 还是上一队列/上一首），不让引擎自己再推进。
    await _alignEnginePaused(index, generation: generation);
    if (generation != _generation) return;
    _notifyPlaybackError(
      !userTapped && _consecutiveAutoFailures > 1 ? '连续多首无法播放，已停下' : message,
    );
    notifyListeners();
  }

  /// 换源全失败：走统一收尾（点播停曲/自动连跳封顶）。
  Future<void> _giveUpSourceError(
    int index,
    SongFile song,
    int generation,
  ) async {
    _sourceRetry.remove(song);
    song.onlineUrl = null;
    song.onlineHeaders = null;
    song.onlineUrlAtMs = 0;
    song.onlineUrlUpgraded = false;
    _engineRealSources.remove(song);
    await _handleTrackFailure(index, song, generation: generation);
  }

  final _resolving = <SongFile, Future<bool>>{};

  /// 解析第 [i] 首在线歌并原位换源；队列已变/解析失败
  /// 返回 false。直链已解析但引擎里还是占位静音源时
  /// 只补换源不重解析。换源落点按歌曲对象身份找，
  /// 队列里同 path 重复出现不串到第一首。
  Future<bool> _resolveAndSwap(int i) {
    if (i < 0 || i >= _queue.length) return Future.value(false);
    final song = _queue[i];
    if (!song.isOnline) return Future.value(true);
    if (!_needsResolveOrSwap(song)) return Future.value(true);
    return _resolving.putIfAbsent(song, () async {
      try {
        if (!_isResolved(song)) {
          await OnlineService.resolveMedia(song);
        }
        final at = _queue.indexWhere((s) => identical(s, song));
        if (at < 0) return false;
        await _swapSourceAt(at, song);
        _persistSoon();
        return true;
      } catch (e) {
        AppLog.warn(
          'player online resolve failed source=${song.sourceName}',
          e is OnlineException ? e.message : e,
        );
        return false;
      } finally {
        _resolving.remove(song);
      }
    });
  }

  /// 自动切到未解析/未换源在线歌时补解析续播：先暂停
  /// 引擎，免得占位静音源自己播完推进下一首，与失败
  /// 连跳链叠加刷队；失败走统一收尾（连跳封顶/停曲）。
  Future<void> _resolveCurrentAndPlay(int i, {required int generation}) async {
    if (i < 0 || i >= _queue.length) return;
    final song = _queue[i];
    await _pauseEngineUrgent();
    final ok = await _trackResolving(() => _resolveAndSwap(i));
    if (generation != _generation || !identical(current, song)) return;
    if (!ok) {
      final at = indexOfIdentity(_queue, song);
      if (at < 0) return;
      await _handleTrackFailure(
        at,
        song,
        generation: generation,
        message: '这首歌暂时无法播放',
      );
      return;
    }
    try {
      await _requestFocus();
      await _serializedEngine(() async {
        if (generation != _generation || !identical(current, song)) return;
        final at = _engineIndexOf(song);
        if (at < 0) return;
        await _player.seek(Duration.zero, index: at);
        _resetSustainAnchor();
        await _playNow(generation: generation);
      });
    } catch (e) {
      AppLog.warn('player online resume failed', e);
      if (e is PlayerException && e.code == 0) _onPlaybackError(e);
    }
    notifyListeners();
  }

  /// 预取当前之后两首在线歌的直链并换源，切歌不等待。
  /// 预取失败只记日志不重试、不影响当前播放；换源落点
  /// 按对象身份找，预取期间用户改点新队列时旧对象不
  /// 在新队列里，换源自动作废。
  void _prefetchOnline(int from) {
    if (!_intendedPlaying) return;
    for (var i = from + 1; i <= from + 2 && i < _queue.length; i++) {
      final song = _queue[i];
      if (_needsResolveOrSwap(song)) {
        unawaited(_resolveAndSwap(i));
      }
    }
  }

  /// 以 [songs] 为队列从第 [start] 首开始播。用户点播
  /// 入口（列表任意位置都一样）：先暂停旧引擎并抑制
  /// 索引事件，解析期间旧队列的切歌/ready 事件不许
  /// 污染新队列；连点多首时只有最后一次点播生效，
  /// 先发的解析后完成也作废，不盖掉新点播。
  Future<void> playQueue(List<SongFile> songs, int start) async {
    if (songs.isEmpty) return;
    // 同一对象在队列里重复出现时克隆后续出现：身份标记
    // （点播/失败/重试/引擎真实源）按对象认，共用一个
    // 对象会让第二处占位源被误认已换源、标记互相串。
    // 同 path 不同对象（歌单重复添加）本就各认各的。
    songs = dedupeQueueSongs(songs);
    final generation = ++_generation;
    _resetUserTappedSkips();
    _intendedPlaying = true;
    // 用户点播即新一轮：清换源记录与连跳计数，标记
    // 点播曲——它失败停在该曲，不连跳整队。
    _consecutiveAutoFailures = 0;
    _failedSong = null;
    _userTappedSong = songs[start.clamp(0, songs.length - 1)];
    _sourceRetry.remove(songs[start.clamp(0, songs.length - 1)]);
    _queue = List.unmodifiable(songs);
    _index = start.clamp(0, songs.length - 1);
    final pendingToken = _markPendingEngine(_index);
    final queueList = _queue;
    final startSong = current!;
    _beginSuppressIndexEvents();
    try {
      _publishMediaItem(current!);
      notifyListeners();
      // 先停旧引擎（旁路直达，不被长操作堵）：解析要等
      // 几秒，旧歌继续播会切歌/ready，事件按新队列解释
      // 会误清点播标记、误触发新队列的解析与连跳链。
      await _pauseEngineUrgent();
      if (generation != _generation) return;
      // 起播的在线歌先解析直链再设源，不让用户先听占位静音；
      // 其余在线歌占位 + 预取，整队不逐首等解析。解析是
      // 长等待，不进串行队列，用户暂停不会被它堵住。
      if (startSong.isOnline && !_isResolved(startSong)) {
        await _trackResolving(() => OnlineService.resolveMedia(startSong));
      }
      if (generation != _generation) return;
      await _requestFocus();
      // 设源/模式/seek/起播全进串行队列：与排队中的
      // 增删移/换源逐个执行不交错。执行时复核队列身份：
      // 已被新点播整队替换就作废；只是被暂停（代次变、
      // 队列没换）则设源对齐后停在暂停态，不起播。
      final built = await _serializedEngine(() async {
        if (!identical(_queue, queueList)) return false;
        final at = indexOfIdentity(_queue, current ?? startSong);
        if (at < 0) return false;
        // 先关/开随机再设源：上一队列的随机序不能带进
        // 新队列，顺序模式下队列就是列表原序。
        await _applyModeNow();
        _engineQueue = List.of(_queue);
        _recordEngineSources(_queue);
        await _player.setAudioSources([
          for (final s in _queue) _sourceOf(s),
        ], initialIndex: at);
        // 设源后核对引擎真索引：上一队列残留状态可能让
        // 引擎落在第一首（在线切本地点哪首都播第一首），
        // 不一致就 seek 回点播索引再起播。
        if (_player.currentIndex != null && _player.currentIndex != at) {
          AppLog.warn(
            'player queue index mismatch engine=${_player.currentIndex} '
            'want=$at, seek back',
          );
          await _player.seek(Duration.zero, index: at);
        }
        _lastQueueBuildAt = DateTime.now();
        await _applyModeNow();
        if (generation != _generation || !_intendedPlaying) {
          await _player.pause();
          return true;
        }
        await _playNow(generation: generation);
        return true;
      });
      if (!built || generation != _generation) return;
      _prefetchOnline(_index);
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
      _resetSustainAnchor();
      notifyListeners();
      AppLog.info(
        'player start index=$_index queue=${songs.length} fmt=${current?.extension} durMs=${current?.durationMs}',
      );
      _persistSoon();
    } catch (e) {
      if (generation != _generation) return;
      AppLog.error('player playQueue failed', e);
      final c = current;
      if (c != null && c.isOnline) {
        // 直链已解析但设源加载失败（死链）：走引擎错误
        // 同一入口换源重试，全失败停在该曲提示；重复的
        // errorStream 事件会被 handling 挡掉。
        if (e is PlayerException && e.code == 0 && _isResolved(c)) {
          if (_sourceRetry[c]?.handling != true) {
            _onPlaybackError(e);
          }
          return;
        }
        // 点播曲解析失败：停在该曲提示，不连跳、也不再
        // 抛给界面重复提示。引擎对齐到该曲暂停，用户
        // 可点播放重试或手动下一首。
        _failedSong = c;
        _intendedPlaying = false;
        await _alignEnginePaused(_index, generation: generation);
        if (generation != _generation) return;
        _notifyPlaybackError(e is OnlineException ? e.message : '这首歌暂时无法播放');
        notifyListeners();
        return;
      }
      _intendedPlaying = false;
      rethrow;
    } finally {
      // 先清自己领的 pending 再解除抑制：解除抑制会触发
      // 对账，pending 还在会挡住这次对账、吞掉的切歌
      // 又没人补。令牌校验保证不清新链的 pending。
      _clearPendingEngineIf(_index, token: pendingToken);
      _endSuppressIndexEvents();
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

  /// 模式下发引擎：读执行时的最新模式，排队期间用户
  /// 又切了模式也不会被旧操作覆盖回去。已在串行队列
  /// 内调 [_applyModeNow]，队列外调 [_applyMode] 排队。
  Future<void> _applyModeNow() async {
    await _player.setShuffleModeEnabled(_mode == PlayMode.shuffle);
    await _player.setLoopMode(loopModeFor(_mode));
  }

  Future<void> _applyMode() => _serializedEngine(_applyModeNow);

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
    final removedSongs = [
      for (final s in _queue)
        if (paths.contains(s.path)) s,
    ];
    if (removedSongs.isEmpty) return;
    final cur = current;
    final curRemoved = cur != null && paths.contains(cur.path);
    if (curRemoved) {
      // 当前曲被删：作废在飞的解析/连跳链与 pending
      // 落点标记，点播标记随之清，队尾计数一并清。
      _generation++;
      _resetUserTappedSkips();
      _invalidatePendingEngine();
      if (removedSongs.any((s) => identical(s, _userTappedSong))) {
        _userTappedSong = null;
      }
    }
    // 本地队列先同步更新，引擎移除排队按身份重定位：
    // 排队期间别的增删移已让旧索引指向另一首。
    final oldIndex = _index;
    final removedBeforeCur = _queue
        .take(oldIndex < 0 ? 0 : oldIndex)
        .where((s) => paths.contains(s.path))
        .length;
    _queue = List.unmodifiable(
      _queue.where((s) => !paths.contains(s.path)).toList(),
    );
    if (_queue.isEmpty) {
      _index = -1;
      _intendedPlaying = false;
    } else if (curRemoved) {
      _index = (oldIndex - removedBeforeCur).clamp(0, _queue.length - 1);
      _intendedPlaying = false;
    } else {
      _index = oldIndex - removedBeforeCur;
    }
    final successor = current;
    if (curRemoved && successor != null) {
      _publishMediaItem(successor);
      _resetSustainAnchor();
    }
    notifyListeners();
    await _serializedEngine(() async {
      _beginSuppressIndexEvents();
      try {
        // 按身份逐个在影子里找落点删，删一个影子同步一个。
        for (final song in removedSongs) {
          final at = _engineIndexOf(song);
          if (at < 0) continue;
          await _player.removeAudioSourceAt(at);
          _engineQueue.removeAt(at);
          _engineRealSources.remove(song);
        }
        if (_queue.isEmpty) {
          await _player.stop();
          mediaItem.add(null);
        } else if (curRemoved && successor != null) {
          await _player.pause();
          final at = _engineIndexOf(successor);
          if (at >= 0) await _player.seek(Duration.zero, index: at);
        }
      } catch (e) {
        AppLog.warn('player removePaths failed', e);
        _scheduleEngineRebuild();
      } finally {
        _endSuppressIndexEvents();
      }
    });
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

  /// 队列行唯一键（纯逻辑可测）：同 path 重复出现时按
  /// 出现次序编号，Reorderable/Dismissible 不再撞键。
  /// 注意按出现次序编号在删掉前一处重复时后一处会
  /// 改号，行状态跟着跳；新代码用 [queueRowKeysForSongs]
  /// 按歌曲对象身份取稳定键。
  static List<String> queueRowKeys(List<String> paths) {
    final seen = <String, int>{};
    return [
      for (final path in paths)
        'queue-$path#${seen[path] = (seen[path] ?? 0) + 1}',
    ];
  }

  /// 稳定行键：按歌曲对象身份（克隆出的重复出现是
  /// 不同对象、键不同），移动/删掉别的行（含同 path
  /// 的另一处）键都不变，行状态不串。同一对象万一
  /// 重复出现按次序加后缀兜底不撞键。
  static List<String> queueRowKeysForSongs(List<SongFile> songs) {
    final seen = <int, int>{};
    return [
      for (final s in songs)
        'queue-${s.path}@${identityHashCode(s)}'
            '#${seen[identityHashCode(s)] = (seen[identityHashCode(s)] ?? 0) + 1}',
    ];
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
  /// 同属用户点播：解析失败不进队列直接提示，进队列后
  /// 播放失败停在该曲，绝不往原队列下跳播别的歌。
  Future<void> insertAndPlay(SongFile song) async {
    if (_queue.isEmpty) {
      await playQueue([song], 0);
      return;
    }
    if (current?.path == song.path) {
      await jumpTo(_index);
      return;
    }
    final generation = ++_generation;
    _resetUserTappedSkips();
    _consecutiveAutoFailures = 0;
    _failedSong = null;
    _userTappedSong = song;
    _sourceRetry.remove(song);
    if (_mode == PlayMode.repeatOne) {
      _mode = PlayMode.sequential;
      try {
        await _applyMode();
      } catch (e) {
        AppLog.warn('player insertAndPlay mode failed', e);
      }
      if (generation != _generation) return;
    }
    // 已在队列里的挪到当前之后：等待期间队列可能已变，
    // 按对象身份重定位，不拿旧索引移动/jump。
    final existingSong = _queue.where((s) => s.path == song.path).firstOrNull;
    if (existingSong != null) {
      _userTappedSong = existingSong;
      final from = indexOfIdentity(_queue, existingSong);
      final target = playNextTarget(current: _index, from: from);
      if (target != null) await moveInQueue(from, target);
      if (generation != _generation) return;
      final at = indexOfIdentity(_queue, existingSong);
      if (at < 0) return;
      await jumpTo(at);
      return;
    }
    // 在线歌插入前先解析，解析失败直接抛给界面提示，不进队列。
    if (song.isOnline && !_isResolved(song)) {
      try {
        await _trackResolving(() => OnlineService.resolveMedia(song));
      } catch (_) {
        if (identical(_userTappedSong, song)) _userTappedSong = null;
        rethrow;
      }
      // 解析期间用户改点了别的歌：这首不再插入。
      if (generation != _generation) return;
    }
    // 解析/等待期间同一对象可能已被别的入口放进队列
    // （或当前曲已变成这首）：同曲克隆再插入，身份
    // 标记不与已有那处串；当前已是这首则直接跳过去。
    var insertSong = song;
    if (indexOfIdentity(_queue, song) >= 0) {
      if (identical(current, song)) {
        await jumpTo(_index);
        return;
      }
      insertSong = cloneSong(song);
      _userTappedSong = insertSong;
    }
    final target = insertAfterCurrentTarget(
      current: _index,
      length: _queue.length,
    );
    // 插入落点按后邻歌曲身份记，排队执行时在影子里
    // 重定位；后邻已被删则插到队尾。
    final neighbor = target < _queue.length ? _queue[target] : null;
    final list = List<SongFile>.of(_queue)..insert(target, insertSong);
    _queue = List.unmodifiable(list);
    _adjustPendingForInsert(target);
    notifyListeners();
    await _serializedEngine(() async {
      _beginSuppressIndexEvents();
      try {
        var at = neighbor == null
            ? _engineQueue.length
            : _engineIndexOf(neighbor);
        if (at < 0) at = _engineQueue.length;
        await _player.insertAudioSource(at, _sourceOf(insertSong));
        _engineQueue.insert(at, insertSong);
        if (!insertSong.isOnline || _isResolved(insertSong)) {
          _engineRealSources.add(insertSong);
        }
      } catch (e) {
        AppLog.warn('player insertAndPlay insert failed', e);
        _scheduleEngineRebuild();
        rethrow;
      } finally {
        _endSuppressIndexEvents();
      }
    });
    if (generation != _generation) return;
    final at = indexOfIdentity(_queue, insertSong);
    if (at < 0) return;
    await jumpTo(at);
  }

  /// 跳到队列第 [i] 首从头播放（点当前曲即重播）。
  /// [userInitiated] 为用户亲手点选/手动下一首：该曲
  /// 失败停在该曲提示、绝不换歌；失败连跳链内部传
  /// false，沿用同一代次与连跳计数，封顶后停下提示。
  Future<void> jumpTo(int i, {bool userInitiated = true}) async {
    if (i < 0 || i >= _queue.length) return;
    final song = _queue[i];
    final generation = userInitiated ? ++_generation : _generation;
    if (userInitiated) _resetUserTappedSkips();
    _intendedPlaying = true;
    if (userInitiated) {
      _consecutiveAutoFailures = 0;
      _failedSong = null;
      _userTappedSong = song;
      _sourceRetry.remove(song);
    } else if (!identical(_userTappedSong, song)) {
      // 连跳链已离开点播曲，后面按自动续播口径封顶。
      _userTappedSong = null;
    }
    _index = i;
    final pendingToken = _markPendingEngine(i);
    _publishMediaItem(song);
    _applyLoudnessForCurrent();
    notifyListeners();
    try {
      // 跳到未解析/未换源的在线歌：先暂停引擎（旁路
      // 直达）再解析换源，免得旧歌播完推进/占位静音
      // 自己推进与连跳链叠加；失败走统一收尾（点播
      // 停曲，自动连跳封顶）。解析长等待不进串行队列。
      if (_needsResolveOrSwap(song)) {
        await _pauseEngineUrgent();
        if (generation != _generation) return;
        final at = indexOfIdentity(_queue, song);
        if (at < 0) return;
        final ok = await _trackResolving(() => _resolveAndSwap(at));
        if (generation != _generation) return;
        if (!ok) {
          final failAt = indexOfIdentity(_queue, song);
          if (failAt < 0) return;
          await _handleTrackFailure(
            failAt,
            song,
            generation: generation,
            message: '这首歌暂时无法播放',
          );
          return;
        }
      }
      if (generation != _generation) return;
      await _requestFocus();
      // seek+起播进串行队列，执行时按身份重定位并复查
      // 代次/意图：排队期间暂停/改点/删歌不被旧 seek 覆盖。
      await _serializedEngine(() async {
        if (generation != _generation || !_intendedPlaying) return;
        if (!identical(current, song)) return;
        final at = _engineIndexOf(song);
        if (at < 0) return;
        await _player.seek(Duration.zero, index: at);
        _lastQueueBuildAt = DateTime.now();
        _resetSustainAnchor();
        await _playNow(generation: generation);
      });
      if (generation != _generation) return;
      final at = indexOfIdentity(_queue, song);
      if (at >= 0) _prefetchOnline(at);
      _persistSoon();
    } catch (e) {
      if (generation != _generation) return;
      AppLog.error('player jumpTo failed', e);
      // seek 到死链上抛的源错误走同一换源重试入口，
      // 全失败停曲/封顶，不卡在错误态。
      if (e is PlayerException && e.code == 0) _onPlaybackError(e);
    } finally {
      // 只清自己领的 pending：连跳/新点播已领新 token
      // 时不清新链的落点标记。
      _clearPendingEngineIf(i, token: pendingToken);
      notifyListeners();
    }
  }

  /// 拖动排序：[to] 为移动后的最终索引。随机播放下队列顺序
  /// 不决定实际播放次序，手动排序即切回顺序播放让新顺序生效；
  /// 返回是否因此切换了模式。
  Future<bool> moveInQueue(int from, int to) async {
    if (from < 0 || from >= _queue.length) return false;
    final target = to.clamp(0, _queue.length - 1);
    if (target == from) return false;
    final song = _queue[from];
    final list = List<SongFile>.of(_queue);
    list.insert(target, list.removeAt(from));
    _queue = List.unmodifiable(list);
    _index = indexAfterMove(current: _index, from: from, to: target);
    _adjustPendingForMove(from, target);
    final switched = _mode == PlayMode.shuffle;
    if (switched) _mode = PlayMode.sequential;
    notifyListeners();
    await _serializedEngine(() async {
      _beginSuppressIndexEvents();
      try {
        // 按身份在影子里重定位起点，落点按本地队列里
        // 这首的最终位置钳到影子长度内：排队期间别的
        // 增删移已让入队时的 from/to 指向错位。
        final engineFrom = _engineIndexOf(song);
        if (engineFrom < 0) {
          _scheduleEngineRebuild();
          return;
        }
        final localAt = indexOfIdentity(_queue, song);
        final engineTo = (localAt < 0 ? target : localAt).clamp(
          0,
          _engineQueue.length - 1,
        );
        if (engineFrom != engineTo) {
          await _player.moveAudioSource(engineFrom, engineTo);
          _engineQueue.insert(engineTo, _engineQueue.removeAt(engineFrom));
        }
        if (switched) await _applyModeNow();
      } catch (e) {
        AppLog.warn('player moveInQueue failed', e);
        _scheduleEngineRebuild();
      } finally {
        _endSuppressIndexEvents();
      }
    });
    _persistSoon();
    notifyListeners();
    return switched;
  }

  /// 长按设为下一首播放：把第 [i] 首挪到当前曲之后。
  /// 随机/单曲循环下「下一首」都不会按队列走，手动指定即
  /// 切回顺序播放；返回是否因此切换了模式。
  Future<bool> playNextInQueue(int i) async {
    if (i < 0 || i >= _queue.length) return false;
    final song = _queue[i];
    if (playNextTarget(current: _index, from: i) == null) return false;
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
    // 模式下发等待期间队列可能已变：按身份重定位再算落点。
    final from = indexOfIdentity(_queue, song);
    if (from < 0) return switched;
    final target = playNextTarget(current: _index, from: from);
    if (target != null) await moveInQueue(from, target);
    return switched;
  }

  /// 左滑移除队列第 [i] 首。移除正在播的：有下一首则顶上来
  /// 从头播（原本暂停则停在开头不自动播）；移除的是队列末尾
  /// 正在播的则停播指向新末尾；队列移除空则停播清空当前曲。
  /// 顶上来的下一首是在线占位源时先解析换源再播，解析
  /// 失败按自动续播口径连跳封顶，不播静音源刷队。
  Future<void> removeFromQueue(int i) async {
    if (i < 0 || i >= _queue.length) return;
    final wasCurrent = i == _index;
    final wasIntendedPlaying = _intendedPlaying;
    final removed = _queue[i];
    final generation = wasCurrent ? ++_generation : _generation;
    if (wasCurrent) {
      _resetUserTappedSkips();
      if (identical(_userTappedSong, removed)) _userTappedSong = null;
      _consecutiveAutoFailures = 0;
      _failedSong = null;
    }
    final list = List<SongFile>.of(_queue)..removeAt(i);
    _queue = List.unmodifiable(list);
    _index = indexAfterRemove(
      current: _index,
      removed: i,
      newLength: _queue.length,
    );
    if (!wasCurrent) _adjustPendingForRemove(i);
    final hasSuccessor = wasCurrent && i < _queue.length;
    if (_queue.isEmpty || (wasCurrent && !hasSuccessor)) {
      _intendedPlaying = false;
    }
    if (wasCurrent && _queue.isNotEmpty) {
      _publishMediaItem(_queue[_index]);
    }
    final pendingToken = (wasCurrent && _queue.isNotEmpty)
        ? _markPendingEngine(_index)
        : null;
    final successor = current;
    notifyListeners();
    await _serializedEngine(() async {
      _beginSuppressIndexEvents();
      try {
        // 按身份在影子里重定位被删落点，顶上来的歌
        // 同样按身份 seek，不拿入队时的旧索引。
        final at = _engineIndexOf(removed);
        if (at >= 0) {
          await _player.removeAudioSourceAt(at);
          _engineQueue.removeAt(at);
        }
        _engineRealSources.remove(removed);
        if (_queue.isEmpty) {
          await _player.stop();
          mediaItem.add(null);
        } else if (wasCurrent && successor != null) {
          final seekAt = _engineIndexOf(successor);
          if (seekAt >= 0) {
            await _player.seek(Duration.zero, index: seekAt);
          }
          _resetSustainAnchor();
        }
      } catch (e) {
        AppLog.warn('player removeFromQueue failed', e);
        _scheduleEngineRebuild();
      } finally {
        _endSuppressIndexEvents();
      }
    });
    if (wasCurrent) {
      _clearPendingEngineIf(_index, token: pendingToken);
      _reconcileEngineIndex();
    }
    if (wasCurrent && _queue.isNotEmpty && generation == _generation) {
      if (hasSuccessor && wasIntendedPlaying) {
        _intendedPlaying = true;
        if (_needsResolveOrSwap(_queue[_index])) {
          await _resolveCurrentAndPlay(_index, generation: generation);
        } else {
          _prefetchOnline(_index);
          await _playEngine();
        }
      } else {
        await _pauseEngineUrgent();
      }
    }
    _persistSoon();
    notifyListeners();
  }

  Future<void> toggle() async {
    if (current == null) return;
    // 按意图判：解析/换源期间引擎是暂停的，但用户这时
    // 点按钮是想停下取消，不是再触发一轮解析。
    if (_intendedPlaying) {
      await pause();
    } else {
      await _resumeCurrent();
    }
    notifyListeners();
  }

  /// 用户点播放恢复当前曲（恢复态/失败停曲后重试都算
  /// 用户点播）：这首失败停在该曲提示、绝不换歌；重试
  /// 预算刷新。占位源先解析换源保住进度，解析失败停
  /// 在暂停态提示。
  Future<void> _resumeCurrent() async {
    final song = current;
    if (song == null) return;
    final generation = ++_generation;
    _resetUserTappedSkips();
    _userTappedSong = song;
    _failedSong = null;
    _consecutiveAutoFailures = 0;
    _sourceRetry.remove(song);
    _intendedPlaying = true;
    final pendingToken = _markPendingEngine(_index);
    try {
      Duration? seekPos;
      if (_needsResolveOrSwap(song)) {
        seekPos = _player.position;
        final at = indexOfIdentity(_queue, song);
        if (at < 0) return;
        final ok = await _trackResolving(() => _resolveAndSwap(at));
        if (generation != _generation) return;
        if (!ok) {
          _intendedPlaying = false;
          _failedSong = song;
          final failAt = indexOfIdentity(_queue, song);
          if (failAt >= 0) {
            await _alignEnginePaused(failAt, generation: generation);
          }
          if (generation != _generation) return;
          _notifyPlaybackError('这首歌暂时无法播放');
          notifyListeners();
          return;
        }
      } else if (_player.processingState == ProcessingState.completed) {
        // 队列播完停在 completed，直接 play 不会从头播，先回到开头。
        seekPos = Duration.zero;
      }
      if (generation != _generation) return;
      await _requestFocus();
      // 恢复 seek+起播进串行队列，带曲目标识：排队
      // 期间改点/暂停/删歌，旧恢复 seek 不落到新歌上。
      await _serializedEngine(() async {
        if (generation != _generation || !_intendedPlaying) return;
        if (!identical(current, song)) return;
        final at = _engineIndexOf(song);
        if (at < 0) return;
        if (seekPos != null) await _player.seek(seekPos, index: at);
        _resetSustainAnchor();
        await _playNow(generation: generation);
      });
      if (generation != _generation) return;
      final at = indexOfIdentity(_queue, song);
      if (at >= 0) _prefetchOnline(at);
    } catch (e) {
      if (generation != _generation) return;
      AppLog.warn('player resume failed', e);
      if (e is PlayerException && e.code == 0) {
        _onPlaybackError(e);
      } else {
        _intendedPlaying = false;
      }
    } finally {
      _clearPendingEngineIf(_index, token: pendingToken);
      notifyListeners();
    }
  }

  /// 排队 seek 带曲目标识：入队时记当前曲身份，执行
  /// 时当前曲已换就作废，不把旧歌的进度 seek 到新歌；
  /// 落点按身份在影子里重定位。
  Future<void> _seekCurrentQueued(Duration pos) async {
    final song = current;
    if (song == null) return;
    await _serializedEngine(() async {
      if (!identical(current, song)) return;
      final at = _engineIndexOf(song);
      if (at < 0) return;
      await _player.seek(pos, index: at);
    });
    _resetSustainAnchor();
    _persistSoon();
  }

  Future<void> seekTo(Duration pos) => _seekCurrentQueued(pos);

  @override
  Future<void> play() => _resumeCurrent();

  @override
  Future<void> pause() async {
    // 用户暂停作废在飞的解析/连跳链，免得暂停后链条
    // 继续换歌或自己开播。
    _generation++;
    _resetUserTappedSkips();
    _invalidatePendingEngine();
    _intendedPlaying = false;
    _resumeAfterInterruption = false;
    AppLog.info(
      'player pause index=$_index posMs=${_player.position.inMilliseconds}',
    );
    // 暂停旁路直达引擎，不被排队中的长操作堵住；
    // 排队旧操作靠代次/意图/身份复查作废或对齐。
    await _pauseEngineUrgent();
    unawaited(_abandonFocus());
    _persistSoon();
    notifyListeners();
  }

  @override
  Future<void> seek(Duration position) => _seekCurrentQueued(position);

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
    await _engineSkip(next: true);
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
    await _engineSkip(next: false);
  }

  /// 随机/单曲下手动下一首/上一首走引擎 seek：落点认作
  /// 用户点播（失败零跳），与顺序模式 jumpTo 同口径。
  Future<void> _engineSkip({required bool next}) async {
    _generation++;
    _pendingUserTappedSkips++;
    _userTappedSkipAt = DateTime.now();
    _consecutiveAutoFailures = 0;
    _failedSong = null;
    _intendedPlaying = true;
    final generation = _generation;
    final beforeIndex = _player.currentIndex;
    try {
      await _requestFocus();
      await _serializedEngine(() async {
        if (generation != _generation) return;
        if (next) {
          await _player.seekToNext();
        } else {
          await _player.seekToPrevious();
        }
        await _playNow(generation: generation);
      });
      // 队尾/单曲队列 seek 没产生切歌事件（索引没变且
      // 已 completed 或只有一首）：计数残留清掉，免得
      // 下一次自然切歌被误认用户点播。事件正常到达时
      // 索引已变，计数由切歌处理消费，不在这里动。
      if (_player.currentIndex == beforeIndex &&
          (_queue.length <= 1 ||
              _player.processingState == ProcessingState.completed)) {
        _consumeUserTappedSkip();
      }
    } catch (e) {
      _consumeUserTappedSkip();
      AppLog.warn('player engine skip failed', e);
      if (e is PlayerException && e.code == 0) _onPlaybackError(e);
    }
    notifyListeners();
  }

  /// 通知栏右「关闭」：暂停并收起通知栏/前台服务，
  /// 队列与进度保留，回应用点播放可续播（不销毁引擎）。
  @override
  Future<void> stop() async {
    _clearSleepTimer();
    _generation++;
    _resetUserTappedSkips();
    _invalidatePendingEngine();
    _intendedPlaying = false;
    _resumeAfterInterruption = false;
    await _pauseEngineUrgent();
    unawaited(_abandonFocus());
    _persistSoon();
    await super.stop();
    notifyListeners();
  }
}
