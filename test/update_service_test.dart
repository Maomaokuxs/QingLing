import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/services/update_service.dart';
import 'package:song_dedup/widgets/service_error_text.dart';

/// 更新检查回归测试：版本号比较与 release JSON 解析（纯函数，不联网）。
void main() {
  group('isNewerVersion 版本比较', () {
    test('release 高一位 → 有更新', () {
      expect(UpdateService.isNewerVersion('0.2.2', '0.2.1+2026'), isTrue);
      expect(UpdateService.isNewerVersion('0.3.0', '0.2.1+2026'), isTrue);
      expect(UpdateService.isNewerVersion('1.0.0', '0.2.1+2026'), isTrue);
    });

    test('版本号相等（build 号不同也不算新）→ 无更新', () {
      expect(UpdateService.isNewerVersion('0.2.1', '0.2.1+2026'), isFalse);
      expect(UpdateService.isNewerVersion('0.2.1', '0.2.1+1'), isFalse);
    });

    test('release 更低 → 无更新', () {
      expect(UpdateService.isNewerVersion('0.2.0', '0.2.1+2026'), isFalse);
      expect(UpdateService.isNewerVersion('0.1.9', '0.2.1+2026'), isFalse);
    });

    test('tag 带 v 前缀、版本号缺段都能比', () {
      expect(UpdateService.isNewerVersion('v0.2.2', '0.2.1+2026'), isTrue);
      expect(UpdateService.isNewerVersion('0.3', '0.2.1+2026'), isTrue);
      expect(UpdateService.isNewerVersion('1', '0.2.1+2026'), isTrue);
    });

    test('解析失败 → 不报假更新', () {
      expect(UpdateService.isNewerVersion('', '0.2.1+2026'), isFalse);
      expect(UpdateService.isNewerVersion('abc', '0.2.1+2026'), isFalse);
      expect(UpdateService.isNewerVersion('0.2.1', 'xyz'), isFalse);
      expect(UpdateService.isNewerVersion('0.2.1.4', '0.2.1+2026'), isFalse);
    });
  });

  group('UpdateInfo.fromReleaseJson', () {
    Map<String, dynamic> releaseJson({List<Map<String, dynamic>>? assets}) {
      return {
        'tag_name': 'v0.2.2',
        'name': '清聆 0.2.2',
        'body': '修复若干问题',
        'assets':
            assets ??
            [
              {
                'name': 'app-release.apk',
                'browser_download_url':
                    'https://github.com/Maomaokuxs/QingLing/releases/download/v0.2.2/app-release.apk',
                'size': 20132659,
              },
            ],
      };
    }

    test('正常 release 解析出版本、说明与 APK 地址', () {
      final info = UpdateInfo.fromReleaseJson(releaseJson());
      expect(info, isNotNull);
      expect(info!.tag, 'v0.2.2');
      expect(info.version, '0.2.2');
      expect(info.name, '清聆 0.2.2');
      expect(info.notes, '修复若干问题');
      expect(info.apkUrl.contains('app-release.apk'), isTrue);
      expect(info.apkSizeBytes, 20132659);
    });

    test('无 APK 资源 → null（不当成可用更新）', () {
      expect(
        UpdateInfo.fromReleaseJson(
          releaseJson(
            assets: [
              {
                'name': 'notes.txt',
                'browser_download_url': 'https://example.com/notes.txt',
                'size': 123,
              },
            ],
          ),
        ),
        isNull,
      );
      expect(UpdateInfo.fromReleaseJson(releaseJson(assets: [])), isNull);
    });

    test('多个资源时挑出 .apk 的那一个', () {
      final info = UpdateInfo.fromReleaseJson(
        releaseJson(
          assets: [
            {
              'name': 'checksums.txt',
              'browser_download_url': 'https://example.com/checksums.txt',
              'size': 100,
            },
            {
              'name': 'app-release.apk',
              'browser_download_url': 'https://example.com/app-release.apk',
              'size': 999,
            },
          ],
        ),
      );
      expect(info, isNotNull);
      expect(info!.apkUrl, 'https://example.com/app-release.apk');
      expect(info.apkSizeBytes, 999);
    });
  });

  group('UpdateService.tagFromLocation 网页重定向取 tag', () {
    test('完整地址取最后一段', () {
      expect(
        UpdateService.tagFromLocation(
            'https://github.com/Maomaokuxs/QingLing/releases/tag/v0.2.1'),
        'v0.2.1',
      );
    });

    test('相对地址也能取', () {
      expect(
        UpdateService.tagFromLocation(
            '/Maomaokuxs/QingLing/releases/tag/v0.3.0'),
        'v0.3.0',
      );
    });

    test('空串与非法地址返回空串', () {
      expect(UpdateService.tagFromLocation(''), '');
      expect(UpdateService.tagFromLocation('not a url ://'), '');
    });
  });

  group('decideUpdate 热修复判定', () {
    test('新版本', () {
      expect(UpdateService.decideUpdate(releaseVersion:'0.2.3',currentVersion:'0.2.2',releaseBuild:'abc',currentBuild:'def'), UpdateDecision.newVersion);
    });
    test('同版本构建不同 → 热修复', () {
      expect(UpdateService.decideUpdate(releaseVersion:'0.2.2',currentVersion:'0.2.2',releaseBuild:'abc1234',currentBuild:'def5678'), UpdateDecision.hotfix);
    });
    test('同版本同构建 → 最新；构建未知/dev 不报热修复', () {
      expect(UpdateService.decideUpdate(releaseVersion:'0.2.2',currentVersion:'0.2.2',releaseBuild:'abc',currentBuild:'abc'), UpdateDecision.upToDate);
      expect(UpdateService.decideUpdate(releaseVersion:'0.2.2',currentVersion:'0.2.2'), UpdateDecision.upToDate);
      expect(UpdateService.decideUpdate(releaseVersion:'0.2.2',currentVersion:'0.2.2',releaseBuild:'abc',currentBuild:'dev'), UpdateDecision.upToDate);
    });
  });

  group('SHA-256 校验', () {
    test('parseSha256File 取哈希', () {
      final h='a'*64;
      expect(UpdateService.parseSha256File('$h  QingLing-0.2.2-arm64.apk'), h);
      expect(UpdateService.parseSha256File('no hash'), isNull);
    });
    test('verifyApkSha256 通过/失败', () async {
      final f=File('${Directory.systemTemp.path}/ql_sha_test.bin');
      await f.writeAsBytes([1,2,3,4]);
      final h=sha256.convert([1,2,3,4]).toString();
      expect(await UpdateService.verifyApkSha256(f.path,h), isTrue);
      expect(await UpdateService.verifyApkSha256(f.path,'b'*64), isFalse);
      expect(await UpdateService.verifyApkSha256(f.path,''), isFalse);
      await f.delete();
    });
    test('release 解析校验与 update.json 地址', () {
      final info=UpdateInfo.fromReleaseJson({'tag_name':'v0.2.2','name':'x','body':'','assets':[
        {'name':'QingLing-0.2.2-arm64.apk','browser_download_url':'https://e/a.apk','size':1},
        {'name':'QingLing-0.2.2-arm64.apk.sha256','browser_download_url':'https://e/a.apk.sha256','size':1},
        {'name':'update.json','browser_download_url':'https://e/update.json','size':1},
      ]});
      expect(info!.sha256Url,'https://e/a.apk.sha256');
      expect(info.updateJsonUrl,'https://e/update.json');
    });
  });

  group('失败分类错误码', () {
    test('限流/404/服务器错误分开', () {
      expect(UpdateService.classifyHttpFailure(status: 403).code,
          ServiceErrorCode.httpRateLimited);
      expect(UpdateService.classifyHttpFailure(status: 429).code,
          ServiceErrorCode.httpRateLimited);
      expect(UpdateService.classifyHttpFailure(status: 404).code,
          ServiceErrorCode.httpNotFound);
      final e500 = UpdateService.classifyHttpFailure(status: 500);
      expect(e500.code, ServiceErrorCode.updateServerStatus);
      expect(e500.statusCode, 500);
      expect(serviceErrorText(e500), '服务器返回 500');
    });
    test('网络异常分开', () {
      expect(
          UpdateService.classifyHttpFailure(
                  exceptionMessage: 'UnknownHostException: api.github.com')
              .code,
          ServiceErrorCode.httpDnsFailure);
      expect(
          UpdateService.classifyHttpFailure(
                  exceptionMessage: 'SocketTimeoutException: timed out')
              .code,
          ServiceErrorCode.httpTimeout);
      expect(
          UpdateService.classifyHttpFailure(
                  exceptionMessage: 'ConnectException: Failed to connect')
              .code,
          ServiceErrorCode.httpConnectFailure);
    });
    test('下载顺序 GitHub 优先且 EOF 归连接失败', () {
      const info = UpdateInfo(
        tag: 'v0.2.2',
        name: 'v0.2.2',
        notes: '',
        apkSizeBytes: 1,
        apkUrl:
            'https://github.com/Maomaokuxs/QingLing/releases/download/v0.2.2/QingLing-0.2.2-arm64.apk',
        mirrorApkUrl:
            'https://gitee.com/Maomaokuxs/QingLing/releases/download/v0.2.2/QingLing-0.2.2-arm64.apk',
      );
      expect(UpdateService.downloadUrlOrder(info).first, contains('github.com'));
      expect(UpdateService.downloadUrlOrder(info).last, contains('gitee.com'));
      expect(
        UpdateService.classifyHttpFailure(
          exceptionMessage: 'IOException: unexpected end of stream',
        ).code,
        ServiceErrorCode.httpConnectFailure,
      );
    });
    test('下载异常分类', () {
      expect(
          UpdateService.describeDownloadError(PlatformException(
                  code: 'HTTP_ERROR', message: '下载失败：HTTP 404'))
              .code,
          ServiceErrorCode.httpNotFound);
      expect(UpdateService.describeDownloadError(Exception('x')).code,
          ServiceErrorCode.downloadCheckNetwork);
      expect(
          UpdateService.describeDownloadError(const ServiceError(
                  ServiceErrorCode.downloadEmptyResult))
              .code,
          ServiceErrorCode.downloadCheckNetwork);
    });
    test('校验结果三态', () {
      expect(const Sha256FetchResult.missing().missing, isTrue);
      expect(const Sha256FetchResult(value: 'abc').value, 'abc');
      expect(
          const Sha256FetchResult(
                  error: ServiceError(ServiceErrorCode.httpTimeout))
              .error
              ?.code,
          ServiceErrorCode.httpTimeout);
    });
  });
}
