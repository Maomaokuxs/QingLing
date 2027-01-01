import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/data_dir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('#7 数据目录 prefs 写失败内存不切换', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('dd_r2_');
    addTearDown(() => dir.delete(recursive: true));
    DataDir.testStoreForDesc = (_) => LocalDataStore(dir);
    var writes = 0;
    DataDir.testPrefWriter = (key, value) async {
      writes++;
      return writes != 2; // 第二笔写失败
    };
    addTearDown(() {
      DataDir.testStoreForDesc = null;
      DataDir.testPrefWriter = null;
    });
    final ok = await DataDir.switchTo(
      uri: 'content://tree/x',
      path: '自定义/清聆',
      moveExisting: false,
    );
    expect(ok, isFalse);
    expect(DataDir.isCustom, isFalse, reason: '写失败内存必须保持旧根');
    expect(DataDir.displayPath, DataDir.defaultDisplayPath);
    expect(DataDir.rootDesc['type'], 'default');
  });
}
