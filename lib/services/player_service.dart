import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:mingcute_flutter/mingcute_static.dart';
import 'package:just_audio/just_audio.dart';

import '../models/song_file.dart';
import 'app_log.dart';
import 'cache_service.dart';
import 'media_tags_service.dart';

/// 播放模式：顺序 / 随机 / 单曲循环，点按循环切换。
enum PlayMode { sequential, shuffle, repeatOne }

extension PlayModeLabel on PlayMode {
  String get label => switch (this) {
    PlayMode.sequential => '顺序播放',
    PlayMode.shuffle => '随机播放',
    PlayMode.repeatOne => '单曲循环',
  };

  PlayMode get next => switch (this) {
    PlayMode.sequential => PlayMode.shuffle,
    PlayMode.shuffle => PlayMode.repeatOne,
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
      onError: (Object e) => AppLog.warn(
        'player decoder error fmt=${current?.extension} '
        'posMs=${_player.position.inMilliseconds}',
        e,
      ),
    );
    _player.currentIndexStream.listen((i) {
      if (i != null && i >= 0 && i < _queue.length) {
        _index = i;
        _publishMediaItem(_queue[i]);
      }
      notifyListeners();
    });
    _player.playerStateStream.listen((_) => notifyListeners());
    // 进度通知降频：positionStream 高频回调会让迷你条/列表行反复重建，
    // FLAC 播放时叠加液态玻璃与均衡器动画抢主线程，听感卡顿。
    _player.positionStream.listen((pos) {
      if ((pos - _lastNotifiedPosition).abs() >=
          const Duration(milliseconds: 400)) {
        _lastNotifiedPosition = pos;
        notifyListeners();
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
  }

  final AudioPlayer _player = AudioPlayer();
  List<SongFile> _queue = const [];
  int _index = -1;
  PlayMode _mode = PlayMode.sequential;
  bool _intendedPlaying = false;
  Duration _lastNotifiedPosition = Duration.zero;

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

  MediaItem _mediaItemOf(SongFile s, {Uri? artUri}) => MediaItem(
    id: s.path,
    title: s.title.isEmpty ? s.displayName : s.title,
    artist: s.artist.isEmpty ? null : s.artist,
    album: s.album.isEmpty ? null : s.album,
    duration: Duration(milliseconds: s.durationMs),
    artUri: artUri,
  );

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
  }

  Future<void> _attachCover(SongFile s) async {
    try {
      final bytes = await CoverArtService.load(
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
      final file = File('${coverDir.path}/${s.id}_${s.sizeBytes}.jpg');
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
          MediaControl.skipToPrevious,
          if (_player.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: switch (_player.processingState) {
          ProcessingState.idle => AudioProcessingState.idle,
          ProcessingState.loading => AudioProcessingState.loading,
          ProcessingState.buffering => AudioProcessingState.buffering,
          ProcessingState.ready => AudioProcessingState.ready,
          ProcessingState.completed => AudioProcessingState.completed,
        },
        playing:
            _intendedPlaying &&
            _player.processingState != ProcessingState.completed,
        // 切歌 loading 期间 just_audio playing 会短暂变 false，
        // 若如实广播，audio_service 会退出再进入前台服务，
        // HyperOS 上该循环触发 ANR 杀进程；以意图为准。
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: _index,
      ),
    );
  }

  /// 以 [songs] 为队列从第 [start] 首开始播。
  Future<void> playQueue(List<SongFile> songs, int start) async {
    if (songs.isEmpty) return;
    _intendedPlaying = true;
    _queue = List.unmodifiable(songs);
    _index = start.clamp(0, songs.length - 1);
    try {
      _publishMediaItem(current!);
      await _player.setAudioSources([
        for (final s in songs) AudioSource.file(s.path),
      ], initialIndex: _index);
      await _applyMode();
      notifyListeners();
      AppLog.info(
        'player start index=$_index queue=${songs.length} fmt=${current?.extension} durMs=${current?.durationMs}',
      );
      await _player.play();
    } catch (e) {
      AppLog.warn('player playQueue failed', e);
      rethrow;
    }
  }

  /// 模式→just_audio 循环方式。顺序/随机播到队列末尾就停住
  /// （LoopMode.off，just_audio 队列内自动切下一首），
  /// 不整队循环；只有单曲循环才 LoopMode.one。
  static LoopMode loopModeFor(PlayMode mode) =>
      mode == PlayMode.repeatOne ? LoopMode.one : LoopMode.off;

  Future<void> _applyMode() async {
    await _player.setShuffleModeEnabled(_mode == PlayMode.shuffle);
    await _player.setLoopMode(loopModeFor(_mode));
  }

  Future<void> cycleMode() async {
    _mode = _mode.next;
    await _applyMode();
    notifyListeners();
  }

  Future<void> setMode(PlayMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    await _applyMode();
    notifyListeners();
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
    notifyListeners();
  }

  Future<void> toggle() async {
    if (current == null) return;
    if (_player.playing) {
      _intendedPlaying = false;
      AppLog.info(
        'player pause index=$_index posMs=${_player.position.inMilliseconds}',
      );
      await _player.pause();
    } else {
      // 队列播完停在 completed，直接 play 不会从头播，先回到开头。
      if (_player.processingState == ProcessingState.completed) {
        await _player.seek(Duration.zero, index: _index);
      }
      _intendedPlaying = true;
      await _player.play();
    }
    notifyListeners();
  }

  Future<void> seekTo(Duration pos) => _player.seek(pos);

  @override
  Future<void> play() async {
    _intendedPlaying = true;
    if (_player.processingState == ProcessingState.completed) {
      await _player.seek(Duration.zero, index: _index);
    }
    await _player.play();
  }

  @override
  Future<void> pause() {
    _intendedPlaying = false;
    return _player.pause();
  }

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> skipToNext() => _player.seekToNext();

  @override
  Future<void> skipToPrevious() => _player.seekToPrevious();

  @override
  Future<void> stop() async {
    _intendedPlaying = false;
    await _player.stop();
    await super.stop();
  }
}
