/// 服务层错误码：服务只回错误码/类型，不带中文文案；
/// 用户看到的文案由界面层按码映射（widgets/service_error_text.dart）。
enum ServiceErrorCode {
  audioPermissionDenied,

  backupWriteFailed,

  backupVerifyFailed,

  backupReadFailed,

  backupInvalid,

  backupNotQingLing,

  backupMissingFormatVersion,

  backupVersionTooHigh,

  backupMalformed,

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
  String toString() => 'ServiceError(${code.name}'
      '${statusCode == null ? '' : ', statusCode: $statusCode'}'
      '${cause == null ? '' : ', cause: $cause'})';
}
