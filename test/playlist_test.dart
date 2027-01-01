import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/backup_service.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/playlist_service.dart';
import 'package:song_dedup/services/trash_service.dart';

SongFile song(String path, {String title = ''}) => SongFile(
  id: path.hashCode.abs(),
  path: path,
  displayName: path.split('/').last,
  title: title.isEmpty ? path.split('/').last : title,
  artist: '歌手',
  album: '专辑',
  durationMs: 180000,
  sizeBytes: 5000000,
  extension: 'mp3',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql_playlist_test');
    DataDir.testRoot = Directory('${tmp.path}/data');
    ExportListService.testDir = () async => Directory('${tmp.path}/docs');
    TrashService.testTrashDir = () async => Directory('${tmp.path}/data');
    SharedPreferences.setMockInitialValues({});
    PlaylistService.resetForTest();
    await PlaylistService.load();
  });

  tearDown(() async {
    DataDir.testRoot = null;
    ExportListService.testDir = null;
    TrashService.testTrashDir = null;
    PlaylistService.resetForTest();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('我喜欢默认存在置顶，点心收藏切换且不重复', () async {
    expect(PlaylistService.playlists.value.length, 1);
    expect(PlaylistService.favorites.name, '我喜欢');
    final a = song('/music/a.mp3');
    expect(await PlaylistService.toggleFavorite(a), PlaylistToggleResult.added);
    expect(PlaylistService.isFavorite(a.path), isTrue);
    expect(
      await PlaylistService.addSong(PlaylistService.favoritesId, a),
      isFalse,
    );
    expect(PlaylistService.favorites.entries.length, 1);
    expect(await PlaylistService.toggleFavorite(a), PlaylistToggleResult.removed);
    expect(PlaylistService.favorites.entries, isEmpty);
  });

  test('新建/加歌/排序/移除/重命名/删除歌单', () async {
    final created = await PlaylistService.create('  通勤  ');
    expect(created, isNotNull);
    expect(created!.name, '通勤');
    expect(await PlaylistService.create('   '), isNull);

    final a = song('/music/a.mp3');
    final b = song('/music/b.mp3');
    final c = song('/music/c.mp3');
    await PlaylistService.addSong(created.id, a);
    await PlaylistService.addSong(created.id, b);
    await PlaylistService.addSong(created.id, c);
    // onReorderItem 口径：把第 0 首拖到最终索引 2
    await PlaylistService.reorder(created.id, 0, 2);
    expect(PlaylistService.byId(created.id)!.entries.map((e) => e.path), [
      '/music/b.mp3',
      '/music/c.mp3',
      '/music/a.mp3',
    ]);
    expect(await PlaylistService.removeSong(created.id, b.path), isTrue);
    expect(await PlaylistService.removeSong(created.id, b.path), isFalse);

    expect(await PlaylistService.rename(created.id, '夜跑'), isTrue);
    expect(PlaylistService.byId(created.id)!.name, '夜跑');
    // 我喜欢不可重命名/删除
    expect(
      await PlaylistService.rename(PlaylistService.favoritesId, '改名'),
      isFalse,
    );
    expect(await PlaylistService.delete(PlaylistService.favoritesId), isFalse);

    expect(await PlaylistService.delete(created.id), isTrue);
    expect(PlaylistService.byId(created.id), isNull);
    expect(PlaylistService.playlists.value.length, 1);
  });

  test('持久化：重读落盘恢复歌单与顺序，坏条目跳过不崩', () async {
    final created = await PlaylistService.create('收藏夹');
    await PlaylistService.addSong(created!.id, song('/music/x.mp3'));
    await PlaylistService.toggleFavorite(song('/music/y.mp3'));

    PlaylistService.resetForTest();
    await PlaylistService.load();
    expect(PlaylistService.playlists.value.length, 2);
    expect(PlaylistService.favorites.entries.single.path, '/music/y.mp3');
    expect(
      PlaylistService.byId(created.id)!.entries.single.path,
      '/music/x.mp3',
    );

    // 落盘里混入坏条目：跳过坏的，好的保留，我喜欢仍置顶
    SharedPreferences.setMockInitialValues({
      'playlists_v1': jsonEncode({
        'version': 1,
        'playlists': [
          {'id': 'bad'},
          {
            'id': 'pl_1',
            'name': '好歌单',
            'entries': [
              {'path': '/music/z.mp3', 'title': 'Z'},
              {'title': '没路径'},
            ],
          },
        ],
      }),
    });
    await PlaylistService.load();
    // 坏歌单跳过、坏条目跳过，好的保留；我喜欢补齐置顶
    expect(PlaylistService.playlists.value.length, 2);
    expect(PlaylistService.favorites.entries, isEmpty);
    expect(PlaylistService.byId('pl_1')!.entries.single.path, '/music/z.mp3');
  });

  test('失效清理：按判定批量移除，判定为无失效时不动', () async {
    final created = await PlaylistService.create('清理测试');
    await PlaylistService.addSong(created!.id, song('/music/gone.mp3'));
    await PlaylistService.addSong(created.id, song('/music/here.mp3'));
    final removed = await PlaylistService.pruneMissing(
      created.id,
      (e) => e.path.contains('gone'),
    );
    expect(removed, 1);
    expect(
      PlaylistService.byId(created.id)!.entries.single.path,
      '/music/here.mp3',
    );
    expect(await PlaylistService.pruneMissing(created.id, (_) => false), 0);
  });

  test('标准备份带歌单：导出含 playlists，导入合并去重', () async {
    final created = await PlaylistService.create('备份歌单');
    await PlaylistService.addSong(created!.id, song('/music/a.mp3'));
    await PlaylistService.toggleFavorite(song('/music/fav.mp3'));

    final data = await BackupService.buildBackup();
    final playlists = data['playlists'] as List;
    expect(playlists.length, 2);

    // 模拟换机：清掉本机歌单后导入
    SharedPreferences.setMockInitialValues({});
    PlaylistService.resetForTest();
    await PlaylistService.load();
    final r = await BackupService.importBackup(
      BackupService.parseBackup(jsonEncode(data)),
    );
    expect(r.playlistsAdded, 1);
    expect(r.favoritesAdded, 1);
    expect(PlaylistService.favorites.entries.single.path, '/music/fav.mp3');
    expect(
      PlaylistService.playlists.value.map((p) => p.name),
      contains('备份歌单'),
    );

    // 重复导入不重复新增，我喜欢不重复并入
    final r2 = await BackupService.importBackup(
      BackupService.parseBackup(jsonEncode(data)),
    );
    expect(r2.playlistsAdded, 0);
    expect(r2.favoritesAdded, 0);
    expect(PlaylistService.favorites.entries.length, 1);
  });

  test('旧备份没有 playlists 字段兼容导入，本机歌单不动', () async {
    await PlaylistService.toggleFavorite(song('/music/keep.mp3'));
    final raw = jsonEncode({
      'app': 'qingling',
      'formatVersion': 1,
      'settings': <String, dynamic>{},
      'ignoredGroups': <String>[],
      'exportLists': <dynamic>[],
      'trashRecords': <dynamic>[],
    });
    final r = await BackupService.importBackup(BackupService.parseBackup(raw));
    expect(r.playlistsAdded, 0);
    expect(r.favoritesAdded, 0);
    expect(PlaylistService.favorites.entries.single.path, '/music/keep.mp3');
  });

  test('备份里歌单坏条目逐条隔离，不拖垮整份（M19）', () {
    final raw = jsonEncode({
      'app': 'qingling',
      'formatVersion': 1,
      'settings': <String, dynamic>{},
      'playlists': [
        {
          'id': 'pl_bad',
          'name': '坏',
          'entries': [
            {'title': '没路径'},
          ],
        },
      ],
    });
    final map = BackupService.parseBackup(raw);
    final playlists = map['playlists'] as List;
    expect(playlists.length, 1);
    expect((playlists.first['entries'] as List), isEmpty);
    expect(map['_droppedRecords'], 1);
  });

  test('批量添加歌曲去重且一次落盘', () async {
    final created = await PlaylistService.create('批量歌单');
    final a = song('/music/a.mp3');
    final b = song('/music/b.mp3');
    final c = song('/music/c.mp3');
    await PlaylistService.addSong(created!.id, a);
    // a 已在歌单、b 批内重复，只新加 b、c。
    expect(await PlaylistService.addSongs(created.id, [a, b, b, c]), 2);
    expect(PlaylistService.byId(created.id)!.entries.map((e) => e.path), [
      '/music/a.mp3',
      '/music/b.mp3',
      '/music/c.mp3',
    ]);
    expect(await PlaylistService.addSongs(created.id, [a, b]), 0);
    expect(await PlaylistService.addSongs('不存在', [a]), 0);
  });

  test('边栏歌单排序只动自建歌单且落盘保持', () async {
    await PlaylistService.create('甲');
    await PlaylistService.create('乙');
    await PlaylistService.create('丙');
    List<String> names() =>
        PlaylistService.playlists.value.map((p) => p.name).toList();
    expect(names(), ['我喜欢', '甲', '乙', '丙']);
    // 自建列表内 0 -> 2：甲移到丙之后，我喜欢不动。
    await PlaylistService.reorderPlaylists(0, 2);
    expect(names(), ['我喜欢', '乙', '丙', '甲']);
    // 重启重读落盘顺序不丢。
    await PlaylistService.load();
    expect(names(), ['我喜欢', '乙', '丙', '甲']);
    // 越界/原地不动不改顺序。
    await PlaylistService.reorderPlaylists(9, 0);
    await PlaylistService.reorderPlaylists(1, 1);
    expect(names(), ['我喜欢', '乙', '丙', '甲']);
  });

  test('落盘失败：toggle 三态报失败且内存回滚，写操作不虚报成功', () async {
    final a = song('/music/a.mp3');
    // 收藏加入失败：报 failed，不是 removed，收藏仍为空
    PlaylistService.testSaveSucceeds = false;
    expect(
      await PlaylistService.toggleFavorite(a),
      PlaylistToggleResult.failed,
    );
    expect(PlaylistService.isFavorite(a.path), isFalse);
    expect(await PlaylistService.create('失败歌单'), isNull);
    expect(PlaylistService.playlists.value.length, 1);

    // 先正常收藏，再模拟取消收藏落盘失败：仍保持已收藏
    PlaylistService.testSaveSucceeds = null;
    expect(
      await PlaylistService.toggleFavorite(a),
      PlaylistToggleResult.added,
    );
    final created = await PlaylistService.create('通勤');
    PlaylistService.testSaveSucceeds = false;
    expect(
      await PlaylistService.toggleFavorite(a),
      PlaylistToggleResult.failed,
    );
    expect(PlaylistService.isFavorite(a.path), isTrue);
    expect(await PlaylistService.rename(created!.id, '夜跑'), isFalse);
    expect(PlaylistService.byId(created.id)!.name, '通勤');
    expect(await PlaylistService.delete(created.id), isFalse);
    expect(PlaylistService.byId(created.id), isNotNull);
    expect(await PlaylistService.addSong(created.id, a), isFalse);
    expect(PlaylistService.byId(created.id)!.entries, isEmpty);
    expect(await PlaylistService.addSongs(created.id, [a]), 0);
    expect(
      await PlaylistService.toggleSong('不存在的歌单', a),
      PlaylistToggleResult.failed,
    );

    // 恢复落盘后移除/清理口径正常
    PlaylistService.testSaveSucceeds = null;
    await PlaylistService.addSong(created.id, a);
    PlaylistService.testSaveSucceeds = false;
    expect(await PlaylistService.removeSong(created.id, a.path), isFalse);
    expect(PlaylistService.byId(created.id)!.entries.length, 1);
    expect(
      await PlaylistService.pruneMissing(created.id, (_) => true),
      0,
    );
    expect(PlaylistService.byId(created.id)!.entries.length, 1);
    PlaylistService.testSaveSucceeds = null;
  });
}
