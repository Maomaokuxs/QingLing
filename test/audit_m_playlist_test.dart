import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/playlist_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    PlaylistService.resetForTest();
  });

  test('M23 落盘损坏隔离原文，空表启动不覆盖', () async {
    SharedPreferences.setMockInitialValues({
      'playlists_v1': 'not-json{{{',
    });
    await PlaylistService.load();
    expect(PlaylistService.playlists.value.length, 1);
    expect(PlaylistService.playlists.value.first.isFavorites, isTrue);
    final prefs = await SharedPreferences.getInstance();
    // 原文仍在正键，隔离副本另存
    expect(prefs.getString('playlists_v1'), 'not-json{{{');
    final quarantineKeys = prefs
        .getKeys()
        .where((k) => k.startsWith('playlists_v1.corrupt-'))
        .toList();
    expect(quarantineKeys.length, 1);
    expect(prefs.getString(quarantineKeys.single), 'not-json{{{');
    // 之后新建歌单可正常落盘，隔离副本保留
    final created = await PlaylistService.create('新歌单');
    expect(created, isNotNull);
    expect(prefs.getString(quarantineKeys.single), 'not-json{{{');
  });

  test('M23 结构损坏同样隔离', () async {
    SharedPreferences.setMockInitialValues({
      'playlists_v1': '{"playlists": 42}',
    });
    await PlaylistService.load();
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getKeys().any((k) => k.startsWith('playlists_v1.corrupt-')),
      isTrue,
    );
  });

  test('M23 类型损坏隔离', () async {
    SharedPreferences.setMockInitialValues({'playlists_v1': 42});
    await PlaylistService.load();
    expect(PlaylistService.playlists.value.first.isFavorites, isTrue);
  });
}
