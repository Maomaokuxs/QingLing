import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('#12 检查失败显示无法判断不报唯一一份', () {
    final src = File('lib/widgets/song_details_sheet.dart').readAsStringSync();
    expect(src, contains('_dupCheckFailed'));
    expect(src, contains('无法判断是否有重复'));
    // 失败分支必须先于唯一一份文案判定
    final row = src.substring(src.indexOf('_dupStatusRow'));
    expect(row.indexOf('无法判断是否有重复'),
        lessThan(row.indexOf('唯一一份，无重复')));
    // catch 与无协调器/零时长两处都置失败态
    expect('_dupCheckFailed = true'.allMatches(src).length, greaterThanOrEqualTo(2));
  });
}
