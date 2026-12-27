import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app_version.dart';
import 'app_log.dart';
import 'native_channels.dart';
import 'service_error.dart';

/// 一条可用更新：对应 GitHub 上最新 release 里的 APK 资源。
class UpdateInfo {
  /// release 的 tag，如 v0.2.1。
  final String tag;

  /// release 标题。
  final String name;

  /// release 说明（更新日志）。
  final String notes;

  /// APK 下载地址（release 资源的 browser_download_url）。
  final String apkUrl;

  /// APK 大小（字节），-1 表示未知。
  final int apkSizeBytes;

  /// 校验文件（同名 .apk.sha256）地址，空表示 release 未附。
  final String sha256Url;

  /// update.json 地址（版本/构建编号/校验值），空表示未附。
  final String updateJsonUrl;

  /// 发布构建编号（提交短码），空表示未知。
  final String buildId;

  /// 期望 SHA-256（小写十六进制），空表示未知。
  final String expectedSha256;

  /// 同版本热修复（版本号相同、构建编号不同）。
  final bool isHotfix;

  /// 镜像源 APK 地址（GitHub 与 Gitee 互为镜像），空表示无镜像。
  final String mirrorApkUrl;

  /// 镜像源校验文件地址，空表示无镜像。
  final String mirrorSha256Url;

  const UpdateInfo({
    required this.tag,
    required this.name,
    required this.notes,
    required this.apkUrl,
    required this.apkSizeBytes,
    this.sha256Url = '',
    this.updateJsonUrl = '',
    this.buildId = '',
    this.expectedSha256 = '',
    this.isHotfix = false,
    this.mirrorApkUrl = '',
    this.mirrorSha256Url = '',
  });

  UpdateInfo copyWith({
    String? buildId,
    String? expectedSha256,
    bool? isHotfix,
  }) {
    return UpdateInfo(
      tag: tag,
      name: name,
      notes: notes,
      apkUrl: apkUrl,
      apkSizeBytes: apkSizeBytes,
      sha256Url: sha256Url,
      updateJsonUrl: updateJsonUrl,
      buildId: buildId ?? this.buildId,
      expectedSha256: expectedSha256 ?? this.expectedSha256,
      isHotfix: isHotfix ?? this.isHotfix,
      mirrorApkUrl: mirrorApkUrl,
      mirrorSha256Url: mirrorSha256Url,
    );
  }

  /// 从 GitHub latest release 的 JSON 解析。无 APK 资源返回 null。
  static UpdateInfo? fromReleaseJson(Map<String, dynamic> j) {
    final assets = j['assets'];
    if (assets is! List) return null;
    Map<String, dynamic>? apk;
    var sha256Url = '';
    var updateJsonUrl = '';
    for (final a in assets) {
      if (a is! Map) continue;
      final m = Map<String, dynamic>.from(a);
      final name = (m['name'] as String? ?? '').toLowerCase();
      final url = m['browser_download_url'] as String? ?? '';
      if (name.endsWith('.apk') && apk == null) apk = m;
      if (name.endsWith('.apk.sha256')) sha256Url = url;
      if (name == 'update.json') updateJsonUrl = url;
    }
    if (apk == null) return null;
    final url = apk['browser_download_url'] as String? ?? '';
    if (url.isEmpty) return null;
    final tag = j['tag_name'] as String? ?? '';
    final version = tag.startsWith('v') || tag.startsWith('V')
        ? tag.substring(1)
        : tag;
    return UpdateInfo(
      tag: tag,
      name: j['name'] as String? ?? '',
      notes: j['body'] as String? ?? '',
      apkUrl: url,
      apkSizeBytes: (apk['size'] as num?)?.toInt() ?? -1,
      sha256Url: sha256Url,
      updateJsonUrl: updateJsonUrl,
      mirrorApkUrl: UpdateService.giteeApkUrl(tag, version),
      mirrorSha256Url: '${UpdateService.giteeApkUrl(tag, version)}.sha256',
    );
  }

  /// 去掉 tag 前缀 v 后的版本号，如 v0.2.1 → 0.2.1。
  String get version =>
      tag.startsWith('v') || tag.startsWith('V') ? tag.substring(1) : tag;
}

enum UpdateStatus {
  /// 已是最新版本。
  upToDate,

  /// 有新版本。
  available,

  /// 仓库还没有任何 release。
  noReleases,

