import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'app_log.dart';

/// 分层文件指纹（worker isolate 内执行，顶层函数）。
///
/// 指纹是最费时的一层，设计目标：准确且只在必要时读全文件。
///
/// 1. 粗筛指纹 [coarseAudioFingerprint]：先定位音频数据区（跳过
///    ID3v2/APEv2/FLAC 元数据块/MP4 moov 标签/Ogg 注释页等标签区，
///    定位不了回退整文件），取音频头/中/尾三段各 32KB + 音频数据
///    长度哈希。改标签/封面不失效；同开头不同结尾可区分。
///    每文件最多读 96KB + 少量头部探测。
/// 2. 精确复核 [fullAudioFingerprint]：只对粗筛相同的候选组计算
///    全音频数据哈希（仍跳标签区）。全哈希相同才判「文件内容一致」。
///
/// 注意不要混入 durationMs——MediaStore 时长同一文件可能差几毫秒，
/// 混入后同一音频哈希不同。扩展名混入：跨格式同载荷不算文件一致，
/// 跨格式/不同语言同曲靠标题时长层 + 版本细分声学指纹，不归本层。

const int _segmentBytes = 32768;
const int _quickSegmentBytes = 4096;

/// 音频数据区：[start, end) 区间列表（MP4 多 mdat 时多段）。
typedef AudioRanges = List<({int start, int end})>;

int _audioLength(AudioRanges ranges) =>
    ranges.fold(0, (p, r) => p + (r.end - r.start));

/// 粗筛指纹。读不到文件返回 ''。
String coarseAudioFingerprint(String path, String ext) {
  try {
    final f = File(path);
    if (!f.existsSync()) return '';
    final raf = f.openSync();
    try {
      final ranges = locateAudioRanges(raf, ext.toLowerCase());
      final total = _audioLength(ranges);
      if (total <= 0) return '';
      final out = BytesBuilder();
      out.add(utf8.encode('ql-coarse-v1|$ext|$total|'));
      // 实际读到的字节必须等于应读长度（M14）：文件在定位后
      // 被截断/短读时拒绝出指纹，绝不拿半截内容冒充全哈希。
      bool addSpan(int offset, int length) {
        final bytes = _readAudioSpan(raf, ranges, offset, length);
        if (bytes.length != length) return false;
        out.add(bytes);
        return true;
      }

      if (total <= _segmentBytes * 3) {
        if (!addSpan(0, total)) return '';
      } else {
        // 头/中/尾三段：同开头不同结尾、中间被换都能区分
        if (!addSpan(0, _segmentBytes) ||
            !addSpan((total - _segmentBytes) ~/ 2, _segmentBytes) ||
            !addSpan(total - _segmentBytes, _segmentBytes)) {
          return '';
        }
      }
      return sha256.convert(out.toBytes()).toString().substring(0, 32);
    } finally {
      raf.closeSync();
    }
  } catch (e) {
    AppLog.warn('hash_worker_pool coarse error', e);
    return '';
  }
}

/// 快速预筛指纹：音频长度 + 头/尾各 4KB。相同音频必然同值，
/// 不同音频绝大多数在此分开——全库先跑这一层（每文件最多读
/// 8KB），只有同值的少数候选才进 96KB 粗筛与全哈希，避免
/// 冷缓存时整库逐个读三段。读不到文件返回 ''。
String quickAudioFingerprint(String path, String ext) {
  try {
    final f = File(path);
    if (!f.existsSync()) return '';
    final raf = f.openSync();
    try {
      final ranges = locateAudioRanges(raf, ext.toLowerCase());
      final total = _audioLength(ranges);
      if (total <= 0) return '';
      final out = BytesBuilder();
      out.add(utf8.encode('ql-quick-v1|$ext|$total|'));
      bool addSpan(int offset, int length) {
        final bytes = _readAudioSpan(raf, ranges, offset, length);
        if (bytes.length != length) return false;
        out.add(bytes);
        return true;
      }

      if (total <= _quickSegmentBytes * 2) {
        if (!addSpan(0, total)) return '';
      } else {
        if (!addSpan(0, _quickSegmentBytes) ||
            !addSpan(total - _quickSegmentBytes, _quickSegmentBytes)) {
          return '';
        }
      }
      return sha256.convert(out.toBytes()).toString().substring(0, 32);
    } finally {
      raf.closeSync();
    }
  } catch (e) {
    AppLog.warn('hash_worker_pool quick error', e);
    return '';
  }
}

