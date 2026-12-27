import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/pinyin_initial.dart';

void main() {
  test('拼音首字母查表结果不变', () {
    expect(nameInitial('啊'), 'A');
    expect(nameInitial('白'), 'B');
    expect(nameInitial('陈'), 'C');
    expect(nameInitial('张'), 'Z');
    expect(nameInitial('周'), 'Z');
    expect(nameInitial('Apple'), 'A');
    expect(nameInitial('123'), '0');
    expect(nameInitial(''), '#');
    expect(nameInitial('龘'), '#');
  });

  test('3039首排序基准', () {
    const chars = '啊白陈大二风高何金李明南平强人山田王小杨张赵周刘黄吴徐孙胡朱郭罗梁宋郑谢韩唐冯';
    final names = [
      for (var i = 0; i < 3039; i++)
        '${chars[i % chars.length]}${chars[(i * 7) % chars.length]}歌$i',
    ];
    final sw = Stopwatch()..start();
    for (var r = 0; r < 10; r++) {
      final l = [...names]..sort(compareByNameInitial);
      expect(l.length, 3039);
    }
    sw.stop();
    // ignore: avoid_print
    print('3039 sort x10: ${sw.elapsedMilliseconds}ms');
    // 查表后单次排序应远低于旧线性扫描（PC 实测旧约 85ms/次）
    expect(sw.elapsedMilliseconds, lessThan(500));
  });
}