  /// 检查失败（网络、限流等）。
  error,
}

class UpdateCheckResult {
  final UpdateStatus status;
  final UpdateInfo? info;

  /// 仅 error 时有内容，只带错误码，文案由界面层映射。
  final ServiceError? error;

  const UpdateCheckResult(this.status, {this.info, this.error});
}

/// 更新检查：查 GitHub 最新 release，与当前版本比对。
///
/// release 的 tag 约定为 v<versionName>，如 v0.2.1；
/// 只比 versionName（0.2.1），不比 build 号（+2026 是开发构建计数）。
/// 未登录调用额度按手机自身 IP 计（每小时 60 次），偶尔检查足够用。
class UpdateService {
  static const _latestUrl =
      'https://api.github.com/repos/Maomaokuxs/QingLing/releases/latest';

  /// Gitee 镜像仓库：只放 update.json/changelog.json 与 Release 附件。
  static const giteeRawBase = 'https://gitee.com/Maomaokuxs/QingLing/raw/main';
  static const githubRawBase =
      'https://raw.githubusercontent.com/Maomaokuxs/QingLing/main';

  static String giteeApkUrl(String tag, String version) =>
      'https://gitee.com/Maomaokuxs/QingLing/releases/download/$tag/QingLing-$version-arm64.apk';

  static String githubApkUrl(String tag, String version) =>
      'https://github.com/Maomaokuxs/QingLing/releases/download/$tag/QingLing-$version-arm64.apk';

  /// 解析镜像 update.json：{version, build, sha256, apkSizeBytes}。
  /// 下载地址按命名规则拼 GitHub 与 Gitee 两条，互为镜像。
  static UpdateInfo? fromUpdateJson(Map<String, dynamic> j) {
    final version = (j['version'] as String? ?? '').trim();
    if (version.isEmpty) return null;
    final tag = 'v$version';
    return UpdateInfo(
      tag: tag,
      name: tag,
      notes: '',
      apkUrl: githubApkUrl(tag, version),
      apkSizeBytes: (j['apkSizeBytes'] as num?)?.toInt() ?? -1,
      sha256Url: '${githubApkUrl(tag, version)}.sha256',
      buildId: j['build'] as String? ?? '',
      expectedSha256: (j['sha256'] as String? ?? '').toLowerCase(),
      mirrorApkUrl: giteeApkUrl(tag, version),
      mirrorSha256Url: '${giteeApkUrl(tag, version)}.sha256',
    );
  }

  /// 解析 changelog.json，返回指定版本的日志条目文本；没有返回 ''。
  static String changelogNotesFor(String body, String version) {
    try {
      final j = jsonDecode(body);
      if (j is! Map) return '';
      final versions = j['versions'];
      if (versions is! List) return '';
      for (final v in versions) {
        if (v is! Map) continue;
        if ((v['version'] as String? ?? '') != version) continue;
        final notes = v['notes'];
        if (notes is! List) return '';
        return notes.map((n) => '· $n').join('\n');
      }
    } catch (e) {
      AppLog.warn('update_service ignored error', e);
    }
    return '';
  }

  /// 解析 changelog.json 全部版本（新到旧原样保留）。
  static List<({String version, String date, List<String> notes})>
  parseChangelog(String body) {
    try {
      final j = jsonDecode(body);
      if (j is! Map) return const [];
      final versions = j['versions'];
      if (versions is! List) return const [];
      return [
        for (final v in versions)
          if (v is Map && (v['version'] as String? ?? '').isNotEmpty)
            (
              version: v['version'] as String,
              date: v['date'] as String? ?? '',
              notes: [for (final n in (v['notes'] as List? ?? const [])) '$n'],
            ),
      ];
    } catch (e) {
      AppLog.warn('update_service ignored error', e);
    }
    return const [];
  }

