import '../services/service_error.dart';

/// 界面层错误文案：按服务层错误码映射，用户看到的文案与
/// 收回前服务层文案逐字一致。
String serviceErrorText(ServiceError error) {
  return switch (error.code) {
    ServiceErrorCode.audioPermissionDenied => '未授予音频读取权限，请在系统设置中允许"音乐与音频"权限',
    ServiceErrorCode.scanIncomplete => '扫描未完成，已保留上次完整结果，请重试',
    ServiceErrorCode.scanScopeEmpty => '扫描范围为空，请先在设置里选择至少一个目录，已保留上次完整结果',
    ServiceErrorCode.backupWriteFailed => '写入备份文件失败',
    ServiceErrorCode.backupVerifyFailed => '备份文件写入后校验失败',
    ServiceErrorCode.backupReadFailed => '备份文件读取失败',
    ServiceErrorCode.backupInvalid => '不是有效的备份文件',
    ServiceErrorCode.backupNotQingLing => '不是清聆的备份文件',
    ServiceErrorCode.backupMissingFormatVersion => '备份文件缺少格式版本号',
    ServiceErrorCode.backupVersionTooHigh => '备份文件版本过高，请先升级清聆',
    ServiceErrorCode.backupMalformed => '备份文件结构不正确',
    ServiceErrorCode.backupImportFailed => '恢复失败',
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

/// 任意异常的展示文本：服务层错误按码映射；其他异常不直出
/// 原文（可能含英文串、路径或链接），只给中性提示，
/// 原异常由调用方记日志、经诊断导出查看。
String errorDisplayText(Object error) {
  if (error is ServiceError) return serviceErrorText(error);
  return '原因不明，详情见诊断导出';
}

/// 歌单文件解析的 FormatException 只有这几句是服务层写好的人话，
/// 其余（如 JSON 解码的英文串）一律换中性文案，不直出 message。
String playlistImportErrorText(FormatException error) {
  const known = {'不是歌单文件', '歌单格式损坏', '文件里没有歌单', '文件里没有歌曲'};
  final msg = error.message;
  if (known.contains(msg)) return '导入失败：$msg';
  return '导入失败，文件内容无法识别，请确认选的是歌单文件';
}
