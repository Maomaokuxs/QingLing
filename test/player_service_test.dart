import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:song_dedup/services/player_service.dart';

void main() {
  group('PlayMode', () {
    test('点按循环：顺序→随机→单曲循环→顺序', () {
      expect(PlayMode.sequential.next, PlayMode.shuffle);
      expect(PlayMode.shuffle.next, PlayMode.repeatOne);
      expect(PlayMode.repeatOne.next, PlayMode.sequential);
    });

    test('队列末尾完成：顺序/随机停住不整队循环，单曲循环才循环', () {
      expect(PlayerService.loopModeFor(PlayMode.sequential), LoopMode.off);
      expect(PlayerService.loopModeFor(PlayMode.shuffle), LoopMode.off);
      expect(PlayerService.loopModeFor(PlayMode.repeatOne), LoopMode.one);
    });

    test('标签齐全', () {
      expect(PlayMode.sequential.label, '顺序播放');
      expect(PlayMode.shuffle.label, '随机播放');
      expect(PlayMode.repeatOne.label, '单曲循环');
    });
  });
}
