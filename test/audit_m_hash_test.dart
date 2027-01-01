import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/hash_worker_pool.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('hash_m14'));
  tearDown(() async => dir.delete(recursive: true));

  Future<File> write(String name, List<int> bytes) async {
    final f = File('${dir.path}/$name');
    await f.writeAsBytes(bytes);
    return f;
  }

  List<int> wav(int declaredData, int actualData) => [
    ...'RIFF'.codeUnits, 36 + declaredData, 0, 0, 0,
    ...'WAVE'.codeUnits,
    ...'fmt '.codeUnits, 16, 0, 0, 0, 1, 0, 1, 0, 68, 172, 0, 0,
    136, 88, 1, 0, 2, 0, 16, 0,
    ...'data'.codeUnits,
    declaredData & 0xFF, (declaredData >> 8) & 0xFF,
    (declaredData >> 16) & 0xFF, (declaredData >> 24) & 0xFF,
    ...List.generate(actualData, (i) => i % 251),
  ];

  test('M14 WAV data 声明超实际：三层哈希全拒绝', () async {
    final f = await write('trunc.wav', wav(100000, 5000));
    expect(quickAudioFingerprint(f.path, 'wav'), '');
    expect(coarseAudioFingerprint(f.path, 'wav'), '');
    expect(fullAudioFingerprint(f.path, 'wav'), '');
  });

  test('M14 完整 WAV 正常出哈希且同内容同值', () async {
    final a = await write('a.wav', wav(5000, 5000));
    final b = await write('b.wav', wav(5000, 5000));
    expect(fullAudioFingerprint(a.path, 'wav'), isNotEmpty);
    expect(fullAudioFingerprint(a.path, 'wav'),
        fullAudioFingerprint(b.path, 'wav'));
  });

  test('M14 MP4 mdat 声明超实际：拒绝', () async {
    Uint8List box(String type, List<int> payload, {int? declared}) {
      final size = declared ?? payload.length + 8;
      return Uint8List.fromList([
        (size >> 24) & 0xFF, (size >> 16) & 0xFF, (size >> 8) & 0xFF,
        size & 0xFF, ...type.codeUnits, ...payload,
      ]);
    }
    final bytes = [
      ...box('ftyp', [...'M4A '.codeUnits, 0, 0, 0, 0]),
      ...box('mdat', List.generate(1000, (i) => i % 251), declared: 100000),
    ];
    final f = await write('trunc.m4a', bytes);
    expect(fullAudioFingerprint(f.path, 'm4a'), '');
    expect(coarseAudioFingerprint(f.path, 'm4a'), '');
  });

  test('M14 ID3 标签声明吞全文件：拒绝', () async {
    final bytes = [
      ...'ID3'.codeUnits, 3, 0, 0, 0, 0, 0x7F, 0x7F, // synchsafe 大标签
      ...List.generate(1000, (i) => i % 251),
    ];
    final f = await write('trunc.mp3', bytes);
    expect(fullAudioFingerprint(f.path, 'mp3'), '');
  });
}
