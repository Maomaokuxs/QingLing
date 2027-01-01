import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:just_audio/just_audio.dart';
import 'package:song_dedup/services/player_service.dart';

void main() {
  group('PlayMode', () {
    test('点按循环：顺序→随机→单曲循环→顺序', () {
      expect(PlayMode.sequential.next, PlayMode.shuffle);
      expect(PlayMode.shuffle.next, PlayMode.repeatAll);
      expect(PlayMode.repeatAll.next, PlayMode.repeatOne);
      expect(PlayMode.repeatOne.next, PlayMode.sequential);
    });

    test('队列末尾完成：顺序/随机停住不整队循环，单曲循环才循环', () {
      expect(PlayerService.loopModeFor(PlayMode.sequential), LoopMode.off);
      expect(PlayerService.loopModeFor(PlayMode.shuffle), LoopMode.off);
      expect(PlayerService.loopModeFor(PlayMode.repeatAll), LoopMode.all);
      expect(PlayerService.loopModeFor(PlayMode.repeatOne), LoopMode.one);
    });

    test('标签齐全', () {
      expect(PlayMode.sequential.label, '顺序播放');
      expect(PlayMode.shuffle.label, '随机播放');
      expect(PlayMode.repeatAll.label, '列表循环');
      expect(PlayMode.repeatOne.label, '单曲循环');
      expect(PlayMode.sequential.shortLabel, '顺序');
      expect(PlayMode.repeatAll.shortLabel, '列表循环');
    });
  });

  group('播放队列索引', () {
    test('移动：当前曲跟随、跨过当前曲反向挪一位、其余不变', () {
      expect(PlayerService.indexAfterMove(current: 2, from: 2, to: 5), 5);
      expect(PlayerService.indexAfterMove(current: 2, from: 0, to: 4), 1);
      expect(PlayerService.indexAfterMove(current: 2, from: 4, to: 0), 3);
      expect(PlayerService.indexAfterMove(current: 2, from: 3, to: 5), 2);
      expect(PlayerService.indexAfterMove(current: 2, from: 0, to: 1), 2);
    });

    test('移除：当前曲指向下一首、末尾指向新末尾、空队列为 -1', () {
      expect(
        PlayerService.indexAfterRemove(current: 2, removed: 2, newLength: 4),
        2,
      );
      expect(
        PlayerService.indexAfterRemove(current: 4, removed: 4, newLength: 4),
        3,
      );
      expect(
        PlayerService.indexAfterRemove(current: 2, removed: 0, newLength: 4),
        1,
      );
      expect(
        PlayerService.indexAfterRemove(current: 2, removed: 3, newLength: 4),
        2,
      );
      expect(
        PlayerService.indexAfterRemove(current: 0, removed: 0, newLength: 0),
        -1,
      );
    });

    test('设为下一首：当前/已是下一首不动，其余落到当前之后一位', () {
      expect(PlayerService.playNextTarget(current: 2, from: 2), isNull);
      expect(PlayerService.playNextTarget(current: 2, from: 3), isNull);
      expect(PlayerService.playNextTarget(current: 2, from: 5), 3);
      expect(PlayerService.playNextTarget(current: 2, from: 0), 2);
      // 当前是末尾时从前面挪：落点为末尾（当前之后一位）。
      expect(PlayerService.playNextTarget(current: 4, from: 0), 4);
    });
  });

  group('播放状态持久化', () {
    SongFile song(String path, int durMs) => SongFile(
      id: 1,
      path: path,
      displayName: path,
      title: path,
      artist: '歌手',
      album: '专辑',
      durationMs: durMs,
      sizeBytes: 1000,
      extension: 'flac',
    );

    test('队列/当前歌/进度/模式往返一致', () {
      final raw = jsonEncode(
        PlayerService.encodePlaybackState(
          queue: [song('/a.flac', 200000), song('/b.flac', 180000)],
          index: 1,
          position: const Duration(seconds: 42),
          mode: PlayMode.repeatAll,
        ),
      );
      final saved = PlayerService.decodePlaybackState(raw)!;
      expect(saved.queue.map((e) => e.path), ['/a.flac', '/b.flac']);
      expect(saved.index, 1);
      expect(saved.position, const Duration(seconds: 42));
      expect(saved.mode, PlayMode.repeatAll);
    });

    test('损坏/空状态返回 null，未知模式回退顺序，贴近结尾从头', () {
      expect(PlayerService.decodePlaybackState(null), isNull);
      expect(PlayerService.decodePlaybackState(''), isNull);
      expect(PlayerService.decodePlaybackState('not json'), isNull);
      expect(
        PlayerService.decodePlaybackState('{"queue":[],"index":0}'),
        isNull,
      );
      final raw = jsonEncode({
        'queue': [song('/a.flac', 100000).toJson()],
        'index': 9,
        'positionMs': 99900,
        'mode': 'unknown',
      });
      final saved = PlayerService.decodePlaybackState(raw)!;
      expect(saved.index, 0);
      expect(saved.position, Duration.zero);
      expect(saved.mode, PlayMode.sequential);
    });
  });

  group('搜索点歌插入落点', () {
    test('当前曲之后一位，队列空为 0，末尾之后不越界', () {
      expect(PlayerService.insertAfterCurrentTarget(current: 2, length: 5), 3);
      expect(PlayerService.insertAfterCurrentTarget(current: -1, length: 0), 0);
      expect(PlayerService.insertAfterCurrentTarget(current: 4, length: 5), 5);
    });
  });

  group('顺序播放按列表顺序', () {
    test('下一首即列表下一首，末尾停住，列表循环回头', () {
      expect(
        PlayerService.sequentialNextIndex(
          mode: PlayMode.sequential,
          current: 2,
          length: 30,
        ),
        3,
      );
      expect(
        PlayerService.sequentialNextIndex(
          mode: PlayMode.sequential,
          current: 29,
          length: 30,
        ),
        isNull,
      );
      expect(
        PlayerService.sequentialNextIndex(
          mode: PlayMode.repeatAll,
          current: 29,
          length: 30,
        ),
        0,
      );
      expect(
        PlayerService.sequentialPrevIndex(
          mode: PlayMode.sequential,
          current: 2,
          length: 30,
        ),
        1,
      );
      expect(
        PlayerService.sequentialNextIndex(
          mode: PlayMode.shuffle,
          current: 2,
          length: 30,
        ),
        isNull,
      );
    });
  });

  group('直链失败换源决策', () {
    test('升级的 https 先回退原 http', () {
      final plan = PlayerService.planSourceRetry(
        failedUrl: 'https://cdn.example.com/a.mp3?sign=1',
        upgraded: true,
        triedUrls: {'https://cdn.example.com/a.mp3?sign=1'},
        reResolveAttempts: 0,
      );
      expect(plan.retryUrl, 'http://cdn.example.com/a.mp3?sign=1');
      expect(plan.reResolve, isFalse);
    });

    test('原 http 已试过则换源重解析', () {
      final plan = PlayerService.planSourceRetry(
        failedUrl: 'http://cdn.example.com/a.mp3',
        upgraded: false,
        triedUrls: {
          'https://cdn.example.com/a.mp3',
          'http://cdn.example.com/a.mp3',
        },
        reResolveAttempts: 0,
      );
      expect(plan.retryUrl, isNull);
      expect(plan.reResolve, isTrue);
    });

    test('原生 https 失败直接换源，不降级', () {
      final plan = PlayerService.planSourceRetry(
        failedUrl: 'https://cdn.example.com/a.mp3',
        upgraded: false,
        triedUrls: {'https://cdn.example.com/a.mp3'},
        reResolveAttempts: 1,
      );
      expect(plan.retryUrl, isNull);
      expect(plan.reResolve, isTrue);
    });

    test('重解析达上限放弃', () {
      final plan = PlayerService.planSourceRetry(
        failedUrl: 'http://cdn.example.com/a.mp3',
        upgraded: false,
        triedUrls: {'http://cdn.example.com/a.mp3'},
        reResolveAttempts: PlayerService.maxReResolves,
      );
      expect(plan.retryUrl, isNull);
      expect(plan.reResolve, isFalse);
    });
  });

  group('失败连跳上限', () {
    test('用户点播的歌失败不跳，停在该曲', () {
      expect(
        PlayerService.shouldSkipAfterFailure(
          userTapped: true,
          consecutiveFailures: 1,
          hasNext: true,
        ),
        isFalse,
      );
    });

    test('自动续播连跳封顶，超限停下', () {
      for (var n = 1; n <= PlayerService.maxConsecutiveAutoSkips; n++) {
        expect(
          PlayerService.shouldSkipAfterFailure(
            userTapped: false,
            consecutiveFailures: n,
            hasNext: true,
          ),
          isTrue,
        );
      }
      expect(
        PlayerService.shouldSkipAfterFailure(
          userTapped: false,
          consecutiveFailures: PlayerService.maxConsecutiveAutoSkips + 1,
          hasNext: true,
        ),
        isFalse,
      );
    });

    test('没有下一首不跳', () {
      expect(
        PlayerService.shouldSkipAfterFailure(
          userTapped: false,
          consecutiveFailures: 1,
          hasNext: false,
        ),
        isFalse,
      );
    });

    test('点播判定与队列位置无关，第二首起同样零跳', () {
      // 点播标记按歌曲 path 记、不看索引：列表第 1 首
      // 与第 2 首往下失败都停在该曲。
      for (final consecutive in [1, 2, 3]) {
        expect(
          PlayerService.shouldSkipAfterFailure(
            userTapped: true,
            consecutiveFailures: consecutive,
            hasNext: true,
          ),
          isFalse,
        );
      }
    });
  });

  group('持续播放才清失败状态', () {
    test('刚起播/占位静音不算真播起来', () {
      expect(
        PlayerService.reachedSustainedPlayback(
          anchor: Duration.zero,
          position: const Duration(seconds: 1),
        ),
        isFalse,
      );
      expect(
        PlayerService.reachedSustainedPlayback(
          anchor: const Duration(seconds: 30),
          position: const Duration(seconds: 35),
        ),
        isFalse,
      );
    });

    test('真实源播满阈值才算', () {
      expect(
        PlayerService.reachedSustainedPlayback(
          anchor: Duration.zero,
          position: PlayerService.sustainedPlaybackThreshold,
        ),
        isTrue,
      );
      expect(
        PlayerService.reachedSustainedPlayback(
          anchor: const Duration(seconds: 30),
          position:
              const Duration(seconds: 30) +
              PlayerService.sustainedPlaybackThreshold,
        ),
        isTrue,
      );
    });
  });

  group('解析/换源需求判定', () {
    test('未解析在线歌需要解析', () {
      expect(
        PlayerService.needsResolveOrSwap(
          isOnline: true,
          resolved: false,
          engineReal: false,
        ),
        isTrue,
      );
    });

    test('直链已解析但引擎还是占位源需要补换源', () {
      expect(
        PlayerService.needsResolveOrSwap(
          isOnline: true,
          resolved: true,
          engineReal: false,
        ),
        isTrue,
      );
    });

    test('已解析且引擎已是真实源不再处理', () {
      expect(
        PlayerService.needsResolveOrSwap(
          isOnline: true,
          resolved: true,
          engineReal: true,
        ),
        isFalse,
      );
    });

    test('本地歌不需要解析换源', () {
      expect(
        PlayerService.needsResolveOrSwap(
          isOnline: false,
          resolved: false,
          engineReal: false,
        ),
        isFalse,
      );
    });
  });

  group('在线切本地索引不串线', () {
    bool stale({
      PlayMode mode = PlayMode.sequential,
      int current = 7,
      int event = 0,
      bool nextUserTapped = false,
      Duration sinceBuild = const Duration(seconds: 1),
    }) => PlayerService.isStaleIndexEvent(
      mode: mode,
      current: current,
      event: event,
      length: 20,
      nextUserTapped: nextUserTapped,
      sinceBuild: sinceBuild,
    );

    test('切本地点任意首后报第一首是陈旧事件，忽略', () {
      // 在线播着切本地点第 8 首，建队列后引擎残留事件
      // 报 0：不能把点播索引改回第一首。
      expect(stale(), isTrue);
      expect(stale(current: 1), isTrue);
      expect(stale(current: 19), isTrue);
    });

    test('自然推进到下一首不是陈旧事件', () {
      expect(stale(event: 8), isFalse);
      expect(stale(mode: PlayMode.repeatAll, current: 19, event: 0), isFalse);
    });

    test('手动切歌落点与窗口外事件不拦截', () {
      expect(stale(nextUserTapped: true), isFalse);
      expect(stale(sinceBuild: const Duration(seconds: 16)), isFalse);
      expect(stale(mode: PlayMode.shuffle), isFalse);
    });
  });

  group('自动续播索引对账', () {
    bool reconcile({
      int? engineIndex = 8,
      int currentIndex = 7,
      int suppressCount = 0,
      bool restoring = false,
      int? pendingIndex,
      Duration pendingAge = Duration.zero,
    }) => PlayerService.shouldReconcileEngineIndex(
      engineIndex: engineIndex,
      currentIndex: currentIndex,
      queueLength: 20,
      suppressCount: suppressCount,
      restoring: restoring,
      pendingIndex: pendingIndex,
      pendingAge: pendingAge,
    );

    test('引擎已自动推进到下一首：认引擎补切歌，元数据跟随', () {
      // 切歌事件在换源抑制期被吞后，引擎在播第 9 首而
      // 界面还停在第 8 首：对账必须认引擎。
      expect(reconcile(), isTrue);
      // 推进后引擎暂停/报错（位置流停发）同样认，不要求
      // 引擎 playing——旧对账漏的就是这一路。
      expect(reconcile(engineIndex: 9), isTrue);
    });

    test('索引一致/越界/抑制期/恢复期不对账', () {
      expect(reconcile(engineIndex: 7), isFalse);
      expect(reconcile(engineIndex: null), isFalse);
      expect(reconcile(engineIndex: 20), isFalse);
      expect(reconcile(engineIndex: -1), isFalse);
      expect(reconcile(suppressCount: 1), isFalse);
      expect(reconcile(restoring: true), isFalse);
    });

    test('跳播在飞不把点播索引拽回旧歌，超时后认引擎', () {
      // 界面已切到点播的第 8 首、引擎还没落点仍报旧索引：
      // 未超时不对账；超时说明跳播没落地，认引擎真值。
      expect(
        reconcile(
          engineIndex: 3,
          pendingIndex: 7,
          pendingAge: const Duration(seconds: 5),
        ),
        isFalse,
      );
      expect(
        reconcile(
          engineIndex: 3,
          pendingIndex: 7,
          pendingAge: const Duration(seconds: 31),
        ),
        isTrue,
      );
      // 旧跳播的 pending 与当前索引无关时不挡对账。
      expect(reconcile(pendingIndex: 3), isTrue);
    });
  });

  test('抑制租约过期判定', () {
    expect(
      PlayerService.isSuppressStale(
        suppressCount: 1,
        age: const Duration(seconds: 31),
      ),
      isTrue,
    );
    expect(
      PlayerService.isSuppressStale(
        suppressCount: 1,
        age: const Duration(seconds: 5),
      ),
      isFalse,
    );
    expect(
      PlayerService.isSuppressStale(
        suppressCount: 0,
        age: const Duration(minutes: 5),
      ),
      isFalse,
    );
  });

  group('同曲重复入队', () {
    test('队列行键按出现次序编号不撞键', () {
      expect(PlayerService.queueRowKeys(['/a.flac', '/b.flac', '/a.flac']), [
        'queue-/a.flac#1',
        'queue-/b.flac#1',
        'queue-/a.flac#2',
      ]);
      expect(PlayerService.queueRowKeys([]), isEmpty);
    });
  });

  group('同曲重复身份与稳定行键', () {
    SongFile song(String path) => SongFile(
      id: 1,
      path: path,
      displayName: path,
      title: path,
      artist: '歌手',
      album: '专辑',
      durationMs: 100000,
      sizeBytes: 1000,
      extension: 'flac',
    );

    test('同一对象重复入队克隆后续出现，同 path 不同对象不克隆', () {
      final a = song('/a.flac');
      final b = song('/a.flac');
      final deduped = PlayerService.dedupeQueueSongs([a, b, a]);
      expect(identical(deduped[0], a), isTrue);
      expect(identical(deduped[1], b), isTrue);
      expect(identical(deduped[2], a), isFalse);
      expect(deduped[2].path, '/a.flac');
    });

    test('按身份找索引不串到同 path 第一处', () {
      final a = song('/a.flac');
      final b = song('/a.flac');
      expect(PlayerService.indexOfIdentity([a, b], b), 1);
      expect(PlayerService.indexOfIdentity([a, b], song('/a.flac')), -1);
    });

    test('行键按身份稳定：删掉同 path 前一处后一处不改号', () {
      final a = song('/a.flac');
      final b = song('/a.flac');
      final c = song('/c.flac');
      final before = PlayerService.queueRowKeysForSongs([a, b, c]);
      final after = PlayerService.queueRowKeysForSongs([b, c]);
      expect(before[1], after[0]);
      expect(before[2], after[1]);
      expect(before.toSet().length, 3);
      // 移动后键跟随歌曲不跟随位置。
      final moved = PlayerService.queueRowKeysForSongs([c, a, b]);
      expect(moved[1], before[0]);
      expect(moved[2], before[1]);
    });
  });

  group('媒体项重建保留', () {
    MediaItem item({
      String id = '/a.flac',
      Duration? duration,
      Uri? artUri,
      Map<String, dynamic>? extras,
    }) => MediaItem(
      id: id,
      title: '歌',
      duration: duration,
      artUri: artUri,
      extras: extras,
    );

    test('封面补发保留引擎时长与歌词，歌词补发保留封面', () {
      final previous = item(
        duration: const Duration(seconds: 213),
        artUri: Uri.file('/tmp/old.jpg'),
        extras: {'occurrence': 1, 'lyricInfo': '歌词'},
      );
      final cover = PlayerService.preservedMediaItem(
        base: item(
          duration: const Duration(seconds: 200),
          extras: {'occurrence': 1},
        ),
        previous: previous,
        artUri: Uri.file('/tmp/new.jpg'),
      );
      expect(cover.duration, const Duration(seconds: 213));
      expect(cover.artUri, Uri.file('/tmp/new.jpg'));
      expect(cover.extras?['lyricInfo'], '歌词');
      final lyrics = PlayerService.preservedMediaItem(
        base: item(extras: {'occurrence': 1}),
        previous: cover,
        lyricInfo: '新歌词',
      );
      expect(lyrics.artUri, Uri.file('/tmp/new.jpg'));
      expect(lyrics.duration, const Duration(seconds: 213));
      expect(lyrics.extras?['lyricInfo'], '新歌词');
    });

    test('时长回填覆盖时长但保留封面歌词，换歌不保留', () {
      final previous = item(
        duration: const Duration(seconds: 200),
        artUri: Uri.file('/tmp/a.jpg'),
        extras: {'occurrence': 1, 'lyricInfo': '歌词'},
      );
      final filled = PlayerService.preservedMediaItem(
        base: item(extras: {'occurrence': 1}),
        previous: previous,
        durationOverride: const Duration(seconds: 213),
      );
      expect(filled.duration, const Duration(seconds: 213));
      expect(filled.artUri, Uri.file('/tmp/a.jpg'));
      expect(filled.extras?['lyricInfo'], '歌词');
      final other = PlayerService.preservedMediaItem(
        base: item(id: '/b.flac', extras: {'occurrence': 2}),
        previous: previous,
      );
      expect(other.artUri, isNull);
      expect(other.extras?['lyricInfo'], isNull);
      expect(other.extras?['occurrence'], 2);
    });
  });
}
