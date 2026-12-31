import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/settings_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('M22 类型损坏逐键回退默认，不拖垮其余键', () async {
    SharedPreferences.setMockInitialValues({
      'fingerprint_enabled': 'yes', // 应 bool
      'keep_best': 'three', // 应 int
      'theme_mode': 42, // 应 String
      'scan_all_dirs': false,
      'scan_dirs': [1, 2], // 应 String 列表
      'auto_scan': true, // 正常键照常读
      'keep_rule': 'dir',
    });
    await SettingsService.load(); // 不抛错
    expect(SettingsService.fingerprintEnabledNotifier.value, isTrue);
    expect(SettingsService.keepBestNotifier.value, 1);
    expect(SettingsService.themeModeNotifier.value, ThemeMode.system);
    expect(SettingsService.scanDirsNotifier.value, isEmpty);
    expect(SettingsService.autoScanNotifier.value, isTrue);
    expect(SettingsService.keepRuleNotifier.value, 'dir');
  });

  test('M22 导出遇类型损坏补默认值', () async {
    SharedPreferences.setMockInitialValues({
      'spectral_enabled': 'on',
      'trash_retention_days': '30',
      'accent_color': 123,
    });
    final exported = await SettingsService.exportSettings();
    expect(exported['spectral_enabled'], isFalse);
    expect(exported['trash_retention_days'], 30);
    expect(exported['accent_color'], '#1687FF');
  });

  test('M22 备份校验拒绝范围外/枚举外值', () {
    expect(SettingsService.validateSettings({'keep_best': 999}), isFalse);
    expect(SettingsService.validateSettings({'auto_scan_days': 5}), isFalse);
    expect(
      SettingsService.validateSettings({'trash_retention_days': -1}),
      isFalse,
    );
    expect(SettingsService.validateSettings({'theme_mode': 'sepia'}), isFalse);
    expect(SettingsService.validateSettings({'keep_best': 2}), isTrue);
  });
}