/// 全音频数据哈希（精确复核，只对粗筛候选调用）。流式读，内存恒定。
String fullAudioFingerprint(String path, String ext) {
  try {
    final f = File(path);
    if (!f.existsSync()) return '';
    final raf = f.openSync();
    try {
      final ranges = locateAudioRanges(raf, ext.toLowerCase());
      final total = _audioLength(ranges);
      if (total <= 0) return '';
      Digest? digest;
      final sink = sha256.startChunkedConversion(
        ChunkedConversionSink<Digest>.withCallback((ds) => digest = ds.single),
      );
      sink.add(utf8.encode('ql-full-v1|$ext|$total|'));
      const chunk = 262144;
      var actual = 0;
      for (final r in ranges) {
        var pos = r.start;
        while (pos < r.end) {
          raf.setPositionSync(pos);
          final n = min(chunk, r.end - pos);
          final bytes = raf.readSync(n);
          if (bytes.isEmpty) break;
          sink.add(bytes);
          actual += bytes.length;
          pos += bytes.length;
        }
      }
      sink.close();
      // 实际字节 != 音频长度 = 截断/短读，拒绝（M14）。
      if (actual != total) return '';
      return digest?.toString().substring(0, 32) ?? '';
    } finally {
      raf.closeSync();
    }
  } catch (e) {
    AppLog.warn('hash_worker_pool full error', e);
    return '';
  }
}

/// 从音频数据流的逻辑偏移 [offset] 读 [length] 字节（跨区间拼接）。
Uint8List _readAudioSpan(
  RandomAccessFile raf,
  AudioRanges ranges,
  int offset,
  int length,
) {
  final out = BytesBuilder();
  var skip = offset;
  var remain = length;
  for (final r in ranges) {
    if (remain <= 0) break;
    final len = r.end - r.start;
    if (skip >= len) {
      skip -= len;
      continue;
    }
    var take = min(remain, len - skip);
    raf.setPositionSync(r.start + skip);
    // readSync 可能短读：循环读满，读不到就如实少给，
    // 调用方按长度校验拒绝（M14）。
    while (take > 0) {
      final bytes = raf.readSync(take);
      if (bytes.isEmpty) break;
      out.add(bytes);
      take -= bytes.length;
      remain -= bytes.length;
    }
    skip = 0;
  }
  return out.toBytes();
}

/// 定位音频数据区，跳过标签区。定位不了回退整文件（仍可比对，
/// 只是改标签会失效——与旧行为一致，不更差）。
/// 定位并校验音频区：区间必须落在文件内、互不重叠、总长
/// >0。容器声明长度超过文件实际长度（截断文件）时各定位器
/// 返回空区间表示拒绝，绝不钳制到文件尾冒充完整音频（M14）。
AudioRanges locateAudioRanges(RandomAccessFile raf, String ext) {
  final fileLen = raf.lengthSync();
  if (fileLen <= 0) return const [];
  final ranges = _locateAudioRanges(raf, ext, fileLen);
  var prevEnd = 0;
  for (final r in ranges) {
    if (r.start < prevEnd || r.start < 0 || r.end > fileLen || r.end <= r.start) {
      return const [];
    }
    prevEnd = r.end;
  }
  return ranges;
}

