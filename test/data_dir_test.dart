import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/data_dir_service.dart';
import 'package:song_dedup/services/export_list_service.dart';

/// copyIn 永远失败的存储：模拟迁移中途失败。
class _FailingStore extends LocalDataStore {
  _FailingStore(super.root);
  @override
  Future<bool> copyIn(String sub, String name, String srcPath) async => false;
}

/// 数据目录统一存放：记录格式兼容、Music 目录拦截、本地存储结构。
void main() {
  group('trash_log 格式兼容', () {
    test('旧格式纯数组可读', () {
      final raw = jsonEncode([
        {
          'originalPath': '/m/a.mp3',
          'trashPath': '/old/trash/1_a.mp3',
          'size': 10,
          'name': 'a.mp3',
          'time': '2026-12-25T00:00:00.000',
          'batchId': 'b1',
        }
      ]);
      final records = parseTrashLog(raw);
      expect(records.length, 1);
      expect(records.first['trashPath'], '/old/trash/1_a.mp3');
    });

    test('新格式带 version 可读且往返一致', () {
      final encoded = encodeTrashLog([
        {'trashPath': '1_a.mp3'}
      ]);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;
      expect(decoded['version'], 1);
      expect(parseTrashLog(encoded).first['trashPath'], '1_a.mp3');
    });

    test('坏数据返回空列表不抛', () {
      expect(parseTrashLog('not json'), isEmpty);
      expect(parseTrashLog('{"version":1}'), isEmpty);
    });
  });

  group('Music 目录拦截', () {
    test('公共 Music 内拦截', () {
      expect(DataDir.isInMusicDir('/storage/emulated/0/Music'), isTrue);
      expect(DataDir.isInMusicDir('/storage/emulated/0/Music/清聆'), isTrue);
      expect(DataDir.isInMusicDir('Music/清聆'), isTrue);
    });

    test('Download/Documents 不拦，名字含 Music 的子目录不误拦', () {
      expect(DataDir.isInMusicDir('/storage/emulated/0/Download/清聆'), isFalse);
      expect(DataDir.isInMusicDir('/storage/emulated/0/Documents/清聆'), isFalse);
      expect(
          DataDir.isInMusicDir('/storage/emulated/0/Download/Music备份'), isFalse);
    });
  });

  group('LocalDataStore 结构', () {
    late Directory base;
    setUp(() async {
      base = await Directory.systemTemp.createTemp('data_dir_test');
    });
    tearDown(() async {
      if (await base.exists()) await base.delete(recursive: true);
    });

    test('ensureStructure 建三个中文子目录与 .nomedia', () async {
      final store = LocalDataStore(Directory('${base.path}/清聆'));
      await store.ensureStructure();
      for (final sub in DataDir.subs) {
        expect(Directory('${base.path}/清聆/$sub').existsSync(), isTrue);
        expect(File('${base.path}/清聆/$sub/.nomedia').existsSync(), isTrue);
      }
    });

    test('ensureStructure 重复跑不增殖 .nomedia', () async {
      final store = LocalDataStore(Directory('${base.path}/清聆'));
      await store.ensureStructure();
      await store.ensureStructure();
      await store.ensureStructure();
      for (final sub in DataDir.subs) {
        final names = Directory('${base.path}/清聆/$sub')
            .listSync()
            .map((e) => e.path.split('/').last)
            .toList();
        expect(names, ['.nomedia'], reason: '$sub 应只有一个 .nomedia');
      }
    });

    test('writeText/readText/list/delete 往返', () async {
      final store = LocalDataStore(Directory('${base.path}/清聆'));
      await store.ensureStructure();
      expect(await store.writeText(DataDir.listSub, '清单_1.txt', 'hello'),
          isTrue);
      expect(await store.readText(DataDir.listSub, '清单_1.txt'), 'hello');
      final entries = await store.list(DataDir.listSub);
      expect(entries.map((e) => e.name), contains('清单_1.txt'));
      expect(await store.sizeOf(DataDir.listSub, '清单_1.txt'), 5);
      expect(await store.delete(DataDir.listSub, '清单_1.txt'), isTrue);
      expect(await store.exists(DataDir.listSub, '清单_1.txt'), isFalse);
    });
  });

  group('旧回收站迁移重试与标记时机', () {
    late Directory base;
    late Directory legacy;
    late Directory newRoot;

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      base = await Directory.systemTemp.createTemp('migrate_test');
      legacy = Directory('${base.path}/legacy_trash');
      newRoot = Directory('${base.path}/清聆');
      await legacy.create(recursive: true);
      DataDir.legacyTrashFallback = false;
    });
    tearDown(() async {
      DataDir.legacyTrashFallback = false;
      if (await base.exists()) await base.delete(recursive: true);
    });

    Future<void> plantLegacy() async {
      await File('${legacy.path}/1_song.mp3').writeAsBytes([1, 2, 3, 4]);
      await File('${legacy.path}/trash_log.json').writeAsString(jsonEncode([
        {
          'originalPath': '/sdcard/Music/song.mp3',
          'trashPath': '${legacy.path}/1_song.mp3',
          'size': 4,
          'name': 'song.mp3',
          'time': '2026-12-25T12:00:00.000',
          'batchId': 'b1',
        }
      ]));
    }

    test('标记已被误置但旧文件还在时仍迁移（标记不作闸门）', () async {
      SharedPreferences.setMockInitialValues(
          {'data_dir_migrated_v1': true});
      await plantLegacy();
      await DataDir.migrateLegacyTrash(
        legacyDirOverride: legacy,
        storeOverride: LocalDataStore(newRoot),
      );
      expect(File('${newRoot.path}/回收站/1_song.mp3').existsSync(), isTrue);
      final log = File('${newRoot.path}/回收站/trash_log.json');
      expect(log.existsSync(), isTrue);
      final decoded = jsonDecode(await log.readAsString()) as Map;
      expect(decoded['version'], 1);
      expect(parseTrashLog(await log.readAsString()).first['trashPath'],
          '1_song.mp3');
      expect(legacy.listSync(), isEmpty, reason: '旧位置应清干净');
      expect(DataDir.legacyTrashFallback, isFalse);
    });

    test('迁移失败不清旧文件、不置标记；下次重试成功', () async {
      SharedPreferences.setMockInitialValues(
          {'data_dir_migrated_v1': true});
      await plantLegacy();
      await DataDir.migrateLegacyTrash(
        legacyDirOverride: legacy,
        storeOverride: _FailingStore(newRoot),
      );
      expect(File('${legacy.path}/1_song.mp3').existsSync(), isTrue,
          reason: '失败时旧音频必须完整保留');
      expect(File('${legacy.path}/trash_log.json').existsSync(), isTrue);
      expect(DataDir.legacyTrashFallback, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('data_dir_migrated_v1'), isNull,
          reason: '失败绝不能留完成标记');
      // 重试（模拟授权后下一次启动/回前台）
      await DataDir.migrateLegacyTrash(
        legacyDirOverride: legacy,
        storeOverride: LocalDataStore(newRoot),
      );
      expect(File('${newRoot.path}/回收站/1_song.mp3').existsSync(), isTrue);
      expect(legacy.listSync(), isEmpty);
      expect(DataDir.legacyTrashFallback, isFalse);
      expect(prefs.getBool('data_dir_migrated_v1'), isTrue);
    });

    test('旧目录列不了时不置标记、不回退旧位置', () async {
      SharedPreferences.setMockInitialValues(
          {'data_dir_migrated_v1': true});
      await plantLegacy();
      await Process.run('chmod', ['000', legacy.path]);
      addTearDown(() => Process.run('chmod', ['755', legacy.path]));
      // root 跑测试时 000 也能列，跳过断言
      var listable = true;
      try {
        legacy.listSync();
      } catch (_) {
        listable = false;
      }
      if (listable) return;
      await DataDir.migrateLegacyTrash(
        legacyDirOverride: legacy,
        storeOverride: LocalDataStore(newRoot),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('data_dir_migrated_v1'), isNull,
          reason: '列不了不能当没有旧文件置标记');
      expect(DataDir.legacyTrashFallback, isFalse,
          reason: '列不了的目录不能当回收站存储回退');
    });

    test('旧目录为空时置标记且不回退', () async {
      SharedPreferences.setMockInitialValues({});
      await DataDir.migrateLegacyTrash(
        legacyDirOverride: legacy,
        storeOverride: LocalDataStore(newRoot),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('data_dir_migrated_v1'), isTrue);
      expect(DataDir.legacyTrashFallback, isFalse);
    });
  });

  group('export_lists 格式兼容', () {
    late Directory base;
    setUp(() async {
      base = await Directory.systemTemp.createTemp('export_fmt_test');
      ExportListService.testDir = () async => base;
    });
    tearDown(() async {
      ExportListService.testDir = null;
      if (await base.exists()) await base.delete(recursive: true);
    });

    test('旧格式纯数组可读，新写入带 version', () async {
      final f = File('${base.path}/export_lists.json');
      await f.writeAsString(jsonEncode([
        {
          'id': '1',
          'savedAt': '2026-12-25T00:00:00.000',
          'songs': [],
          'source': 'manual',
        }
      ]));
      final loaded = await ExportListService.loadAll();
      expect(loaded.length, 1);
      await ExportListService.delete('1');
      final raw = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      expect(raw['version'], 1);
      expect(raw['lists'], isEmpty);
    });
  });
}
