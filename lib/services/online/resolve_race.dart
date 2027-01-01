import 'dart:async';
import 'dart:convert';

/// 解析竞速（hedged request）与源健康分：纯逻辑，不碰
/// 插件运行时与界面，方便单测。
///
/// 策略：按健康分排序后先发第一个；超过 [hedgeDelay]
/// 未返回就并行发下一个（不是无脑全并行，免得每个
/// 后端都重复取令牌）；某个先失败立刻发下一个不等
/// 对冲间隔；谁先成功用谁，其余结果忽略（底层调用
/// 取消不了，只丢弃结果）。单路超过 [softTimeout]
/// 视为本轮落败、继续发后面的，但它若在 [totalCap]
/// 内迟到成功仍可胜出——只有一个源时冷启动解析
/// 实测可达二十余秒，一刀切 12 秒会把能播的判死；
/// 有其它源时 2 秒对冲 + 12 秒软超时保证不干等。

class RaceWin<T> {
  const RaceWin(this.value, this.index, this.elapsed);
  final T value;

  /// 胜出的是第几个候选（0 起，按传入顺序）。
  final int index;
  final Duration elapsed;
}

class RaceEvent {
  const RaceEvent(this.kind, this.index, this.elapsed, [this.error]);

  /// launch / slow（软超时提示，非终局）/ win / fail。
  /// win 与 fail 是终局事件，每路最多发一次：软超时
  /// 后迟到成功只记 win，不先记 fail 再记 win 双记。
  final String kind;
  final int index;
  final Duration elapsed;
  final Object? error;
}

/// 全部候选失败时抛出，带最后一个错误供上层透传原因。
class RaceAllFailed implements Exception {
  RaceAllFailed(this.lastError, this.errors);
  final Object? lastError;
  final List<Object?> errors;
  @override
  String toString() => '全部解析来源失败：$lastError';
}

Future<RaceWin<T>> hedgedRace<T>(
  List<Future<T> Function()> tasks, {
  Duration hedgeDelay = const Duration(seconds: 2),
  Duration softTimeout = const Duration(seconds: 12),
  Duration totalCap = const Duration(seconds: 45),
  void Function(RaceEvent event)? onEvent,

  /// 与 [tasks] 平行的取消回调：胜出/总上限后对仍
  /// 在跑的落败路逐个调用一次，调用方据此中止底层
  /// 请求，不让落败路继续占连接与配额。
  List<void Function()?>? onLoserCancel,
}) {
  if (tasks.isEmpty) {
    return Future.error(RaceAllFailed(null, const []));
  }
  if (tasks.length > 16) tasks = tasks.sublist(0, 16);
  final completer = Completer<RaceWin<T>>();
  final watch = Stopwatch()..start();
  final errors = List<Object?>.filled(tasks.length, null);
  var launched = 0;
  var running = 0; // 底层仍在跑（含软超时后迟到中的）
  var done = false;
  final launchedSet = <int>{};
  final finishedSet = <int>{};
  final terminalEmitted = <int>{};
  final cancelCalled = <int>{};

  void emitTerminal(String kind, int index, [Object? error]) {
    if (!terminalEmitted.add(index)) return;
    onEvent?.call(RaceEvent(kind, index, watch.elapsed, error));
  }

  void cancelLosers({int? except}) {
    if (onLoserCancel == null) return;
    for (final index in launchedSet) {
      if (index == except || finishedSet.contains(index)) continue;
      if (!cancelCalled.add(index)) continue;
      if (index < onLoserCancel.length) {
        try {
          onLoserCancel[index]?.call();
        } catch (_) {}
      }
    }
  }

  Timer? hedgeTimer;
  Timer? capTimer;

  void finishError() {
    if (done) return;
    done = true;
    hedgeTimer?.cancel();
    capTimer?.cancel();
    cancelLosers();
    for (final index in launchedSet) {
      if (!finishedSet.contains(index)) {
        emitTerminal(
          'fail',
          index,
          errors[index] ?? TimeoutException('解析总上限超时', totalCap),
        );
      }
    }
    Object? last;
    for (final e in errors) {
      if (e != null) last = e;
    }
    completer.completeError(RaceAllFailed(last, errors));
  }

  void maybeFinishError() {
    // 还有没发的、或还有在跑的（含软超时迟到中）就继续等；
    // 全部发完且都明确失败才认输。软超时的路在 totalCap
    // 到点前仍有迟到胜出机会，由 capTimer 收尾。
    if (launched < tasks.length) return;
    if (running > 0) return;
    finishError();
  }

  void launchNext() {
    if (done || launched >= tasks.length) return;
    final index = launched++;
    launchedSet.add(index);
    running++;
    onEvent?.call(RaceEvent('launch', index, watch.elapsed));
    var softTimedOut = false;
    final softTimer = Timer(softTimeout, () {
      if (done || finishedSet.contains(index)) return;
      softTimedOut = true;
      errors[index] ??= TimeoutException('解析软超时', softTimeout);
      // slow 只是提示不是终局：健康只在 win/fail
      // 终局事件记一次，迟到成功不双记。
      onEvent?.call(RaceEvent('slow', index, watch.elapsed));
      // 本路太慢：立刻发下一个，不再等对冲间隔。
      launchNext();
      maybeFinishError();
    });
    Future<T> future;
    try {
      future = tasks[index]();
    } catch (e) {
      future = Future.error(e);
    }
    future.then(
      (value) {
        softTimer.cancel();
        running--;
        finishedSet.add(index);
        if (done) return;
        done = true;
        hedgeTimer?.cancel();
        capTimer?.cancel();
        cancelLosers(except: index);
        emitTerminal('win', index);
        completer.complete(RaceWin(value, index, watch.elapsed));
      },
      onError: (Object e) {
        softTimer.cancel();
        running--;
        finishedSet.add(index);
        if (done) return;
        errors[index] = e;
        emitTerminal('fail', index, e);
        if (!softTimedOut) {
          // 明确失败立刻发下一个，不等对冲间隔。
          launchNext();
        }
        maybeFinishError();
      },
    );
    // 对冲定时：本路发出 hedgeDelay 后还没胜出就发下一路。
    hedgeTimer?.cancel();
    if (launched < tasks.length) {
      hedgeTimer = Timer(hedgeDelay, launchNext);
    }
  }

  capTimer = Timer(totalCap, () {
    if (done) return;
    // 总上限到点：迟到成功也不再等，按失败收尾。
    finishError();
  });
  launchNext();
  return completer.future;
}