AudioRanges _locateAudioRanges(RandomAccessFile raf, String ext, int fileLen) {
  try {
    final head = _readAt(raf, 0, min(64, fileLen));
    // FLAC：fLaC + 元数据块链（Vorbis 注释/封面都在块里）
    if (_startsWith(head, 'fLaC')) {
      final r = _flacRanges(raf, fileLen);
      if (r != null) return r;
    }
    // MP4/M4A/ALAC：只取 mdat，标签在 moov 里天然排除
    if (fileLen >= 8 && _asciiAt(head, 4, 'ftyp')) {
      final r = _mp4Ranges(raf, fileLen);
      if (r != null) return r;
    }
    // Ogg/Opus/Vorbis：跳过 granule=0 的头/注释页
    if (_startsWith(head, 'OggS')) {
      final r = _oggRanges(raf, fileLen);
      if (r != null) return r;
    }
    // WAV：data chunk
    if (_startsWith(head, 'RIFF') && _asciiAt(head, 8, 'WAVE')) {
      final r = _wavRanges(raf, fileLen);
      if (r != null) return r;
    }
    // AIFF：SSND chunk
    if (_startsWith(head, 'FORM') &&
        (_asciiAt(head, 8, 'AIFF') || _asciiAt(head, 8, 'AIFC'))) {
      final r = _aiffRanges(raf, fileLen);
      if (r != null) return r;
    }
    // ASF/WMA：Header Object 之后是数据对象，跳过头部（含标签）
    if (head.length >= 30 &&
        head[0] == 0x30 &&
        head[1] == 0x26 &&
        head[2] == 0xB2 &&
        head[3] == 0x75) {
      final headerSize = _u64le(head, 16);
      if (headerSize > fileLen) return const []; // 头声明超文件长：截断
      if (headerSize > 30 && headerSize < fileLen) {
        return [(start: headerSize, end: fileLen)];
      }
    }
    // 通用：跳 ID3v2 头、ID3v1/APEv2 尾（MP3/APE/其他）
    var start = 0;
    var end = fileLen;
    if (_startsWith(head, 'ID3') && head.length >= 10) {
      // synchsafe 整数 + 10 头 + 可选 footer 10
      final size =
          ((head[6] & 0x7F) << 21) |
          ((head[7] & 0x7F) << 14) |
          ((head[8] & 0x7F) << 7) |
          (head[9] & 0x7F);
      final footer = (head[5] & 0x10) != 0 ? 10 : 0;
      final tagEnd = 10 + size + footer;
      if (tagEnd >= fileLen) return const []; // 标签声明吞掉全文件：截断/脏
      start = tagEnd;
    }
    end = _trimTailTags(raf, start, end);
    if (end > start) return [(start: start, end: end)];
  } catch (e) {
    AppLog.warn('hash_worker_pool locate error', e);
  }
  return [(start: 0, end: fileLen)];
}

/// 修剪尾部标签：ID3v1（128B 'TAG'）与 APEv2 footer。
int _trimTailTags(RandomAccessFile raf, int start, int end) {
  var e = end;
  // APEv2 footer 32B：'APETAGEX' + version + size(含 footer 不含 header)
  if (e - start >= 32) {
    final foot = _readAt(raf, e - 32, 32);
    if (_startsWith(foot, 'APETAGEX')) {
      final size = _u32le(foot, 12);
      final hasHeader = (_u32le(foot, 20) & (1 << 31)) != 0;
      final tagLen = size + (hasHeader ? 32 : 0);
      if (tagLen > 0 && e - tagLen > start) e -= tagLen;
    }
  }
  if (e - start >= 128) {
    final tail = _readAt(raf, e - 128, 3);
    if (_startsWith(tail, 'TAG')) e -= 128;
  }
  return e;
}

AudioRanges? _flacRanges(RandomAccessFile raf, int fileLen) {
  var pos = 4;
  while (pos + 4 <= fileLen) {
    final h = _readAt(raf, pos, 4);
    final isLast = (h[0] & 0x80) != 0;
    final len = (h[1] << 16) | (h[2] << 8) | h[3];
    pos += 4 + len;
    if (pos > fileLen) return const []; // 元数据块声明超文件长：截断
    if (isLast) break;
  }
  if (pos >= fileLen) return const [];
  final end = _trimTailTags(raf, pos, fileLen);
  return end > pos ? [(start: pos, end: end)] : null;
}

