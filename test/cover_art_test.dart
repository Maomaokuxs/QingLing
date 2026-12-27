import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/media_tags_service.dart';
import 'package:song_dedup/services/native_channels.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('封面读取走 coverArt 且同文件只读一次（缓存）', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      expect(call.method, 'coverArt');
      calls++;
      return Uint8List.fromList([1, 2, 3]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );

    final a = await CoverArtService.load(1, '/x/a.mp3', 100);
    final b = await CoverArtService.load(1, '/x/a.mp3', 100);
    expect(a, [1, 2, 3]);
    expect(b, [1, 2, 3]);
    expect(calls, 1);
  });

  test('无封面返回 null 不抛错', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      ScanChannel.channel,
      (call) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    expect(await CoverArtService.load(2, '/x/b.mp3', 200), isNull);
  });
}
