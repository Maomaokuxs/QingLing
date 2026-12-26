import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/settings_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('空落盘：16 项全部回到默认值', () async {
    await SettingsService.load();
    expect(SettingsService.themeModeNotifier.value, ThemeMode.system);
    expect(SettingsService.fingerprintEnabledNotifier.value, isTrue);
    expect(SettingsService.crossLingualEnabledNotifier.value, isFalse);
    expect(SettingsService.scanAllDirsNotifier.value, isTrue);
    expect(SettingsService.scanDirsNotifier.value, isEmpty);
    expect(SettingsService.includeShortSongsNotifier.value, isFalse);
    expect(SettingsService.spectralEnabledNotifier.value, isFalse);
    expect(SettingsService.keepBestNotifier.value, 1);
    expect(SettingsService.keepRuleNotifier.value, 'quality');
    expect(SettingsService.keepDirNotifier.value, '');
    expect(SettingsService.autoScanNotifier.value, isFalse);
    expect(SettingsService.autoScanDaysNotifier.value, 7);
    expect(SettingsService.trashRetentionDaysNotifier.value, 30);
    expect(SettingsService.updateCheckOnStartupNotifier.value, isTrue);
    expect(SettingsService.accentColorNotifier.value, const Color(0xFF1687FF));
    expect(SettingsService.fontFamilyNotifier.value, 'MiSans');
  });

  test('落盘值读回：主题/保留规则/天数等', () async {
    SharedPreferences.setMockInitialValues({
      'theme_mode': 'dark',
      'keep_best': 3,
      'keep_rule': 'dir',
      'keep_dir': '/music',
      'auto_scan': true,
      'auto_scan_days': 14,
      'trash_retention_days': 0,
      'scan_all_dirs': false,
      'scan_dirs': ['/music', '/dl'],
      'accent_color': '#12A150',
      'font_family': 'system',
    });
    await SettingsService.load();
    expect(SettingsService.themeModeNotifier.value, ThemeMode.dark);
    expect(SettingsService.keepBestNotifier.value, 3);
    expect(SettingsService.keepRuleNotifier.value, 'dir');
    expect(SettingsService.keepDirNotifier.value, '/music');
    expect(SettingsService.autoScanNotifier.value, isTrue);
    expect(SettingsService.autoScanDaysNotifier.value, 14);
    expect(SettingsService.trashRetentionDaysNotifier.value, 0);
    expect(SettingsService.scanAllDirsNotifier.value, isFalse);
    expect(SettingsService.scanDirsNotifier.value, ['/music', '/dl']);
    expect(SettingsService.accentColorNotifier.value, const Color(0xFF12A150));
    expect(SettingsService.fontFamilyNotifier.value, 'system');
  });

  test('非法落盘值回退默认', () async {
    SharedPreferences.setMockInitialValues({
      'theme_mode': 'sepia',
      'keep_best': 9,
      'keep_rule': 'newest',
      'auto_scan_days': 3,
      'trash_retention_days': -5,
      'accent_color': 'not-a-color',
      'font_family': 'serif',
    });
    await SettingsService.load();
    expect(SettingsService.themeModeNotifier.value, ThemeMode.system);
    expect(SettingsService.keepBestNotifier.value, 1);
    expect(SettingsService.keepRuleNotifier.value, 'quality');
    expect(SettingsService.autoScanDaysNotifier.value, 7);
    expect(SettingsService.trashRetentionDaysNotifier.value, 30);
    expect(SettingsService.accentColorNotifier.value, const Color(0xFF1687FF));
    expect(SettingsService.fontFamilyNotifier.value, 'MiSans');
  });

  test('老版本扫描范围迁移：scan_scope_mode=include', () async {
    SharedPreferences.setMockInitialValues({
      'scan_scope_mode': 'include',
      'scan_scope_dirs': ['/music'],
    });
    await SettingsService.load();
    expect(SettingsService.scanAllDirsNotifier.value, isFalse);
    expect(SettingsService.scanDirsNotifier.value, ['/music']);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('scan_scope_mode'), isFalse);
    expect(prefs.containsKey('scan_scope_dirs'), isFalse);
  });

  test('老版本扫描范围迁移：只有 scan_dirs', () async {
    SharedPreferences.setMockInitialValues({
      'scan_dirs': ['/dl'],
      'excluded_dirs': ['/dl/tmp'],
    });
    await SettingsService.load();
    expect(SettingsService.scanAllDirsNotifier.value, isFalse);
    expect(SettingsService.scanDirsNotifier.value, ['/dl']);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('excluded_dirs'), isFalse);
  });

  test('改动自动落盘', () async {
    await SettingsService.load();
    SettingsService.keepBestNotifier.value = 2;
    SettingsService.themeModeNotifier.value = ThemeMode.light;
    SettingsService.accentColorNotifier.value = const Color(0xFFE84393);
    SettingsService.fontFamilyNotifier.value = 'system';
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('keep_best'), 2);
    expect(prefs.getString('theme_mode'), 'light');
    expect(prefs.getString('accent_color'), '#E84393');
    expect(prefs.getString('font_family'), 'system');
  });

  test('备份导出 16 键全写出、缺失补默认', () async {
    SharedPreferences.setMockInitialValues({'keep_best': 2});
    final settings = await SettingsService.exportSettings();
    expect(settings.length, 16);
    expect(settings['keep_best'], 2);
    expect(settings['fingerprint_enabled'], isTrue);
    expect(settings['scan_dirs'], isEmpty);
    expect(settings['accent_color'], '#1687FF');
    expect(settings['font_family'], 'MiSans');
  });

  test('备份导入全覆盖：缺失键写回默认，reload 生效', () async {
    SharedPreferences.setMockInitialValues({
      'fingerprint_enabled': false,
      'keep_best': 3,
    });
    final applied = await SettingsService.applySettings({
      'keep_best': 2,
      'theme_mode': 'dark',
    });
    expect(applied, 16);
    await SettingsService.reload();
    expect(SettingsService.keepBestNotifier.value, 2);
    expect(SettingsService.themeModeNotifier.value, ThemeMode.dark);
    // 备份里没写的键恢复默认，而不是保留旧值
    expect(SettingsService.fingerprintEnabledNotifier.value, isTrue);
  });

  test('备份校验：类型不对拒绝、缺失放行', () {
    expect(SettingsService.validateSettings({}), isTrue);
    expect(
      SettingsService.validateSettings({
        'keep_best': 2,
        'scan_dirs': ['/a'],
      }),
      isTrue,
    );
    expect(SettingsService.validateSettings({'keep_best': 'two'}), isFalse);
    expect(SettingsService.validateSettings({'auto_scan': 1}), isFalse);
    expect(
      SettingsService.validateSettings({
        'scan_dirs': [1],
      }),
      isFalse,
    );
    expect(SettingsService.validateSettings({'theme_mode': true}), isFalse);
  });
}