AudioRanges? _mp4Ranges(RandomAccessFile raf, int fileLen) {
  final ranges = <({int start, int end})>[];
  var pos = 0;
  while (pos + 8 <= fileLen) {
    final h = _readAt(raf, pos, 16);
    var size = _u32be(h, 0);
    final type = String.fromCharCodes(h.sublist(4, 8));
    var headerLen = 8;
    if (size == 1) {
      size = _u64be(h, 8);
      headerLen = 16;
    } else if (size == 0) {
      size = fileLen - pos; // 到文件尾
    }
    if (size < headerLen) break;
    if (pos + size > fileLen) {
      // box 声明超文件长：截断文件，拒绝而非钳制（M14）。
      // 已找到的 mdat 也不可信（可能正是被截的那段）。
      return const [];
    }
    final boxEnd = pos + size;
    if (type == 'mdat' && boxEnd > pos + headerLen) {
      ranges.add((start: pos + headerLen, end: boxEnd));
    }
    if (size <= 0) break;
    pos += size;
  }
  return ranges.isEmpty ? null : ranges;
}

AudioRanges? _oggRanges(RandomAccessFile raf, int fileLen) {
  // 逐页走：granule position（偏移 6，8B LE）为 0 的是
  // 标识/注释头页，跳过；第一张 granule>0 的页起为音频数据。
  // 注释改动只影响头页，音频页字节不变。
  var pos = 0;
  while (pos + 27 <= fileLen) {
    final h = _readAt(raf, pos, 27);
    if (!_startsWith(h, 'OggS')) break;
    final granule = _u64le(h, 6);
    final segCount = h[26];
    final segTable = _readAt(raf, pos + 27, segCount);
    final bodyLen = segTable.fold(0, (p, b) => p + b);
    final pageLen = 27 + segCount + bodyLen;
    if (pos + pageLen > fileLen) return const []; // 页声明超文件长：截断
    if (granule != 0) {
      return [(start: pos, end: fileLen)];
    }
    if (pageLen <= 0) break;
    pos += pageLen;
  }
  return null;
}

AudioRanges? _wavRanges(RandomAccessFile raf, int fileLen) {
  var pos = 12;
  while (pos + 8 <= fileLen) {
    final h = _readAt(raf, pos, 8);
    final type = String.fromCharCodes(h.sublist(0, 4));
    final size = _u32le(h, 4);
    if (type == 'data') {
      if (size != 0xFFFFFFFF && pos + 8 + size > fileLen) {
        return const []; // data 声明超文件长：截断
      }
      final end = size == 0xFFFFFFFF ? fileLen : pos + 8 + size;
      return end > pos + 8 ? [(start: pos + 8, end: end)] : null;
    }
    if (size < 0) return null;
    pos += 8 + size + (size.isOdd ? 1 : 0);
  }
  return null;
}

AudioRanges? _aiffRanges(RandomAccessFile raf, int fileLen) {
  var pos = 12;
  while (pos + 8 <= fileLen) {
    final h = _readAt(raf, pos, 8);
    final type = String.fromCharCodes(h.sublist(0, 4));
    final size = _u32be(h, 4);
    if (type == 'SSND' && size >= 8) {
      // SSND 头 8B：offset + blockSize，音频从 offset 处起
      if (pos + 8 + size > fileLen) return const []; // SSND 声明超文件长
      final off = _u32be(_readAt(raf, pos + 8, 4), 0);
      final start = pos + 8 + 8 + off;
      final end = pos + 8 + size;
      return end > start ? [(start: start, end: end)] : null;
    }
    if (size < 0) return null;
    pos += 8 + size + (size.isOdd ? 1 : 0);
  }
  return null;
}

Uint8List _readAt(RandomAccessFile raf, int pos, int len) {
  raf.setPositionSync(pos);
  final out = BytesBuilder();
  var remain = len;
  while (remain > 0) {
    final bytes = raf.readSync(remain);
    if (bytes.isEmpty) break;
    out.add(bytes);
    remain -= bytes.length;
  }
  return out.toBytes();
}

bool _startsWith(List<int> b, String s) => _asciiAt(b, 0, s);

bool _asciiAt(List<int> b, int offset, String s) {
  if (b.length < offset + s.length) return false;
  for (var i = 0; i < s.length; i++) {
    if (b[offset + i] != s.codeUnitAt(i)) return false;
  }
  return true;
}