  /// 拉全部更新日志：GitHub 与 Gitee 并行竞速，失败再经本地代理重试一轮。
  static Future<List<({String version, String date, List<String> notes})>>
  fetchChangelog() async {
    Future<List<({String version, String date, List<String> notes})>> round(
      bool viaProxy,
    ) async {
      final results = await Future.wait([
        for (final base in [githubRawBase, giteeRawBase])
          () async {
            try {
              final res = await _nativeGet(
                '$base/changelog.json',
                viaProxy: viaProxy,
              );
              final status = res['status'] as int? ?? 0;
              if (status != 200) {
                AppLog.warn(
                  'update changelog $base viaProxy=$viaProxy HTTP $status',
                );
                return const <
                  ({String version, String date, List<String> notes})
                >[];
              }
              return parseChangelog(res['body'] as String? ?? '');
            } catch (e) {
              AppLog.warn('update changelog $base viaProxy=$viaProxy', e);
              return const <
                ({String version, String date, List<String> notes})
              >[];
            }
          }(),
      ]);
      for (final r in results) {
        if (r.isNotEmpty) return r;
      }
      return const [];
    }

    final direct = await round(false);
    if (direct.isNotEmpty) return direct;
    if (await probeProxy()) return round(true);
    return const [];
  }

  /// 拉指定版本更新日志文本：复用全部日志竞速结果。
  static Future<String> fetchChangelogNotes(String version) async {
    for (final v in await fetchChangelog()) {
      if (v.version == version && v.notes.isNotEmpty) {
        return v.notes.map((n) => '· $n').join('\n');
      }
    }
    return '';
  }

  /// Gitee 镜像查最新版本：拉镜像 update.json。失败返回 null。
  static Future<UpdateInfo?> _infoViaGitee({bool viaProxy = false}) async {
    final res = await _nativeGet(
      '$giteeRawBase/update.json',
      viaProxy: viaProxy,
    );
    if ((res['status'] as int? ?? 0) != 200) return null;
    final j = jsonDecode(res['body'] as String? ?? '');
    if (j is! Map<String, dynamic>) return null;
    return fromUpdateJson(j);
  }

  /// 本地 HTTP 代理（FlClash 混合端口）：TUN 路径全失败时的显式兜底。
  /// 三路默认都走系统路由（TUN 同一路径），TUN 假活时一起失败；
  /// 显式经代理重试走的是另一条路。
  static const proxyHost = '127.0.0.1';
  static const proxyPort = 7890;

  /// 单请求超时：并行竞速后总等待约等于最慢一路，不再串行叠加。
  static const _requestTimeoutMs = 6000;

  /// 探活本地代理：连得上才用，连不上不浪费一轮重试。
  static Future<bool> probeProxy() async {
    try {
      final socket = await Socket.connect(
        proxyHost,
        proxyPort,
        timeout: const Duration(milliseconds: 800),
      );
      socket.destroy();
      return true;
    } catch (e) {
      AppLog.warn('update proxy probe failed', e);
      return false;
    }
  }

  /// 经原生 HttpURLConnection GET（走 Android 系统解析，能感知 VPN/Clash，
  /// Dart 的 HttpClient 读不到系统 DNS 时解析失败）。
  /// [viaProxy] 时显式经本地 HTTP 代理，不走系统路由/TUN。
  /// 返回 status/location/body；网络异常时抛 PlatformException。
  static Future<Map<String, dynamic>> _nativeGet(
    String url, {
    bool followRedirects = true,
    bool viaProxy = false,
  }) async {
    final res = await UpdateChannel.channel
        .invokeMethod<Map<dynamic, dynamic>>('httpGet', {
          'url': url,
          'followRedirects': followRedirects,
          'timeoutMs': _requestTimeoutMs,
          if (viaProxy) 'proxyHost': proxyHost,
          if (viaProxy) 'proxyPort': proxyPort,
        });
    return Map<String, dynamic>.from(res ?? {});
  }

  /// 查最新 release：API / 网页 / Gitee 三路并行竞速（按此优先序取结果），
  /// 全失败后探活本地代理，活着再经代理并行重试一轮。
  /// 三路默认同走 TUN，TUN 假活时一起失败，代理轮是另一条路。
  static Future<UpdateCheckResult> checkForUpdate() async {
    String current;
    try {
      current = await AppVersion.get();
    } catch (e) {
      AppLog.warn('update_service error', e);
      return const UpdateCheckResult(
        UpdateStatus.error,
        error: ServiceError(ServiceErrorCode.updateCurrentVersionUnreadable),
      );
    }
    final direct = await _checkRound(current, viaProxy: false);
    if (direct.status != UpdateStatus.error) return direct;
    if (await probeProxy()) {
      final proxied = await _checkRound(current, viaProxy: true);
      if (proxied.status != UpdateStatus.error) return proxied;
      return proxied;
    }
    return direct;
  }

