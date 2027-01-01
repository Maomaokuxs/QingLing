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

  /// release 发布时间（API 路径才有），三路取最新时
  /// 同版本不同构建靠它分新旧；未知为 null。
  final DateTime? publishedAt;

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
    this.publishedAt,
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
      publishedAt: publishedAt,
    );
  }

  /// 从 GitHub latest release 的 JSON 解析。无 APK 资源返回 null。
  /// 资产精确配对：tag 须为 vX.Y.Z；APK 优先精确名
  /// `QingLing-<version>-arm64.apk`，多个 APK 且无精确名
  /// 视为歧义返回 null（不拿错架构包）；校验文件只认
  /// 与所选 APK 同名的 `<apk名>.sha256`，别人的校验文件
  /// 不配对；update.json 只认精确名。
  static UpdateInfo? fromReleaseJson(Map<String, dynamic> j) {
    final tag = j['tag_name'] as String? ?? '';
    if (!UpdateService.isValidTag(tag)) return null;
    final version = tag.substring(1);
    final assets = j['assets'];
    if (assets is! List) return null;
    final byName = <String, Map<String, dynamic>>{};
    final apks = <Map<String, dynamic>>[];
    for (final a in assets) {
      if (a is! Map) continue;
      final m = Map<String, dynamic>.from(a);
      final name = m['name'] as String? ?? '';
      if (name.isEmpty) continue;
      byName.putIfAbsent(name, () => m);
      if (name.toLowerCase().endsWith('.apk')) apks.add(m);
    }
    final expectedApkName = 'QingLing-$version-arm64.apk';
    final apk =
        byName[expectedApkName] ?? (apks.length == 1 ? apks.single : null);
    if (apk == null) return null;
    final apkName = apk['name'] as String? ?? '';
    final url = apk['browser_download_url'] as String? ?? '';
    if (url.isEmpty) return null;
    String assetUrl(String name) =>
        byName[name]?['browser_download_url'] as String? ?? '';
    return UpdateInfo(
      tag: tag,
      name: j['name'] as String? ?? '',
      notes: j['body'] as String? ?? '',
      apkUrl: url,
      apkSizeBytes: (apk['size'] as num?)?.toInt() ?? -1,
      sha256Url: assetUrl('$apkName.sha256'),
      updateJsonUrl: assetUrl('update.json'),
      mirrorApkUrl: UpdateService.giteeApkUrl(tag, version),
      mirrorSha256Url: '${UpdateService.giteeApkUrl(tag, version)}.sha256',
      publishedAt: DateTime.tryParse(j['published_at'] as String? ?? ''),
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
/// release 的 tag 约定为 `v<versionName>`，如 v0.2.1；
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

  /// 版本号格式：严格 X.Y.Z（发布脚本同口径）。
  static bool isValidVersion(String v) =>
      RegExp(r'^\d+\.\d+\.\d+$').hasMatch(v);

  /// tag 格式：严格 vX.Y.Z。
  static bool isValidTag(String tag) =>
      tag.startsWith('v') && isValidVersion(tag.substring(1));

  /// SHA-256 格式：64 位十六进制。
  static bool isValidSha256(String v) =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(v);

  /// 构建编号格式：git 短提交号（可带 -dirty）。
  static bool isValidBuildId(String v) =>
      RegExp(r'^[0-9a-fA-F]{7,40}(-dirty)?$').hasMatch(v);

  /// 校验 update.json 内容与期望版本/tag 是否一致且
  /// 格式合法：version 必须等于期望版本，tag 若有必须
  /// 等于期望 tag，sha/build 若有必须格式合法。任一
  /// 不符返回 false，调用方不采信这份元数据（镜像
  /// 同步滞后时旧 update.json 的校验值/构建号不许
  /// 套到新 release 上）。
  static bool isUpdateJsonConsistent(
    Map<String, dynamic> j, {
    required String version,
    required String tag,
  }) {
    if ((j['version'] as String? ?? '') != version) return false;
    final jTag = j['tag'];
    if (jTag != null && jTag != tag) return false;
    final sha = j['sha256'];
    if (sha != null && sha != '' && !isValidSha256('$sha')) return false;
    final build = j['build'];
    if (build != null && build != '' && !isValidBuildId('$build')) {
      return false;
    }
    return true;
  }

  /// 解析镜像 update.json：{version, build, sha256, apkSizeBytes}。
  /// 下载地址按命名规则拼 GitHub 与 Gitee 两条，互为镜像。
  /// version/tag/sha/build 格式任一不合法返回 null，
  /// 不拿坏元数据报更新。
  static UpdateInfo? fromUpdateJson(Map<String, dynamic> j) {
    final version = (j['version'] as String? ?? '').trim();
    if (!isValidVersion(version)) return null;
    final tag = 'v$version';
    if (!isUpdateJsonConsistent(j, version: version, tag: tag)) {
      return null;
    }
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

  /// 三路结果取最新（纯逻辑可测）：先比版本号，版本
  /// 相同再比判定（热修复 > 已是最新——一路已同步新
  /// 构建、另一路还停在当前构建时认新构建），再比
  /// 发布时间（同版本两个不同热修复构建分新旧），
  /// 最后按传入顺序（API > 网页 > Gitee）兜底。
  /// 不再先到先得：镜像同步有先后，旧的一路先返回
  /// 会把新热修复盖掉。
  static UpdateInfo? pickLatestInfo(
    List<UpdateInfo?> infos, {
    String currentVersion = '',
    String currentBuild = '',
  }) {
    UpdateInfo? best;
    for (final info in infos) {
      if (info == null) continue;
      if (best == null ||
          _isNewerInfo(info, best, currentVersion, currentBuild)) {
        best = info;
      }
    }
    return best;
  }

  static bool _isNewerInfo(
    UpdateInfo a,
    UpdateInfo b,
    String currentVersion,
    String currentBuild,
  ) {
    if (isNewerVersion(a.version, b.version)) return true;
    if (isNewerVersion(b.version, a.version)) return false;
    int rank(UpdateInfo i) => switch (decideUpdate(
      releaseVersion: i.version,
      currentVersion: currentVersion,
      releaseBuild: i.buildId,
      currentBuild: currentBuild,
    )) {
      UpdateDecision.newVersion => 2,
      UpdateDecision.hotfix => 1,
      UpdateDecision.upToDate => 0,
    };
    if (rank(a) != rank(b)) return rank(a) > rank(b);
    final pa = a.publishedAt;
    final pb = b.publishedAt;
    if (pa != null && pb != null && pa != pb) return pa.isAfter(pb);
    if (pa != null && pb == null) return true;
    return false;
  }

  /// 查最新 release：API / 网页 / Gitee 三路并行，三路
  /// 结果取最新（见 [pickLatestInfo]）；任一路失败且
  /// 本地代理活着时经代理再跑一轮补齐，仍取最新。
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
    if (!direct.hadError) return direct.result;
    if (await probeProxy()) {
      final proxied = await _checkRound(current, viaProxy: true);
      return _latestCheckResult(current, [direct.result, proxied.result]);
    }
    return direct.result;
  }

  /// 两轮检查结果取最新：有 info 的按 pickLatestInfo
  /// 选并重算判定；都没有 info 时保留非 error 结果，
  /// 全 error 保留先到的一轮。
  static UpdateCheckResult _latestCheckResult(
    String current,
    List<UpdateCheckResult> results,
  ) {
    final infos = [for (final r in results) r.info];
    final best = pickLatestInfo(
      infos,
      currentVersion: current,
      currentBuild: AppVersion.buildId,
    );
    if (best != null) {
      final decision = decideUpdate(
        releaseVersion: best.version,
        currentVersion: current,
        releaseBuild: best.buildId,
        currentBuild: AppVersion.buildId,
      );
      if (decision != UpdateDecision.upToDate) {
        return UpdateCheckResult(
          UpdateStatus.available,
          info: best.copyWith(isHotfix: decision == UpdateDecision.hotfix),
        );
      }
      return UpdateCheckResult(UpdateStatus.upToDate, info: best);
    }
    for (final r in results) {
      if (r.status != UpdateStatus.error) return r;
    }
    return results.first;
  }

  static Future<({UpdateCheckResult result, bool hadError})> _checkRound(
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
    final hadError = results.any((r) => r.status == UpdateStatus.error);
    // 三路取最新，不先到先得。
    final picked = _latestCheckResult(current, results);
    if (picked.info != null || picked.status != UpdateStatus.error) {
      return (result: picked, hadError: hadError);
    }
    // 全失败：保留分类最具体的一路（限流/超时/DNS 等），不笼统报失败。
    return (
      result: results.firstWhere(
        (r) =>
            r.error != null &&
            r.error!.code != ServiceErrorCode.updateFetchFailedRetryLater &&
            r.error!.code != ServiceErrorCode.httpNetworkFailure,
        orElse: () => results.first,
      ),
      hadError: true,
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
      if (j is! Map<String, dynamic>) return info;
      // version/tag/sha/build 任一对不上或格式不合法
      // 就不采信：旧版 update.json 的校验值套到新包上
      // 会误报校验失败，旧构建号会误报/漏报热修复。
      if (!isUpdateJsonConsistent(j, version: info.version, tag: info.tag)) {
        AppLog.warn(
          'update enrich inconsistent update.json version=${j['version']} '
          'want=${info.version}',
        );
        return info;
      }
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
    var current = '';
    try {
      current = await AppVersion.get();
    } catch (_) {}
    final direct = await _latestRound(viaProxy: false, current: current);
    if (!direct.hadError) return direct.result;
    if (await probeProxy()) {
      final proxied = await _latestRound(viaProxy: true, current: current);
      final best = pickLatestInfo(
        [direct.result.info, proxied.result.info],
        currentVersion: current,
        currentBuild: AppVersion.buildId,
      );
      if (best != null) return LatestInfoResult(info: best);
      return proxied.result.info != null ? proxied.result : direct.result;
    }
    return direct.result;
  }

  static Future<({LatestInfoResult result, bool hadError})> _latestRound({
    required bool viaProxy,
    String current = '',
  }) async {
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
    final hadError = results.any((r) => r.info == null);
    // 三路取最新，不先到先得。
    final best = pickLatestInfo(
      [for (final r in results) r.info],
      currentVersion: current,
      currentBuild: AppVersion.buildId,
    );
    if (best != null) {
      return (result: LatestInfoResult(info: best), hadError: hadError);
    }
    final specific = results.firstWhere(
      (r) =>
          r.error != null &&
          r.error!.code != ServiceErrorCode.updateFetchFailedRetryLater &&
          r.error!.code != ServiceErrorCode.httpNetworkFailure,
      orElse: () => results.first,
    );
    return (
      result: LatestInfoResult(
        error: ServiceError(
          ServiceErrorCode.updateLatestFetchFailed,
          cause: specific.error,
        ),
      ),
      hadError: true,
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
    if (!isValidTag(tag)) return null;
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

  /// 同源下载组合：APK 与它的校验文件必须来自同一源
  /// （GitHub 一组、Gitee 镜像一组），GitHub 在前。
  /// 镜像同步有先后时跨源混搭（GitHub 的包 + Gitee
  /// 的校验值）会误报校验失败，必须整组重试下一源。
  static List<UpdateDownloadCombo> downloadCombos(UpdateInfo info) {
    final combos = <UpdateDownloadCombo>[];
    void add(String apkUrl, String sha256Url) {
      if (apkUrl.isEmpty) return;
      if (combos.any((c) => c.apkUrl == apkUrl)) return;
      combos.add(UpdateDownloadCombo(apkUrl: apkUrl, sha256Url: sha256Url));
    }

    final ordered = githubFirst([info.apkUrl, info.mirrorApkUrl]);
    for (final apkUrl in ordered) {
      if (apkUrl == info.apkUrl) {
        add(apkUrl, info.sha256Url);
      } else if (apkUrl == info.mirrorApkUrl) {
        add(
          apkUrl,
          info.mirrorSha256Url.isEmpty
              ? '$apkUrl.sha256'
              : info.mirrorSha256Url,
        );
      }
    }
    return combos;
  }

  /// 取期望校验值（同源配对）：按组合顺序逐源拉该源
  /// 的 .sha256 文件，拿到哪源的校验值就配哪源的 APK
  /// 地址一起返回；update.json 已带的校验值只在所有
  /// 源的校验文件都拉不到时兜底（它可能来自另一源，
  /// 与先下载的包不是同一构建）。区分三种结果：拿到
  /// 值 / 无校验文件（旧 release，拒绝自动安装）/
  /// 获取失败（网络问题，可重试）。
  static Future<Sha256FetchResult> fetchExpectedSha256(UpdateInfo info) async {
    final combos = downloadCombos(info);
    if (combos.isEmpty) return const Sha256FetchResult.missing();
    Sha256FetchResult? firstError;
    var sawMissing = false;
    for (final viaProxy in [false, true]) {
      if (viaProxy && !await probeProxy()) break;
      for (final combo in combos) {
        if (combo.sha256Url.isEmpty) {
          sawMissing = true;
          continue;
        }
        final r = await _fetchSha256From(
          combo.sha256Url,
          viaProxy: viaProxy,
          expectedFileName: combo.apkFileName,
        );
        if (r.value != null) {
          return Sha256FetchResult(
            value: r.value,
            apkUrl: combo.apkUrl,
            sha256Url: combo.sha256Url,
          );
        }
        if (r.missing) {
          sawMissing = true;
        } else {
          firstError ??= r;
        }
      }
      // 直连已拿到明确结果（缺失）就不必再经代理重复。
      if (sawMissing && firstError == null) break;
    }
    if (isValidSha256(info.expectedSha256)) {
      return Sha256FetchResult(
        value: info.expectedSha256.toLowerCase(),
        apkUrl: combos.first.apkUrl,
        sha256Url: combos.first.sha256Url,
      );
    }
    if (firstError != null) return firstError;
    return const Sha256FetchResult.missing();
  }

  static Future<Sha256FetchResult> _fetchSha256From(
    String url, {
    bool viaProxy = false,
    String expectedFileName = '',
  }) async {
    try {
      final res = await _nativeGet(url, viaProxy: viaProxy);
      final status = res['status'] as int? ?? 0;
      if (status == 404) return const Sha256FetchResult.missing();
      if (status != 200) {
        return Sha256FetchResult(error: classifyHttpFailure(status: status));
      }
      final value = parseSha256File(
        res['body'] as String? ?? '',
        expectedFileName: expectedFileName,
      );
      if (value == null) return const Sha256FetchResult.missing();
      return Sha256FetchResult(value: value);
    } on PlatformException catch (e) {
      AppLog.warn('update sha256 $url viaProxy=$viaProxy', e);
      return Sha256FetchResult(
        error: classifyHttpFailure(exceptionMessage: e.message),
      );
    }
  }

  /// 解析 .sha256 文件：取首个 64 位十六进制串，小写
  /// 返回；无则 null。给了 [expectedFileName] 时文件里
  /// 若带文件名必须与之精确一致，不一致视为不是这个
  /// 包的校验文件返回 null（防配错资产）。
  static String? parseSha256File(
    String content, {
    String expectedFileName = '',
  }) {
    for (final line in content.split('\n')) {
      final m = RegExp(
        r'^\s*([0-9a-fA-F]{64})(?:\s+\*?(\S+))?\s*$',
      ).firstMatch(line.trim());
      if (m == null) continue;
      final name = m.group(2) ?? '';
      if (expectedFileName.isNotEmpty &&
          name.isNotEmpty &&
          name != expectedFileName) {
        return null;
      }
      return m.group(1)!.toLowerCase();
    }
    return null;
  }

  /// 校验下载文件 SHA-256 是否与期望一致。
  static Future<bool> verifyApkSha256(String path, String expected) async {
    if (!isValidSha256(expected)) return false;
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

  // ---- 下载取消会话 ----
  // 取消后不许继续切镜像/经代理重试：cancelDownload
  // 把当前会话标记取消，同一会话后续 downloadApk
  // （镜像重试、代理重试）直接抛 DownloadCancelled-
  // Exception，不再发请求。界面每次开始下载先调
  // beginDownloadSession 领新会话并把 token 传给
  // downloadApk/downloadAndVerify；不传 token 的旧
  // 调用走当前会话，取消标记 30 秒后自动失效，避免
  // 下一次手动下载被旧取消误伤。
  static int _downloadSessionSeq = 0;
  static int? _activeDownloadSession;
  static int? _cancelledDownloadSession;
  static DateTime? _cancelledAt;
  static const _cancelLatch = Duration(seconds: 30);

  /// 开始一轮新下载会话，返回 token；清掉旧取消标记。
  static int beginDownloadSession() {
    _cancelledDownloadSession = null;
    _cancelledAt = null;
    return _activeDownloadSession = ++_downloadSessionSeq;
  }

  static bool isDownloadCancelled(Object? e) => e is DownloadCancelledException;

  static int _resolveDownloadSession(int? session) {
    if (session != null) return session;
    final cancelledAt = _cancelledAt;
    if (_cancelledDownloadSession != null &&
        cancelledAt != null &&
        DateTime.now().difference(cancelledAt) > _cancelLatch) {
      _cancelledDownloadSession = null;
      _cancelledAt = null;
      _activeDownloadSession = null;
    }
    return _activeDownloadSession ??= ++_downloadSessionSeq;
  }

  static void _throwIfDownloadCancelled(int session) {
    final active = _activeDownloadSession;
    if (session == _cancelledDownloadSession ||
        (active != null && session < active)) {
      // 已取消，或已被新一轮下载会话取代的旧重试。
      throw const DownloadCancelledException();
    }
  }

  static Future<String> downloadApk(
    String url,
    void Function(int received, int total) onProgress, {
    bool viaProxy = false,
    int? session,
  }) async {
    final effectiveSession = _resolveDownloadSession(session);
    _throwIfDownloadCancelled(effectiveSession);
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/qingling-update.apk');
    UpdateChannel.channel.setMethodCallHandler((call) async {
      if (call.method == 'downloadProgress') {
        if (effectiveSession == _cancelledDownloadSession) return;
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
      // 取消与下载完成竞态：已取消就不把文件交出去。
      _throwIfDownloadCancelled(effectiveSession);
      if (path == null || path.isEmpty) {
        throw const ServiceError(ServiceErrorCode.downloadEmptyResult);
      }
      return path;
    } on DownloadCancelledException {
      rethrow;
    } catch (e) {
      // 原生层因取消抛的异常统一转取消异常，调用方
      // 据此停下，不再切镜像重试。
      if (effectiveSession == _cancelledDownloadSession) {
        throw const DownloadCancelledException();
      }
      rethrow;
    } finally {
      UpdateChannel.channel.setMethodCallHandler(null);
    }
  }

  /// 同源组合重试下载并校验：逐组（GitHub 组 → Gitee
  /// 组，直连一轮后经代理一轮）拉该组校验值、下该组
  /// APK、验该组校验值；下载失败/校验不通过整组换
  /// 下一组，不跨源混搭。取消立即停，不继续镜像。
  /// 成功返回 APK 路径；全组失败抛 [UpdateDownloadException]，
  /// 取消抛 [DownloadCancelledException]。
  static Future<String> downloadAndVerify(
    UpdateInfo info,
    void Function(int received, int total) onProgress, {
    int? session,
  }) async {
    final effectiveSession = _resolveDownloadSession(session);
    final combos = downloadCombos(info);
    if (combos.isEmpty) {
      throw const UpdateDownloadException(UpdateDownloadFailure.missingSha256);
    }
    Object? lastError;
    var sawMissingSha = false;
    var sawMismatch = false;
    for (final viaProxy in [false, true]) {
      if (viaProxy && !await probeProxy()) break;
      for (final combo in combos) {
        _throwIfDownloadCancelled(effectiveSession);
        // 该组校验值：优先该组 .sha256 文件；拉不到且
        // update.json 带校验值时才兜底用它验这一组。
        String? expected;
        if (combo.sha256Url.isNotEmpty) {
          final r = await _fetchSha256From(
            combo.sha256Url,
            viaProxy: viaProxy,
            expectedFileName: combo.apkFileName,
          );
          expected = r.value;
          if (r.missing) sawMissingSha = true;
          if (r.error != null) lastError = r.error;
        }
        expected ??= isValidSha256(info.expectedSha256)
            ? info.expectedSha256.toLowerCase()
            : null;
        if (expected == null) {
          sawMissingSha = true;
          continue;
        }
        _throwIfDownloadCancelled(effectiveSession);
        try {
          final path = await downloadApk(
            combo.apkUrl,
            onProgress,
            viaProxy: viaProxy,
            session: effectiveSession,
          );
          if (await verifyApkSha256(path, expected)) return path;
          sawMismatch = true;
          AppLog.warn(
            'update sha mismatch combo=${combo.apkUrl} viaProxy=$viaProxy',
          );
        } on DownloadCancelledException {
          rethrow;
        } catch (e) {
          lastError = e;
          AppLog.warn(
            'update download combo failed ${combo.apkUrl} viaProxy=$viaProxy',
            e,
          );
        }
      }
    }
    _throwIfDownloadCancelled(effectiveSession);
    if (sawMismatch) {
      throw UpdateDownloadException(
        UpdateDownloadFailure.sha256Mismatch,
        cause: lastError,
      );
    }
    if (sawMissingSha && lastError == null) {
      throw const UpdateDownloadException(UpdateDownloadFailure.missingSha256);
    }
    throw UpdateDownloadException(
      UpdateDownloadFailure.allSourcesFailed,
      cause: lastError,
    );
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

  /// 取消正在进行的原生下载，并标记当前会话已取消：
  /// 同一会话后续切镜像/经代理的重试直接抛取消异常，
  /// 不再继续下载。
  static Future<void> cancelDownload() async {
    _cancelledDownloadSession = _activeDownloadSession ?? ++_downloadSessionSeq;
    _activeDownloadSession = _cancelledDownloadSession;
    _cancelledAt = DateTime.now();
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
/// value 非空时 apkUrl/sha256Url 是与校验值同源的那组
/// 地址，下载必须用这组的 APK，不要跨源混搭。
class Sha256FetchResult {
  final String? value;
  final bool missing;
  final ServiceError? error;
  final String apkUrl;
  final String sha256Url;
  const Sha256FetchResult({
    this.value,
    this.error,
    this.apkUrl = '',
    this.sha256Url = '',
  }) : missing = false;
  const Sha256FetchResult.missing()
    : value = null,
      missing = true,
      error = null,
      apkUrl = '',
      sha256Url = '';
}

/// 同源下载组合：同一源的 APK 与校验文件地址。
class UpdateDownloadCombo {
  final String apkUrl;
  final String sha256Url;
  const UpdateDownloadCombo({required this.apkUrl, required this.sha256Url});

  /// APK 文件名（校验文件里带的文件名须与之精确一致）。
  String get apkFileName {
    final segments = Uri.tryParse(apkUrl)?.pathSegments ?? const [];
    return segments.isEmpty ? '' : segments.last;
  }
}

/// 用户取消下载。调用方据此停下，不切镜像、不重试。
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();
  @override
  String toString() => 'DownloadCancelledException';
}

enum UpdateDownloadFailure { missingSha256, sha256Mismatch, allSourcesFailed }

/// downloadAndVerify 全组失败：reason 区分无校验文件/
/// 校验不通过/各源下载失败，文案由界面层映射。
class UpdateDownloadException implements Exception {
  final UpdateDownloadFailure reason;
  final Object? cause;
  const UpdateDownloadException(this.reason, {this.cause});
  @override
  String toString() => 'UpdateDownloadException(${reason.name}, cause: $cause)';
}

enum UpdateDecision { newVersion, hotfix, upToDate }
