import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/backup_service.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/widgets/service_error_text.dart';

void main() {
  group('错误码映射文案', () {
    test('每个错误码都有原样文案', () {
      final expected = <ServiceError, String>{
        const ServiceError(ServiceErrorCode.audioPermissionDenied):
            '未授予音频读取权限，请在系统设置中允许"音乐与音频"权限',
        const ServiceError(ServiceErrorCode.scanIncomplete):
            '扫描未完成，已保留上次完整结果，请重试',
        const ServiceError(ServiceErrorCode.scanScopeEmpty):
            '扫描范围为空，请先在设置里选择至少一个目录，已保留上次完整结果',
        const ServiceError(ServiceErrorCode.backupWriteFailed): '写入备份文件失败',
        const ServiceError(ServiceErrorCode.backupVerifyFailed): '备份文件写入后校验失败',
        const ServiceError(ServiceErrorCode.backupReadFailed): '备份文件读取失败',
        const ServiceError(ServiceErrorCode.backupInvalid): '不是有效的备份文件',
        const ServiceError(ServiceErrorCode.backupNotQingLing): '不是清聆的备份文件',
        const ServiceError(ServiceErrorCode.backupMissingFormatVersion):
            '备份文件缺少格式版本号',
        const ServiceError(ServiceErrorCode.backupVersionTooHigh):
            '备份文件版本过高，请先升级清聆',
        const ServiceError(ServiceErrorCode.backupMalformed): '备份文件结构不正确',
        const ServiceError(ServiceErrorCode.backupImportFailed): '恢复失败',
        const ServiceError(ServiceErrorCode.updateCurrentVersionUnreadable):
            '无法读取当前版本',
        const ServiceError(
          ServiceErrorCode.updateServerStatus,
          statusCode: 500,
        ): '服务器返回 500',
        const ServiceError(ServiceErrorCode.updateMalformedData): '返回数据异常',
        const ServiceError(ServiceErrorCode.updateNoReleases): '暂无可用更新',
        const ServiceError(
          ServiceErrorCode.updateLatestFetchFailed,
          cause: ServiceError(ServiceErrorCode.httpTimeout),
        ): '获取最新版本失败：连接超时，请检查网络或代理',
        const ServiceError(ServiceErrorCode.updateFetchFailedRetryLater):
            '获取最新版本失败，请稍后再试',
        const ServiceError(ServiceErrorCode.httpRateLimited): '请求太频繁被限流，请稍后再试',
        const ServiceError(ServiceErrorCode.httpNotFound): '服务器上没有这个文件',
        const ServiceError(ServiceErrorCode.httpDnsFailure):
            '网络不通，域名解析失败，请检查网络或代理',
        const ServiceError(ServiceErrorCode.httpTimeout): '连接超时，请检查网络或代理',
        const ServiceError(ServiceErrorCode.httpConnectFailure):
            '连接失败，请检查网络或代理',
        const ServiceError(ServiceErrorCode.httpTlsFailure): '安全连接失败，请检查网络或代理',
        const ServiceError(ServiceErrorCode.httpNetworkFailure):
            '网络请求失败，请检查网络或代理',
        const ServiceError(ServiceErrorCode.downloadEmptyResult): '下载失败',
        const ServiceError(ServiceErrorCode.downloadCheckNetwork):
            '请检查网络或代理后重试',
      };
      // 覆盖全部错误码，无遗漏
      expect(
        expected.keys.map((e) => e.code).toSet(),
        ServiceErrorCode.values.toSet(),
      );
      for (final entry in expected.entries) {
        expect(
          serviceErrorText(entry.key),
          entry.value,
          reason: '${entry.key.code}',
        );
      }
    });

    test('备份异常只带错误码，界面映射出原样文案', () {
      expect(
        () => BackupService.parseBackup('not json'),
        throwsA(
          isA<BackupException>().having(
            (e) => serviceErrorText(e),
            'text',
            '不是有效的备份文件',
          ),
        ),
      );
    });

    test('任意异常展示不直出原文，服务错误按码映射', () {
      expect(
        errorDisplayText(
          const ServiceError(ServiceErrorCode.audioPermissionDenied),
        ),
        '未授予音频读取权限，请在系统设置中允许"音乐与音频"权限',
      );
      expect(errorDisplayText(Exception('x')), '原因不明，详情见诊断导出');
      expect(
        errorDisplayText(const FormatException('Unexpected character')),
        '原因不明，详情见诊断导出',
      );
    });
  });
}
