/// 服务层错误码：服务只回错误码/类型，不带中文文案；
/// 用户看到的文案由界面层按码映射（widgets/service_error_text.dart）。
enum ServiceErrorCode {
  audioPermissionDenied,

  /// 扫描不完整（目录不可读/文件批量失败/缓存写失败），未盖章。
  scanIncomplete,

  /// 扫描范围为空（限定目录但未选任何目录），未扫描、未盖章。
  scanScopeEmpty,

  backupWriteFailed,

  backupVerifyFailed,

  backupReadFailed,

  backupInvalid,

  backupNotQingLing,

  backupMissingFormatVersion,

  backupVersionTooHigh,

  backupMalformed,

  /// 导入中途失败，已用导入前快照回滚。
  backupImportFailed,

  updateCurrentVersionUnreadable,

  updateServerStatus,

  updateMalformedData,

  updateNoReleases,

  updateLatestFetchFailed,

  updateFetchFailedRetryLater,

  httpRateLimited,

  httpNotFound,

  httpDnsFailure,

  httpTimeout,

  httpConnectFailure,

  httpTlsFailure,

  httpNetworkFailure,

  downloadEmptyResult,

  downloadCheckNetwork,
}

/// 服务层错误：错误码 + 可选状态码/内层原因，不含展示文案。
class ServiceError implements Exception {
  final ServiceErrorCode code;
  final int? statusCode;
  final ServiceError? cause;

  const ServiceError(this.code, {this.statusCode, this.cause});

  @override
  String toString() =>
      'ServiceError(${code.name}'
      '${statusCode == null ? '' : ', statusCode: $statusCode'}'
      '${cause == null ? '' : ', cause: $cause'})';
}