  static Future<UpdateCheckResult> _checkRound(
    String current, {
    required bool viaProxy,
  }) async {
    Future<UpdateCheckResult> guard(
      String route,
      Future<UpdateCheckResult> Function() run,
    ) async {
      try {
        final r = await run();
        if (r.status == UpdateStatus.error) {
          AppLog.warn(
            'update $route route viaProxy=$viaProxy failed: ${r.error}',
          );
        }
        return r;
      } catch (e) {
        AppLog.warn('update $route route viaProxy=$viaProxy', e);
        return UpdateCheckResult(
          UpdateStatus.error,
          error: e is PlatformException
              ? classifyHttpFailure(exceptionMessage: e.message)
              : const ServiceError(ServiceErrorCode.httpNetworkFailure),
        );
      }
    }

    final results = await Future.wait([
      guard('api', () => _checkViaApi(current, viaProxy: viaProxy)),
      guard('web', () => _checkViaWeb(current, viaProxy: viaProxy)),
      guard('gitee', () async {
        final info = await _infoViaGitee(viaProxy: viaProxy);
        if (info == null) {
          return const UpdateCheckResult(
            UpdateStatus.error,
            error: ServiceError(ServiceErrorCode.httpNetworkFailure),
          );
        }
        final decision = decideUpdate(
          releaseVersion: info.version,
          currentVersion: current,
          releaseBuild: info.buildId,
          currentBuild: AppVersion.buildId,
        );
        if (decision != UpdateDecision.upToDate) {
          return UpdateCheckResult(
            UpdateStatus.available,
            info: info.copyWith(isHotfix: decision == UpdateDecision.hotfix),
          );
        }
        return UpdateCheckResult(UpdateStatus.upToDate, info: info);
      }),
    ]);
    for (final r in results) {
      if (r.status != UpdateStatus.error) return r;
    }
    // 全失败：保留分类最具体的一路（限流/超时/DNS 等），不笼统报失败。
    return results.firstWhere(
      (r) =>
          r.error != null &&
          r.error!.code != ServiceErrorCode.updateFetchFailedRetryLater &&
          r.error!.code != ServiceErrorCode.httpNetworkFailure,
      orElse: () => results.first,
    );
  }

  /// 走 GitHub API 查最新 release。网络异常（PlatformException）不吞，
  /// 直接抛给上层兜底。
  static Future<UpdateCheckResult> _checkViaApi(
    String current, {
    bool viaProxy = false,
  }) async {
    final res = await _nativeGet(_latestUrl, viaProxy: viaProxy);
    final status = res['status'] as int? ?? 0;
    final body = res['body'] as String? ?? '';
    if (status == 404) {
      return const UpdateCheckResult(UpdateStatus.noReleases);
    }
    if (status != 200) {
      return UpdateCheckResult(
        UpdateStatus.error,
        error: ServiceError(
          ServiceErrorCode.updateServerStatus,
          statusCode: status,
        ),
      );
    }
    final raw = jsonDecode(body);
    if (raw is! Map<String, dynamic>) {
      return const UpdateCheckResult(
        UpdateStatus.error,
        error: ServiceError(ServiceErrorCode.updateMalformedData),
      );
    }
    final info = UpdateInfo.fromReleaseJson(raw);
    if (info == null) {
      return const UpdateCheckResult(UpdateStatus.noReleases);
    }
    final enriched = await _enrich(info, viaProxy: viaProxy);
    final decision = decideUpdate(
      releaseVersion: enriched.version,
      currentVersion: current,
      releaseBuild: enriched.buildId,
      currentBuild: AppVersion.buildId,
    );
    if (decision != UpdateDecision.upToDate) {
      return UpdateCheckResult(
        UpdateStatus.available,
        info: enriched.copyWith(isHotfix: decision == UpdateDecision.hotfix),
      );
    }
    return UpdateCheckResult(UpdateStatus.upToDate, info: enriched);
  }

  /// 拉 update.json 补构建编号与校验值；拉不到保持原样。
  static Future<UpdateInfo> _enrich(
    UpdateInfo info, {
    bool viaProxy = false,
  }) async {
    if (info.updateJsonUrl.isEmpty) return info;
    try {
      final res = await _nativeGet(info.updateJsonUrl, viaProxy: viaProxy);
      if ((res['status'] as int? ?? 0) != 200) return info;
      final j = jsonDecode(res['body'] as String? ?? '');
      if (j is! Map) return info;
      return info.copyWith(
        buildId: j['build'] as String? ?? '',
        expectedSha256: (j['sha256'] as String? ?? '').toLowerCase(),
      );
    } catch (e) {
      AppLog.warn('update_service error', e);
      return info;
    }
  }

