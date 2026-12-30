import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';

/// 第 12 项脚本测试：六个设置开关逐项验证。
/// 指纹匹配 / 组内版本细分 / 短音频 / 假无损 / 自动扫描 / 启动查更新。
/// 每项：拨到非默认值 → 落盘读回 → 模拟退出重进（重载设置）仍保留。
/// 备份逐键覆盖由 backup_test.dart 覆盖（18 键全覆盖含此六项）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 开关名 → (notifier, prefs 键, 非默认值)
  final switches = <String, (dynamic, String, bool)>{
    '指纹匹配': (SettingsService.fingerprintEnabledNotifier, 'fingerprint_enabled', false),
    '组内版本细分': (SettingsService.crossLingualEnabledNotifier, 'crosslingual_enabled', false),
    '短音频': (SettingsService.includeShortSongsNotifier, 'include_short_songs', true),
    '假无损': (SettingsService.spectralEnabledNotifier, 'spectral_enabled', true),
    '自动扫描': (SettingsService.autoScanNotifier, 'auto_scan', true),
    '启动查更新': (SettingsService.updateCheckOnStartupNotifier, 'update_check_on_startup', false),
  };

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  for (final e in switches.entries) {
    test('${e.key}：拨动落盘、重载保留', () async {
      final (notifier, key, nonDefault) = e.value;
      await SettingsService.reload(); // 挂监听并回到默认值
      expect(notifier.value, isNot(nonDefault), reason: '起点应为默认值');

      notifier.value = nonDefault;
      // 监听是异步落盘，等一拍
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(key), nonDefault, reason: '写入后读回');

      // 模拟退出重进：先把内存值改回默认，再重载，应恢复拨动后的值
      notifier.value = !nonDefault;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await prefs.setBool(key, nonDefault); // 还原落盘值（上一行监听会改写）
      await SettingsService.reload();
      expect(notifier.value, nonDefault, reason: '重载后保留');
    });
  }

  test('短音频开关：10 秒样本关时不纳入、开时纳入，40 秒恒纳入', () {
    expect(AudioScanner.shouldIncludeDuration(10000, false), isFalse);
    expect(AudioScanner.shouldIncludeDuration(10000, true), isTrue);
    expect(AudioScanner.shouldIncludeDuration(40000, false), isTrue);
    expect(AudioScanner.shouldIncludeDuration(40000, true), isTrue);
    expect(AudioScanner.shouldIncludeDuration(0, true), isFalse);
    expect(AudioScanner.shouldIncludeDuration(29999, false), isFalse);
    expect(AudioScanner.shouldIncludeDuration(30000, false), isTrue);
  });

  test('假无损开关：未分析无徽章，分析判假后徽章与降级生效', () {
    final flac = SongFile(
      id: 0,
      path: '/Music/__TEST_QingLing__/__QLTEST__清聆假无损.flac',
      displayName: '__QLTEST__清聆假无损.flac',
      title: '清聆假无损',
      artist: '清聆测试',
      album: '',
      durationMs: 40000,
      sizeBytes: 5713620,
      extension: 'flac',
      realBitrateKbps: 1142,
    );
    // 开关关：SimilarityService 不填 spectral，徽章不出现
    expect(flac.spectral, isNull);
    expect(flac.isFakeLossless, isFalse);
    // 开关开：频谱分析填入 128k 来源结果（截止 16.5kHz）→ 判假
    flac.spectral = const SpectralResult(cutoffHz: 16500, sampleRate: 44100);
    expect(flac.isFakeLossless, isTrue);
    expect(flac.effectiveQualityScore, lessThan(flac.qualityScore));
  });
}
