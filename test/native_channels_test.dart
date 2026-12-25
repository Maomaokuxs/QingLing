import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/native_channels.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('原生通道集中定义', () {
    test('五条通道按职责命名且互不重复', () {
      final names = [
        ScanChannel.name,
        DeleteChannel.name,
        UpdateChannel.name,
        ShareChannel.name,
        SystemChannel.name,
      ];
      expect(names.toSet().length, 5);
      expect(ScanChannel.channel.name, ScanChannel.name);
      expect(DeleteChannel.channel.name, DeleteChannel.name);
      expect(UpdateChannel.channel.name, UpdateChannel.name);
      expect(ShareChannel.channel.name, ShareChannel.name);
      expect(SystemChannel.channel.name, SystemChannel.name);
    });

    test('各通道调用落到自己的处理端', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final seen = <String, String>{};
      for (final ch in [
        ScanChannel.channel,
        DeleteChannel.channel,
        UpdateChannel.channel,
        ShareChannel.channel,
        SystemChannel.channel,
      ]) {
        messenger.setMockMethodCallHandler(ch, (call) async {
          seen[ch.name] = call.method;
          return true;
        });
      }
      addTearDown(() {
        for (final ch in [
          ScanChannel.channel,
          DeleteChannel.channel,
          UpdateChannel.channel,
          ShareChannel.channel,
          SystemChannel.channel,
        ]) {
          messenger.setMockMethodCallHandler(ch, null);
        }
      });

      await ScanChannel.channel.invokeMethod('querySongs');
      await DeleteChannel.channel.invokeMethod('deleteSongs');
      await UpdateChannel.channel.invokeMethod('httpGet');
      await ShareChannel.channel.invokeMethod('shareText');
      await SystemChannel.channel.invokeMethod('openUrl');

      expect(seen, {
        ScanChannel.name: 'querySongs',
        DeleteChannel.name: 'deleteSongs',
        UpdateChannel.name: 'httpGet',
        ShareChannel.name: 'shareText',
        SystemChannel.name: 'openUrl',
      });
    });
  });
}