  /// 强制重新下载用：拿最新 release 信息（不比版本）。
  /// API / 网页 / Gitee 并行竞速，全失败经本地代理重试一轮；
  /// 全失败返回带具体分类的结果，不吞错误。
  static Future<LatestInfoResult> latestInfo() async {
    final direct = await _latestRound(viaProxy: false);
    if (direct.info != null) return direct;
    if (await probeProxy()) return _latestRound(viaProxy: true);
    return direct;
  }

  static Future<LatestInfoResult> _latestRound({required bool viaProxy}) async {
    Future<LatestInfoResult> api() async {
      try {
        final res = await _nativeGet(_latestUrl, viaProxy: viaProxy);
        final status = res['status'] as int? ?? 0;
        if (status == 200) {
          final raw = jsonDecode(res['body'] as String? ?? '');
          if (raw is Map<String, dynamic>) {
            final info = UpdateInfo.fromReleaseJson(raw);
            if (info != null) {
              return LatestInfoResult(
                info: await _enrich(info, viaProxy: viaProxy),
              );
            }
          }
          return const LatestInfoResult(
            error: ServiceError(ServiceErrorCode.updateMalformedData),
          );
        }
        if (status == 404) {
          return const LatestInfoResult(
            error: ServiceError(ServiceErrorCode.updateNoReleases),
          );
        }
        AppLog.warn('update api route viaProxy=$viaProxy HTTP $status');
        return LatestInfoResult(error: classifyHttpFailure(status: status));
      } on PlatformException catch (e) {
        AppLog.warn('update api route viaProxy=$viaProxy', e);
        return LatestInfoResult(
          error: classifyHttpFailure(exceptionMessage: e.message),
        );
      } catch (e) {
        AppLog.warn('update api route viaProxy=$viaProxy', e);
        return const LatestInfoResult(
          error: ServiceError(ServiceErrorCode.updateMalformedData),
        );
      }
    }

    Future<LatestInfoResult> web() async {
      try {
        final info = await _infoViaWeb(viaProxy: viaProxy);
        if (info != null) return LatestInfoResult(info: info);
        AppLog.warn('update web route no tag viaProxy=$viaProxy');
        return const LatestInfoResult(
          error: ServiceError(ServiceErrorCode.updateFetchFailedRetryLater),
        );
      } on PlatformException catch (e) {
        AppLog.warn('update web route viaProxy=$viaProxy', e);
        return LatestInfoResult(
          error: classifyHttpFailure(exceptionMessage: e.message),
        );
      }
    }

    Future<LatestInfoResult> gitee() async {
      try {
        final info = await _infoViaGitee(viaProxy: viaProxy);
        if (info != null) return LatestInfoResult(info: info);
        AppLog.warn('update gitee route empty viaProxy=$viaProxy');
        return const LatestInfoResult(
          error: ServiceError(ServiceErrorCode.httpNetworkFailure),
        );
      } catch (e) {
        AppLog.warn('update gitee route viaProxy=$viaProxy', e);
        return LatestInfoResult(
          error: e is PlatformException
              ? classifyHttpFailure(exceptionMessage: e.message)
              : const ServiceError(ServiceErrorCode.httpNetworkFailure),
        );
      }
    }

    final results = await Future.wait([api(), web(), gitee()]);
    for (final r in results) {
      if (r.info != null) return r;
    }
    final specific = results.firstWhere(
      (r) =>
          r.error != null &&
          r.error!.code != ServiceErrorCode.updateFetchFailedRetryLater &&
          r.error!.code != ServiceErrorCode.httpNetworkFailure,
      orElse: () => results.first,
    );
    return LatestInfoResult(
      error: ServiceError(
        ServiceErrorCode.updateLatestFetchFailed,
        cause: specific.error,
      ),
    );
  }

