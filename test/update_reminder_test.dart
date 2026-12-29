import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/update_reminder.dart';
import 'package:song_dedup/services/update_service.dart';

UpdateInfo _info(String version, String build, {bool isHotfix = false}) =>
    UpdateInfo(
      tag: 'v$version',
      name: '清聆 $version',
      notes: '',
      apkUrl: 'https://example.com/app.apk',
      apkSizeBytes: 1,
      buildId: build,
      isHotfix: isHotfix,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('UpdateReminder.shouldShow 纯判定', () {
    test('无记录 → 弹；同一天已弹 → 不弹；次日 → 再弹', () {
      expect(
        UpdateReminder.shouldShow(
          storedIdentity: '',
          storedLastShownDate: '',
          storedLaterCount: 0,
          identity: '0.3.1|abc',
          today: '2026-12-27',
        ),
        isTrue,
      );
      expect(
        UpdateReminder.shouldShow(
          storedIdentity: '0.3.1|abc',
          storedLastShownDate: '2026-12-27',
          storedLaterCount: 1,
          identity: '0.3.1|abc',
          today: '2026-12-27',
        ),
        isFalse,
      );
      expect(
        UpdateReminder.shouldShow(
          storedIdentity: '0.3.1|abc',
          storedLastShownDate: '2026-12-27',
          storedLaterCount: 1,
          identity: '0.3.1|abc',
          today: '2026-12-28',
        ),
        isTrue,
      );
    });

    test('稍后满 3 次 → 之后哪天都不自动弹', () {
      expect(
        UpdateReminder.shouldShow(
          storedIdentity: '0.3.1|abc',
          storedLastShownDate: '2026-12-27',
          storedLaterCount: 3,
          identity: '0.3.1|abc',
          today: '2027-01-15',
        ),
        isFalse,
      );
    });

    test('换新版本或同版本换构建 → 重新计数照常弹', () {
      for (final identity in ['0.3.2|abc', '0.3.1|def']) {
        expect(
          UpdateReminder.shouldShow(
            storedIdentity: '0.3.1|abc',
            storedLastShownDate: '2026-12-27',
            storedLaterCount: 3,
            identity: identity,
            today: '2026-12-27',
          ),
          isTrue,
        );
      }
    });
  });

  group('UpdateReminder 落盘记账', () {
    final day1 = DateTime(2026, 12, 27, 9);
    final day2 = DateTime(2026, 12, 28, 9);
    final day3 = DateTime(2026, 12, 29, 9);
    final day4 = DateTime(2026, 12, 30, 9);

    test('每天最多一次，稍后三次后封顶', () async {
      final info = _info('0.3.1', 'abc');
      expect(await UpdateReminder.shouldShowAutomatic(info, now: day1), isTrue);
      await UpdateReminder.markAutomaticShown(info, now: day1);
      // 同日冷启动再查：不弹
      expect(
        await UpdateReminder.shouldShowAutomatic(info, now: day1),
        isFalse,
      );
      await UpdateReminder.recordAutomaticLater(info);

      // 次日再弹，第二次稍后
      expect(await UpdateReminder.shouldShowAutomatic(info, now: day2), isTrue);
      await UpdateReminder.markAutomaticShown(info, now: day2);
      await UpdateReminder.recordAutomaticLater(info);

      // 第三天再弹，第三次稍后
      expect(await UpdateReminder.shouldShowAutomatic(info, now: day3), isTrue);
      await UpdateReminder.markAutomaticShown(info, now: day3);
      await UpdateReminder.recordAutomaticLater(info);

      // 满三次：第四天起不再自动弹
      expect(
        await UpdateReminder.shouldShowAutomatic(info, now: day4),
        isFalse,
      );
    });

    test('点下载不算稍后：次日仍弹、计数不涨', () async {
      final info = _info('0.3.1', 'abc');
      await UpdateReminder.markAutomaticShown(info, now: day1);
      // 不调用 recordAutomaticLater（点了下载更新）
      expect(await UpdateReminder.shouldShowAutomatic(info, now: day2), isTrue);
      await UpdateReminder.markAutomaticShown(info, now: day2);
      await UpdateReminder.recordAutomaticLater(info);
      await UpdateReminder.recordAutomaticLater(info);
      // 只累计了 2 次稍后，第三天仍可弹
      expect(await UpdateReminder.shouldShowAutomatic(info, now: day3), isTrue);
    });

    test('换版重置：旧版封顶不影响新版，新版稍后从零计', () async {
      final old = _info('0.3.1', 'abc');
      final next = _info('0.3.2', 'def');
      await UpdateReminder.markAutomaticShown(old, now: day1);
      for (var i = 0; i < 3; i++) {
        await UpdateReminder.recordAutomaticLater(old);
      }
      expect(await UpdateReminder.shouldShowAutomatic(old, now: day2), isFalse);
      // 新版本当天就弹
      expect(await UpdateReminder.shouldShowAutomatic(next, now: day1), isTrue);
      await UpdateReminder.markAutomaticShown(next, now: day1);
      await UpdateReminder.recordAutomaticLater(next);
      // 新版只稍后 1 次，次日仍弹
      expect(await UpdateReminder.shouldShowAutomatic(next, now: day2), isTrue);
    });

    test('同版本热修复不自动弹，真新版本才弹', () async {
      final hotfix = _info('0.3.1', 'xyz', isHotfix: true);
      expect(
        await UpdateReminder.shouldShowAutomatic(hotfix, now: day1),
        isFalse,
      );
      final next = _info('0.3.2', 'xyz');
      expect(await UpdateReminder.shouldShowAutomatic(next, now: day1), isTrue);
    });
  });
}
