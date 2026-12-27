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
  test('英文取首字母大写，数字符号生僻字归 #', () {
    expect(nameInitial('apple'), 'A');
    expect(nameInitial('Zebra'), 'Z');
    expect(nameInitial('123'), '#');
    expect(nameInitial(''), '#');
    expect(nameInitial('龘'), '#');
  });
  test('排序：首字母序、同字母名称序、# 最后', () {
    final names = ['夜色', '海边', '晨光', 'apple', '123', '樱花'];
    names.sort(compareByNameInitial);
    expect(names.first, 'apple');
    expect(names[1], '晨光');
    expect(names[2], '海边');
    expect(names.last, '123');
    // 同为 Y：夜色与樱花相邻
    expect((names.indexOf('夜色') - names.indexOf('樱花')).abs(), 1);
  });
}