  /// 网页兜底取最新 release 信息：302 Location 取 tag，按命名规则拼资产地址，
  /// 再拉 update.json 补构建编号与校验值（旧 release 没有则保持空）。
  /// 非重定向/取不到 tag 返回 null；网络异常抛 PlatformException。
  static Future<UpdateInfo?> _infoViaWeb({bool viaProxy = false}) async {
    final res = await _nativeGet(
      _webLatestUrl,
      followRedirects: false,
      viaProxy: viaProxy,
    );
    final status = res['status'] as int? ?? 0;
    if (status != 302 && status != 301) return null;
    final tag = tagFromLocation(res['location'] as String? ?? '');
    if (tag.isEmpty) return null;
    final version = tag.startsWith('v') || tag.startsWith('V')
        ? tag.substring(1)
        : tag;
    final info = UpdateInfo(
      tag: tag,
      name: tag,
      notes: '',
      apkUrl:
          'https://github.com/Maomaokuxs/QingLing/releases/download/$tag/QingLing-$version-arm64.apk',
      apkSizeBytes: -1,
      sha256Url:
          'https://github.com/Maomaokuxs/QingLing/releases/download/$tag/QingLing-$version-arm64.apk.sha256',
      updateJsonUrl:
          'https://github.com/Maomaokuxs/QingLing/releases/download/$tag/update.json',
      mirrorApkUrl: giteeApkUrl(tag, version),
      mirrorSha256Url: '${giteeApkUrl(tag, version)}.sha256',
    );
    return _enrich(info, viaProxy: viaProxy);
  }

  /// HTTP 失败分类：区分限流、服务器错误与网络不通，只回错误码。
  static ServiceError classifyHttpFailure({
    int? status,
    String? exceptionMessage,
  }) {
    if (status != null) {
      if (status == 403 || status == 429) {
        return const ServiceError(ServiceErrorCode.httpRateLimited);
      }
      if (status == 404) {
        return const ServiceError(ServiceErrorCode.httpNotFound);
      }
      return ServiceError(
        ServiceErrorCode.updateServerStatus,
        statusCode: status,
      );
    }
    final m = exceptionMessage ?? '';
    if (m.contains('UnknownHost') || m.contains('Unable to resolve')) {
      return const ServiceError(ServiceErrorCode.httpDnsFailure);
    }
    if (m.contains('Timeout') || m.contains('timed out')) {
      return const ServiceError(ServiceErrorCode.httpTimeout);
    }
    if (m.contains('ConnectException') ||
        m.contains('Failed to connect') ||
        m.contains('unexpected end of stream')) {
      return const ServiceError(ServiceErrorCode.httpConnectFailure);
    }
    if (m.contains('SSL') || m.contains('Certificate')) {
      return const ServiceError(ServiceErrorCode.httpTlsFailure);
    }
    return const ServiceError(ServiceErrorCode.httpNetworkFailure);
  }

  /// 取期望校验值：优先 update.json 已带，其次拉 .sha256 文件。
  /// 区分三种结果：拿到值 / 无校验文件（旧 release，拒绝自动安装）/
  /// 获取失败（网络问题，可重试）。下载前先取，免得下完才发现不能装。
  static Future<Sha256FetchResult> fetchExpectedSha256(UpdateInfo info) async {
    if (info.expectedSha256.isNotEmpty) {
      return Sha256FetchResult(value: info.expectedSha256);
    }
    if (info.sha256Url.isEmpty && info.mirrorSha256Url.isEmpty) {
      return const Sha256FetchResult.missing();
    }
    final urls = githubFirst([
      info.sha256Url,
      info.mirrorSha256Url,
    ].where((u) => u.isNotEmpty).toList());
    Future<Sha256FetchResult> round(bool viaProxy) async {
      final results = await Future.wait([
        for (final url in urls) _fetchSha256From(url, viaProxy: viaProxy),
      ]);
      for (final r in results) {
        if (r.value != null) return r;
      }
      for (final r in results) {
        if (!r.missing) return r;
      }
      return const Sha256FetchResult.missing();
    }

    final direct = await round(false);
    if (direct.value != null || direct.missing) return direct;
    if (await probeProxy()) return round(true);
    return direct;
  }

  static Future<Sha256FetchResult> _fetchSha256From(
    String url, {
    bool viaProxy = false,
  }) async {
    try {
      final res = await _nativeGet(url, viaProxy: viaProxy);
      final status = res['status'] as int? ?? 0;
      if (status == 404) return const Sha256FetchResult.missing();
      if (status != 200) {
        return Sha256FetchResult(error: classifyHttpFailure(status: status));
      }
      final value = parseSha256File(res['body'] as String? ?? '');
      if (value == null) return const Sha256FetchResult.missing();
      return Sha256FetchResult(value: value);
    } on PlatformException catch (e) {
      AppLog.warn('update sha256 $url viaProxy=$viaProxy', e);
      return Sha256FetchResult(
        error: classifyHttpFailure(exceptionMessage: e.message),
      );
    }
  }

