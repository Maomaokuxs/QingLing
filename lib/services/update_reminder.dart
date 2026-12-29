import 'package:shared_preferences/shared_preferences.dart';

import 'update_service.dart';

/// 自动更新提醒节流（RuleSearch 式）：
/// 只有真有新版本才自动弹；同版本热修复（构建号不同）不自动弹，
/// 避免测试包/重装后每次启动都弹「此版本已修复」。
/// 同一远程版本每天最多自动弹一次；累计点「稍后」或关闭 3 次后，
/// 该版本不再自动弹；远程换新版本后重新计数。
/// 手动检查更新不走这里，永远照常弹（含同版本热修复）。
///
/// 这是本机提醒记录、不是用户设置，单独落盘，不纳入标准备份。
class UpdateReminder {
  static const _identityKey = 'update_reminder_identity';
  static const _lastShownDateKey = 'update_reminder_last_shown_date';
  static const _laterCountKey = 'update_reminder_later_count';

  /// 累计稍后封顶次数。
  static const maxLaterCount = 3;

  /// 提醒身份：远程版本号 + 构建编号，同版本热修复换构建也算新提醒。
  static String identityOf(UpdateInfo info) =>
      '${info.version}|${info.buildId}';

  /// 本地日期键 yyyy-MM-dd（按用户本地日界，不用 UTC）。
  static String dateKey(DateTime now) {
    final local = now.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)}';
  }

  /// 纯判定：给定已存状态与当前远程身份/日期，今天是否允许自动弹。
  static bool shouldShow({
    required String storedIdentity,
    required String storedLastShownDate,
    required int storedLaterCount,
    required String identity,
    required String today,
  }) {
    if (storedIdentity != identity) return true;
    if (storedLaterCount >= maxLaterCount) return false;
    return storedLastShownDate != today;
  }

  /// 当前远程更新今天是否允许自动弹。同版本热修复永不自动弹。
  static Future<bool> shouldShowAutomatic(
    UpdateInfo info, {
    DateTime? now,
  }) async {
    if (info.isHotfix) return false;
    final prefs = await SharedPreferences.getInstance();
    return shouldShow(
      storedIdentity: prefs.getString(_identityKey) ?? '',
      storedLastShownDate: prefs.getString(_lastShownDateKey) ?? '',
      storedLaterCount: prefs.getInt(_laterCountKey) ?? 0,
      identity: identityOf(info),
      today: dateKey(now ?? DateTime.now()),
    );
  }

  /// 自动弹窗真正显示时记账：记下身份与日期；换了远程版本/构建则稍后计数清零。
  static Future<void> markAutomaticShown(
    UpdateInfo info, {
    DateTime? now,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final identity = identityOf(info);
    if (prefs.getString(_identityKey) != identity) {
      await prefs.setInt(_laterCountKey, 0);
    }
    await prefs.setString(_identityKey, identity);
    await prefs.setString(_lastShownDateKey, dateKey(now ?? DateTime.now()));
  }

  /// 自动弹窗点「稍后」或关闭（点弹窗外/返回）时累计一次，封顶 3 次。
  static Future<void> recordAutomaticLater(UpdateInfo info) async {
    final prefs = await SharedPreferences.getInstance();
    final identity = identityOf(info);
    final count = prefs.getString(_identityKey) == identity
        ? (prefs.getInt(_laterCountKey) ?? 0)
        : 0;
    await prefs.setString(_identityKey, identity);
    await prefs.setInt(
      _laterCountKey,
      count >= maxLaterCount ? maxLaterCount : count + 1,
    );
  }
}