/// 单个源在单个平台上的健康记录。
class SourceHealth {
  SourceHealth({
    this.ok = 0,
    this.fail = 0,
    this.emaMs,
    this.lastOkAtMs = 0,
    this.lastFailAtMs = 0,
    this.lastError = '',
  });
  int ok;
  int fail;

  /// 成功耗时指数滑动平均（毫秒），无成功记录为 null。
  double? emaMs;
  int lastOkAtMs;

  /// 最近一次失败时间与原因（截断后的插件原话，
  /// 管理页详情展示用；不记链接与歌曲）。
  int lastFailAtMs;
  String lastError;

  double get successRate {
    final total = ok + fail;
    return total == 0 ? 0.5 : ok / total;
  }

  /// 排序分：成功率优先、耗时其次；无记录居中，
  /// 不让新源被老失败源压死，也不让它抢成功源前面。
  double get score {
    final rate = successRate;
    final ema = emaMs ?? 6000;
    // 耗时 0~20s 映射到 0~0.3 的扣分。
    final latencyPenalty = (ema / 20000).clamp(0.0, 1.0) * 0.3;
    return rate - latencyPenalty;
  }

  Map<String, Object?> toJson() => {
    'ok': ok,
    'fail': fail,
    'emaMs': emaMs,
    'lastOkAtMs': lastOkAtMs,
    'lastFailAtMs': lastFailAtMs,
    'lastError': lastError,
  };

  factory SourceHealth.fromJson(Map<dynamic, dynamic> json) => SourceHealth(
    ok: (json['ok'] as num?)?.toInt() ?? 0,
    fail: (json['fail'] as num?)?.toInt() ?? 0,
    emaMs: (json['emaMs'] as num?)?.toDouble(),
    lastOkAtMs: (json['lastOkAtMs'] as num?)?.toInt() ?? 0,
    lastFailAtMs: (json['lastFailAtMs'] as num?)?.toInt() ?? 0,
    lastError: json['lastError'] is String ? json['lastError'] as String : '',
  );
}

/// 源健康分簿：键为「源id|平台」，记录最近成功/失败
/// 与耗时，排序时成功且快的源排前面。只记计数与耗时，
/// 不记歌曲与链接。
class ResolveHealthBook {
  final _map = <String, SourceHealth>{};

  static String keyOf(String sourceId, String platform) =>
      '$sourceId|$platform';

  SourceHealth of(String sourceId, String platform) =>
      _map.putIfAbsent(keyOf(sourceId, platform), SourceHealth.new);

  void recordOk(String sourceId, String platform, Duration elapsed) {
    final h = of(sourceId, platform);
    h.ok++;
    final ms = elapsed.inMilliseconds.toDouble();
    h.emaMs = h.emaMs == null ? ms : h.emaMs! * 0.6 + ms * 0.4;
    h.lastOkAtMs = DateTime.now().millisecondsSinceEpoch;
  }

  void recordFail(String sourceId, String platform, [String? error]) {
    final h = of(sourceId, platform);
    h.fail++;
    h.lastFailAtMs = DateTime.now().millisecondsSinceEpoch;
    final detail = (error ?? '').trim();
    if (detail.isNotEmpty) {
      h.lastError = detail.length > 120
          ? '${detail.substring(0, 120)}…'
          : detail;
    }
  }

