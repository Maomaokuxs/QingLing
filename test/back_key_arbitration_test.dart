import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/ui/back_arbiter.dart';

/// 返回键测试脚本的断言主体（tools/back_key_test.sh 跑本文件）：
/// 全组合枚举边栏/在线/搜索/搜索下钻/曲库下钻五层开关，
/// 每次返回只命中最高一层，其余层不被连带退掉。
void main() {
  test('返回键全组合：只退最高一层', () {
    const order = [
      BackLayer.drawer,
      BackLayer.online,
      BackLayer.searchDrill,
      BackLayer.search,
      BackLayer.libraryDrill,
    ];
    for (var mask = 0; mask < 32; mask++) {
      final drawer = mask & 1 != 0;
      final online = mask & 2 != 0;
      final search = mask & 4 != 0;
      final searchDrill = mask & 8 != 0;
      final drill = mask & 16 != 0;
      final got = decideBackLayer(
        drawerOpen: drawer,
        onlineOpen: online,
        searchOpen: search,
        searchDrillOpen: searchDrill,
        libraryDrillOpen: drill,
      );
      // 期望：按层序第一个成立的层；搜索下钻须搜索开着才成立。
      final expected = drawer
          ? BackLayer.drawer
          : online
          ? BackLayer.online
          : (search && searchDrill)
          ? BackLayer.searchDrill
          : search
          ? BackLayer.search
          : drill
          ? BackLayer.libraryDrill
          : BackLayer.none;
      expect(got, expected, reason: 'mask=$mask');
      if (got != BackLayer.none) {
        expect(order.contains(got), isTrue);
      }
    }
  });

  test('返回键逐层退：五层全开连按五次逐层关、第六次交系统', () {
    var drawer = true, online = true, search = true;
    var searchDrill = true, drill = true;
    final seen = <BackLayer>[];
    for (var i = 0; i < 6; i++) {
      final layer = decideBackLayer(
        drawerOpen: drawer,
        onlineOpen: online,
        searchOpen: search,
        searchDrillOpen: searchDrill,
        libraryDrillOpen: drill,
      );
      seen.add(layer);
      switch (layer) {
        case BackLayer.drawer:
          drawer = false;
        case BackLayer.online:
          online = false;
        case BackLayer.searchDrill:
          searchDrill = false;
        case BackLayer.search:
          search = false;
        case BackLayer.libraryDrill:
          drill = false;
        case BackLayer.none:
          break;
      }
    }
    expect(seen, [
      BackLayer.drawer,
      BackLayer.online,
      BackLayer.searchDrill,
      BackLayer.search,
      BackLayer.libraryDrill,
      BackLayer.none,
    ]);
  });

  test('在线页内部：搜索开先退搜索，否则退在线', () {
    expect(
      decideOnlineBackLayer(searchOpen: true),
      OnlineBackLayer.search,
    );
    expect(
      decideOnlineBackLayer(searchOpen: false),
      OnlineBackLayer.exitOnline,
    );
  });

  test('外壳与在线页真走仲裁函数（防脚本测了个寂寞）', () {
    final shell = File('lib/screens/prism_shell.dart').readAsStringSync();
    final online = File('lib/screens/online_screen.dart').readAsStringSync();
    expect(shell, contains('decideBackLayer('));
    expect(online, contains('decideOnlineBackLayer('));
    // 单一仲裁：在线页不挂自己的 PopScope 双触发。
    expect(online.contains('return PopScope('), isFalse);
  });
}
