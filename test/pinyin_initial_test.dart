import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/pinyin_initial.dart';

void main() {
  test('中文按拼音首字母归类', () {
    expect(nameInitial('夜色练习曲'), 'Y');
    expect(nameInitial('海边信笺'), 'H');
    expect(nameInitial('樱花站台'), 'Y');
    expect(nameInitial('山间清晨'), 'S');
    expect(nameInitial('晨光练习'), 'C');
    expect(nameInitial('爱'), 'A');
    expect(nameInitial('周杰伦'), 'Z');
  });
  test('英文取首字母大写，数字归 0，符号生僻字归 #', () {
    expect(nameInitial('apple'), 'A');
    expect(nameInitial('Zebra'), 'Z');
    expect(nameInitial('123'), '0');
    expect(nameInitial(''), '#');
    expect(nameInitial('龘'), '#');
    expect(nameInitial('９９'), '0');
    expect(nameInitial('!hello'), '#');
  });
  test('排序：0 在前、首字母序、同字母名称序、# 最后', () {
    final names = ['夜色', '海边', '晨光', 'apple', '123', '樱花', '龘'];
    names.sort(compareByNameInitial);
    expect(names.first, '123');
    expect(names[1], 'apple');
    expect(names[2], '晨光');
    expect(names[3], '海边');
    expect(names.last, '龘');
    // 同为 Y：夜色与樱花相邻
    expect((names.indexOf('夜色') - names.indexOf('樱花')).abs(), 1);
  });
}