  /// 某源全部平台记录的汇总（管理页行状态/详情用）。
  SourceHealthSummary summaryOf(String sourceId) {
    var ok = 0, fail = 0, lastOk = 0, lastFail = 0;
    double? ema;
    var lastError = '';
    for (final e in _map.entries) {
      if (!e.key.startsWith('$sourceId|')) continue;
      final h = e.value;
      ok += h.ok;
      fail += h.fail;
      if (h.lastOkAtMs > lastOk) lastOk = h.lastOkAtMs;
      if (h.lastFailAtMs >= lastFail && h.lastError.isNotEmpty) {
        lastError = h.lastError;
      }
      if (h.lastFailAtMs > lastFail) lastFail = h.lastFailAtMs;
      if (h.emaMs != null) {
        ema = ema == null ? h.emaMs : (ema + h.emaMs!) / 2;
      }
    }
    return SourceHealthSummary(
      ok: ok,
      fail: fail,
      emaMs: ema,
      lastOkAtMs: lastOk,
      lastFailAtMs: lastFail,
      lastError: lastError,
    );
  }

  /// 删源/同名替换后清掉该源的健康记录，不留孤儿键。
  void removeSource(String sourceId) {
    _map.removeWhere((key, _) => key.startsWith('$sourceId|'));
  }

  /// 只保留现存源的记录（启动加载后对账清孤儿）。
  void pruneTo(Set<String> sourceIds) {
    _map.removeWhere((key, _) => !sourceIds.contains(key.split('|').first));
  }

  /// 按健康分降序排候选；同分保持原顺序（稳定）。
  List<T> sorted<T>(
    List<T> items,
    String Function(T item) sourceIdOf,
    String platform,
  ) {
    final indexed = [for (var i = 0; i < items.length; i++) (i, items[i])];
    indexed.sort((a, b) {
      final sa = of(sourceIdOf(a.$2), platform).score;
      final sb = of(sourceIdOf(b.$2), platform).score;
      final byScore = sb.compareTo(sa);
      return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) e.$2];
  }

  /// 手动名次每步的扣分（常态）：只作兜底。健康分差
  /// 超过相邻名次×此值就按健康分走，手动顺序只在
  /// 健康接近/无数据（同分）时决定先后。
  static const manualStepFallback = 0.02;

  /// 手动名次每步的扣分（用户刚拖动调整后的短期优先
  /// 窗口内）：手动顺序临时压过小幅健康差，让用户刚
  /// 排的顺序立刻生效；窗口过后回到常态兜底步长，
  /// 排序重新由健康分主导。
  static const manualStepBoosted = 0.15;

  /// 健康分主导排序：[items] 已按用户手动顺序传入。
  /// 有效分 = 健康分 - 手动名次×[manualStep]。常态
  /// [manualStepFallback] 很小，排序主要由软件按成功率/
  /// 耗时自动完成，手动顺序只是备用兜底；用户明确
  /// 拖动后短期传 [manualStepBoosted] 让手动顺序优先。
  List<T> sortedWithPriority<T>(
    List<T> items,
    String Function(T item) sourceIdOf,
    String platform, {
    double manualStep = manualStepFallback,
  }) {
    final indexed = [for (var i = 0; i < items.length; i++) (i, items[i])];
    double effective((int, T) e) =>
        of(sourceIdOf(e.$2), platform).score - e.$1 * manualStep;
    indexed.sort((a, b) {
      final byScore = effective(b).compareTo(effective(a));
      return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) e.$2];
  }

  String encode() =>
      jsonEncode({for (final e in _map.entries) e.key: e.value.toJson()});

  void decode(String? raw) {
    _map.clear();
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final e in decoded.entries) {
        if (e.value is Map) {
          _map['${e.key}'] = SourceHealth.fromJson(e.value as Map);
        }
      }
    } catch (_) {
      _map.clear();
    }
  }
}

/// 单个源的健康汇总（跨平台合并，界面展示口径）。
class SourceHealthSummary {
  const SourceHealthSummary({
    this.ok = 0,
    this.fail = 0,
    this.emaMs,
    this.lastOkAtMs = 0,
    this.lastFailAtMs = 0,
    this.lastError = '',
  });
  final int ok;
  final int fail;
  final double? emaMs;
  final int lastOkAtMs;
  final int lastFailAtMs;
  final String lastError;

  bool get hasData => ok + fail > 0;
  double get successRate => hasData ? ok / (ok + fail) : 0;

  /// 行状态短文案：无记录/成功率/最近全失败。
  String get label {
    if (!hasData) return '暂无调用记录';
    final rate = '${(successRate * 100).round()}%';
    if (ok == 0) return '最近调用全失败';
    return '成功率 $rate';
  }
}
