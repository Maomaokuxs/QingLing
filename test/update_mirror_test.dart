import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/update_service.dart';

void main() {
  group('Gitee 镜像与更新日志', () {
    test('镜像 update.json 解析出双源下载地址与校验值', () {
      final info = UpdateService.fromUpdateJson({
        'version': '0.2.2',
        'build': 'abc1234',
        'sha256': 'A' * 64,
        'apkSizeBytes': 123,
      })!;
      expect(info.tag, 'v0.2.2');
      expect(info.apkUrl, contains('github.com'));
      expect(info.mirrorApkUrl, contains('gitee.com'));
      expect(info.sha256Url, contains('github.com'));
      expect(info.mirrorSha256Url, contains('gitee.com'));
      expect(info.buildId, 'abc1234');
      expect(info.expectedSha256, 'a' * 64);
    });

    test('镜像 update.json 无版本返回 null', () {
      expect(UpdateService.fromUpdateJson({'version': ''}), isNull);
    });

    test('changelog.json 取指定版本条目', () {
      final body = jsonEncode({
        'versions': [
          {
            'version': '0.2.2',
            'notes': ['新图标', '正式签名'],
          },
          {
            'version': '0.2.1',
            'notes': ['旧条目'],
          },
        ],
      });
      expect(UpdateService.changelogNotesFor(body, '0.2.2'), '· 新图标\n· 正式签名');
      expect(UpdateService.changelogNotesFor(body, '9.9.9'), '');
      expect(UpdateService.changelogNotesFor('坏数据', '0.2.2'), '');
    });

    test('GitHub release 信息带 Gitee 镜像地址', () {
      final info = UpdateInfo.fromReleaseJson({
        'tag_name': 'v0.2.2',
        'name': 'QingLing 0.2.2',
        'body': '',
        'assets': [
          {
            'name': 'QingLing-0.2.2-arm64.apk',
            'browser_download_url': 'https://github.com/x.apk',
            'size': 1,
          },
        ],
      })!;
      expect(info.mirrorApkUrl,
          'https://gitee.com/Maomaokuxs/QingLing/releases/download/v0.2.2/QingLing-0.2.2-arm64.apk');
    });
  });
}