  /// 解析 .sha256 文件：取首个 64 位十六进制串，小写返回；无则 null。
  static String? parseSha256File(String content) {
    final m = RegExp(r'[0-9a-fA-F]{64}').firstMatch(content);
    return m?.group(0)?.toLowerCase();
  }

  /// 校验下载文件 SHA-256 是否与期望一致。
  static Future<bool> verifyApkSha256(String path, String expected) async {
    if (expected.isEmpty) return false;
    final digest = await sha256.bind(File(path).openRead()).first;
    return digest.toString() == expected.toLowerCase();
  }

  /// 网页兜底：github.com/releases/latest 会 302 到最新 release 的 tag 页，
  /// 从 Location 里取 tag；下载地址按发布命名规则拼。
  /// 仅在 API 路径因网络失败时调用。
  static const _webLatestUrl =
      'https://github.com/Maomaokuxs/QingLing/releases/latest';

  static Future<UpdateCheckResult> _checkViaWeb(
    String current, {
    bool viaProxy = false,
  }) async {
    UpdateInfo? info;
    try {
      info = await _infoViaWeb(viaProxy: viaProxy);
    } on PlatformException catch (e) {
      AppLog.warn('update web route viaProxy=$viaProxy', e);
      return UpdateCheckResult(
        UpdateStatus.error,
        error: classifyHttpFailure(exceptionMessage: e.message),
      );
    }
    if (info == null) {
      AppLog.warn('update web route no tag viaProxy=$viaProxy');
      return const UpdateCheckResult(
        UpdateStatus.error,
        error: ServiceError(ServiceErrorCode.updateFetchFailedRetryLater),
      );
    }
    final decision = decideUpdate(
      releaseVersion: info.version,
      currentVersion: current,
      releaseBuild: info.buildId,
      currentBuild: AppVersion.buildId,
    );
    if (decision != UpdateDecision.upToDate) {
      return UpdateCheckResult(
        UpdateStatus.available,
        info: info.copyWith(isHotfix: decision == UpdateDecision.hotfix),
      );
    }
    return UpdateCheckResult(UpdateStatus.upToDate, info: info);
  }

  /// 从重定向 Location 取 tag，如
  /// https://github.com/Maomaokuxs/QingLing/releases/tag/v0.2.1 → v0.2.1。
  /// 相对地址也行。取不到返回 ''。
  static String tagFromLocation(String location) {
    if (location.isEmpty) return '';
    final uri = Uri.tryParse(location);
    if (uri == null || uri.pathSegments.isEmpty) return '';
    return uri.pathSegments.last;
  }

  /// 更新判定：新版本 / 同版本热修复 / 已是最新。
  static UpdateDecision decideUpdate({
    required String releaseVersion,
    required String currentVersion,
    String releaseBuild = '',
    String currentBuild = '',
  }) {
    if (isNewerVersion(releaseVersion, currentVersion)) {
      return UpdateDecision.newVersion;
    }
    final same =
        _parseSemver(releaseVersion) != null &&
        _parseSemver(currentVersion) != null &&
        _parseSemver(releaseVersion).toString() ==
            _parseSemver(currentVersion).toString();
    if (same &&
        releaseBuild.isNotEmpty &&
        currentBuild.isNotEmpty &&
        currentBuild != 'dev' &&
        releaseBuild != currentBuild) {
      return UpdateDecision.hotfix;
    }
    return UpdateDecision.upToDate;
  }

  /// release 版本是否比当前新。只比 X.Y.Z，不比 build 号。
  /// 任一解析失败返回 false（不报假更新）。
  static bool isNewerVersion(String release, String current) {
    final r = _parseSemver(release);
    final c = _parseSemver(current);
    if (r == null || c == null) return false;
    for (var i = 0; i < 3; i++) {
      if (r[i] != c[i]) return r[i] > c[i];
    }
    return false;
  }