int _u32le(List<int> b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
int _u32be(List<int> b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
int _u64le(List<int> b, int o) => _u32le(b, o) | (_u32le(b, o + 4) << 32);
int _u64be(List<int> b, int o) => (_u32be(b, o) << 32) | _u32be(b, o + 4);

/// worker isolate 入口：[initPort, resultPort]
/// 任务消息：[id, kind('coarse'|'full'), path, ext]
void _workerEntry(List<SendPort> ports) {
  final initPort = ports[0];
  final resultPort = ports[1];
  final taskPort = ReceivePort();
  initPort.send(taskPort.sendPort);
  taskPort.listen((msg) {
    if (msg == null) {
      taskPort.close();
      return;
    }
    final m = msg as List;
    final fp = switch (m[1]) {
      'full' => fullAudioFingerprint(m[2] as String, m[3] as String),
      'quick' => quickAudioFingerprint(m[2] as String, m[3] as String),
      _ => coarseAudioFingerprint(m[2] as String, m[3] as String),
    };
    resultPort.send([m[0], fp]);
  });
}

class _Worker {
  final Isolate isolate;
  final SendPort sendPort;
  _Worker._(this.isolate, this.sendPort);

  static Future<_Worker> spawn(SendPort resultPort) async {
    final initPort = ReceivePort();
    final isolate = await Isolate.spawn(_workerEntry, [
      initPort.sendPort,
      resultPort,
    ]);
    final sendPort = await initPort.first as SendPort;
    initPort.close();
    return _Worker._(isolate, sendPort);
  }

  void send(Object? msg) => sendPort.send(msg);
  void dispose() => isolate.kill(priority: Isolate.immediate);
}

/// 常驻 isolate 工作池：按 CPU 核心数常驻 worker，任务轮转分发。
/// 粗筛与全哈希共用；调用方先下发粗筛、候选出来再下发全哈希，
/// 候选优先天然成立（全哈希任务只在粗筛完成后产生）。
class HashWorkerPool {
  final int size;
  final List<_Worker> _workers = [];
  final ReceivePort _resultPort = ReceivePort();
  final Map<int, Completer<String>> _pending = {};
  int _cursor = 0;
  int _nextId = 0;
  bool _started = false;

  HashWorkerPool({int? size}) : size = size ?? Platform.numberOfProcessors;

  Future<void> start() async {
    if (_started) return;
    _resultPort.listen((msg) {
      final m = msg as List;
      _pending.remove(m[0] as int)?.complete(m[1] as String);
    });
    for (var i = 0; i < size; i++) {
      _workers.add(await _Worker.spawn(_resultPort.sendPort));
    }
    _started = true;
  }

  Future<String> _submit(String kind, String path, String ext) {
    if (!_started || _workers.isEmpty) {
      return Future.value(switch (kind) {
        'full' => fullAudioFingerprint(path, ext),
        'quick' => quickAudioFingerprint(path, ext),
        _ => coarseAudioFingerprint(path, ext),
      });
    }
    final id = _nextId++;
    final c = Completer<String>();
    _pending[id] = c;
    final w = _workers[_cursor % _workers.length];
    _cursor++;
    w.send([id, kind, path, ext]);
    return c.future;
  }

  /// 快速预筛指纹（音频长+头尾各 4KB），全库先跑这一层。
  Future<String> hashFileQuick(String path, String ext) =>
      _submit('quick', path, ext);

  /// 粗筛指纹（头/中/尾三段），只对快速预筛同值的候选调用。
  Future<String> hashFile(String path, int sizeBytes, String ext) =>
      _submit('coarse', path, ext);

  /// 全音频哈希（精确复核，只对粗筛候选调用）。
  Future<String> hashFileFull(String path, String ext) =>
      _submit('full', path, ext);

  Future<void> stop() async {
    for (final w in _workers) {
      w.dispose();
    }
    _workers.clear();
    _resultPort.close();
    for (final c in _pending.values) {
      if (!c.isCompleted) c.complete('');
    }
    _pending.clear();
    _started = false;
  }
}
