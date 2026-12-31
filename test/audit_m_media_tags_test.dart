import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/media_tags_service.dart';

void main() {
  test('M27 标签缓存须 size+mtime+lrcSig 全对', () {
    final cache = MediaTagsCache({});
    cache.putMemory(
      '/music/a.mp3',
      100,
      true,
      false,
      mtime: 1000,
      lrcSig: '0|0',
    );
    expect(
      cache.get('/music/a.mp3', 100, mtime: 1000, lrcSig: '0|0'),
      isNotNull,
    );
    expect(
      cache.get('/music/a.mp3', 100, mtime: 2000, lrcSig: '0|0'),
      isNull,
    );
    expect(
      cache.get('/music/a.mp3', 100, mtime: 1000, lrcSig: '1:10:5|0'),
      isNull,
    );
    expect(cache.get('/music/a.mp3', 100), isNull); // mtime 未知不命中
  });

  test('M27 失效后旧代次不写回', () {
    final cache = MediaTagsCache({});
    final gen = cache.generation;
    cache.invalidate('/music/a.mp3');
    final wrote = cache.putMemory(
      '/music/a.mp3',
      100,
      true,
      true,
      mtime: 1000,
      lrcSig: '0|0',
      generation: gen,
    );
    expect(wrote, isFalse);
    expect(
      cache.get('/music/a.mp3', 100, mtime: 1000, lrcSig: '0|0'),
      isNull,
    );
  });

  test('M27 lrc 签名随同名文件出现变化', () async {
    final dir = await Directory.systemTemp.createTemp('lrc_sig');
    addTearDown(() => dir.delete(recursive: true));
    final song = '${dir.path}/a.mp3';
    final before = await MediaTagsCache.lrcSignature(song);
    await File('${dir.path}/a.lrc').writeAsString('[00:01]hi');
    final after = await MediaTagsCache.lrcSignature(song);
    expect(after, isNot(before));
  });

  test('M28 负缓存 7 天过期、失败 60 秒后可重试', () {
    final now = DateTime(2026, 12, 31);
    expect(
      CoverArtService.isNegativeExpired(
        now.subtract(const Duration(days: 6)),
        now,
      ),
      isFalse,
    );
    expect(
      CoverArtService.isNegativeExpired(
        now.subtract(const Duration(days: 7)),
        now,
      ),
      isTrue,
    );
    expect(
      CoverArtService.shouldRetryCoverFail(
        now.subtract(const Duration(seconds: 30)),
        now,
      ),
      isFalse,
    );
    expect(
      CoverArtService.shouldRetryCoverFail(
        now.subtract(const Duration(seconds: 61)),
        now,
      ),
      isTrue,
    );
  });
}