  /// 解析 X.Y.Z（缺段补 0；带 build 号如 0.2.1+2026 只取 + 前面；
  /// tag 前缀 v 如 v0.2.2 先去掉）。解析失败返回 null。
  static List<int>? _parseSemver(String v) {
    var core = v.split('+').first.trim();
    if (core.startsWith('v') || core.startsWith('V')) {
      core = core.substring(1);
    }
    final parts = core.split('.');
    if (parts.isEmpty || parts.length > 3) return null;
    final nums = <int>[];
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null) return null;
      nums.add(n);
    }
    while (nums.length < 3) {
      nums.add(0);
    }
    return nums;
  }

  /// 下载 APK 到缓存目录，返回文件路径。
  /// 走原生 HttpURLConnection（与检查更新同理，Dart HttpClient 解析不到）。
  /// [onProgress] 回调（已收字节，总字节；总字节未知时为 -1）。
  /// 取消用 [cancelDownload]，不再传 HttpClient。

  static Future<String> downloadApk(
    String url,
    void Function(int received, int total) onProgress, {
    bool viaProxy = false,
  }) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/qingling-update.apk');
    UpdateChannel.channel.setMethodCallHandler((call) async {
      if (call.method == 'downloadProgress') {
        final args = call.arguments as Map<dynamic, dynamic>;
        final received = (args['received'] as num?)?.toInt() ?? 0;
        final total = (args['total'] as num?)?.toInt() ?? -1;
        onProgress(received, total);
      }
    });
    try {
      final path = await UpdateChannel.channel
          .invokeMethod<String>('downloadFile', {
            'url': url,
            'destPath': file.path,
            if (viaProxy) 'proxyHost': proxyHost,
            if (viaProxy) 'proxyPort': proxyPort,
          });
      if (path == null || path.isEmpty) {
        throw const ServiceError(ServiceErrorCode.downloadEmptyResult);
      }
      return path;
    } finally {
      UpdateChannel.channel.setMethodCallHandler(null);
    }
  }

  /// 更新源顺序统一：GitHub 在前，Gitee 镜像兜底。
  static List<String> githubFirst(List<String> urls) {
    final all = urls.toSet().toList();
    all.sort((a, b) {
      final ag = a.contains('gitee.com') ? 1 : 0;
      final bg = b.contains('gitee.com') ? 1 : 0;
      return ag.compareTo(bg);
    });
    return all;
  }

  /// APK 下载顺序：GitHub 在前，失败切 Gitee 镜像，去重。
  static List<String> downloadUrlOrder(UpdateInfo info) {
    return githubFirst(
      [info.apkUrl, info.mirrorApkUrl].where((u) => u.isNotEmpty).toList(),
    );
  }

  /// 下载异常分类（取消单独处理，不走这里），只回错误码。
  /// 下载结果为空与无法分类的异常同归检查网络提示（与原展示一致）。
  static ServiceError describeDownloadError(Object? e) {
    if (e is PlatformException) {
      final m = e.message ?? '';
      final http = RegExp(r'HTTP (\d+)').firstMatch(m);
      if (http != null) {
        return classifyHttpFailure(status: int.parse(http.group(1)!));
      }
      return classifyHttpFailure(exceptionMessage: m);
    }
    return const ServiceError(ServiceErrorCode.downloadCheckNetwork);
  }

  /// 取消正在进行的原生下载。
  static Future<void> cancelDownload() async {
    try {
      await UpdateChannel.channel.invokeMethod<bool>('cancelDownload');
    } catch (e) {
      AppLog.warn('update_service ignored error', e);
    }
  }

  /// 调原生安装器安装指定 APK。返回是否成功调起安装界面。
  /// 首次安装需用户在系统提示里允许「安装未知应用」。
  static Future<bool> installApk(String path) async {
    try {
      final ok = await UpdateChannel.channel.invokeMethod<bool>('installApk', {
        'path': path,
      });
      return ok ?? false;
    } catch (e) {
      AppLog.warn('update_service error', e);
      return false;
    }
  }
}

/// latestInfo 结果：info 与 error 二选一。
class LatestInfoResult {
  final UpdateInfo? info;
  final ServiceError? error;
  const LatestInfoResult({this.info, this.error});
}

/// fetchExpectedSha256 结果：value / missing / error 三选一。
class Sha256FetchResult {
  final String? value;
  final bool missing;
  final ServiceError? error;
  const Sha256FetchResult({this.value, this.error}) : missing = false;
  const Sha256FetchResult.missing()
    : value = null,
      missing = true,
      error = null;
}

enum UpdateDecision { newVersion, hotfix, upToDate }
