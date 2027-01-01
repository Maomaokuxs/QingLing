import '../services/service_error.dart';

/// 界面层错误文案：按服务层错误码映射，用户看到的文案与
/// 收回前服务层文案逐字一致。
String serviceErrorText(ServiceError error) {
  return switch (error.code) {
    ServiceErrorCode.audioPermissionDenied => '未授予音频读取权限，请在系统设置中允许"音乐与音频"权限',
    ServiceErrorCode.scanIncomplete => '扫描不完整（有目录读不了或文件批量失败），已保留上次完整结果',
    ServiceErrorCode.scanScopeEmpty => '扫描范围为空，请先在设置里选择至少一个目录，已保留上次完整结果',
    ServiceErrorCode.backupWriteFailed => '写入备份文件失败',
    ServiceErrorCode.backupVerifyFailed => '备份文件写入后校验失败',
    ServiceErrorCode.backupReadFailed => '备份文件读取失败',
    ServiceErrorCode.backupInvalid => '不是有效的备份文件',
    ServiceErrorCode.backupNotQingLing => '不是清聆的备份文件',
    ServiceErrorCode.backupMissingFormatVersion => '备份文件缺少格式版本号',
    ServiceErrorCode.backupVersionTooHigh => '备份文件版本过高，请先升级清聆',
    ServiceErrorCode.backupMalformed => '备份文件结构不正确',
    ServiceErrorCode.backupImportFailed => '恢复失败，已还原到恢复前状态',
    ServiceErrorCode.updateCurrentVersionUnreadable => '无法读取当前版本',
    ServiceErrorCode.updateServerStatus =>
      error.statusCode == null ? '服务器返回异常' : '服务器返回 ${error.statusCode}',
    ServiceErrorCode.updateMalformedData => '返回数据异常',
    ServiceErrorCode.updateNoReleases => '暂无可用更新',
    ServiceErrorCode.updateLatestFetchFailed =>
      error.cause == null
          ? '获取最新版本失败，请稍后再试'
          : '获取最新版本失败：${serviceErrorText(error.cause!)}',
    ServiceErrorCode.updateFetchFailedRetryLater => '获取最新版本失败，请稍后再试',
    ServiceErrorCode.httpRateLimited => '请求太频繁被限流，请稍后再试',
    ServiceErrorCode.httpNotFound => '服务器上没有这个文件',
    ServiceErrorCode.httpDnsFailure => '网络不通，域名解析失败，请检查网络或代理',
    ServiceErrorCode.httpTimeout => '连接超时，请检查网络或代理',
    ServiceErrorCode.httpConnectFailure => '连接失败，请检查网络或代理',
    ServiceErrorCode.httpTlsFailure => '安全连接失败，请检查网络或代理',
    ServiceErrorCode.httpNetworkFailure => '网络请求失败，请检查网络或代理',
    ServiceErrorCode.downloadEmptyResult => '下载失败',
    ServiceErrorCode.downloadCheckNetwork => '请检查网络或代理后重试',
  };
}

/// 任意异常的展示文本：服务层错误按码映射，并保留原 Exception
/// 前缀（扫描失败状态/提示原样显示 `Exception: <文案>`）；
/// 其他异常原样 toString。
String errorDisplayText(Object error) {
  if (error is ServiceError) return 'Exception: ${serviceErrorText(error)}';
  return '$error';
}
