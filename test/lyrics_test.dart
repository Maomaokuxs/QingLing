import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/lyrics_service.dart';
import 'package:song_dedup/services/native_channels.dart';

SongFile _song(String path) => SongFile(
  id: 1,
  path: path,
  displayName: path.split('/').last,
  title: 't',
  artist: 'a',
  album: '',
  durationMs: 60000,
  sizeBytes: 12345,
  extension: 'flac',
);

void main() {
  test('LRC 时间戳解析与排序', () {
    final lines = LyricsService.parseLrc(
      '[ti:夜色练习曲]\n[00:20.50]第二行\n[00:10]第一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '第一行');
    expect(lines.last.time, const Duration(milliseconds: 20500));
  });

  test('一行多时间戳与 offset', () {
    final lines = LyricsService.parseLrc('[offset:500]\n[00:10][00:30]副歌\n');
    expect(lines.length, 2);
    expect(lines.first.time, const Duration(milliseconds: 9500));
    expect(lines.last.time, const Duration(milliseconds: 29500));
  });

  test('纯文本歌词保持原序无时间', () {
    final lines = LyricsService.parseLrc('第一行\n第二行\n');
    expect(lines.map((e) => e.text), ['第一行', '第二行']);
    expect(lines.first.time, isNull);
  });

  test('逐字时间戳一行只取首戳拼接', () {
    final lines = LyricsService.parseLrc(
      '[00:01.516]1376[00:01.753] - [00:02.001]ANU\n[00:05.000]下一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '1376 - ANU');
    expect(lines.first.time, const Duration(milliseconds: 1516));
  });

  test('逐字时间戳保留逐字信息', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]夜[00:01.500]色[00:02.000]慢[00:02.500]慢\n'
      '[00:04.000]下一行\n',
    );
    expect(lines.first.hasWords, isTrue);
    expect(lines.first.text, '夜色慢慢');
    expect(lines.first.words.map((w) => w.text), ['夜', '色', '慢', '慢']);
    expect(lines.first.words[1].time, const Duration(milliseconds: 1500));
    expect(lines.last.hasWords, isFalse);
  });

  test('增强型尖括号逐字时间戳', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]<00:01.000>夜<00:01.500>色<00:02.000>慢\n',
    );
    expect(lines.length, 1);
    expect(lines.first.text, '夜色慢');
    expect(lines.first.words.length, 3);
    expect(lines.first.words.last.time, const Duration(seconds: 2));
  });

  test('逐字进度按词插值', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]夜夜[00:02.000]色色\n[00:04.000]下一行\n',
    );
    final line = lines.first;
    expect(
      LyricsService.wordProgress(line, const Duration(milliseconds: 500)),
      0,
    );
    // 首词唱到一半：2 字里唱了 1 字，占整行 1/4。
    expect(
      LyricsService.wordProgress(line, const Duration(milliseconds: 1500)),
      closeTo(0.25, 0.001),
    );
    // 末词唱到一半（结束取下一行 4 秒）：3/4。
    expect(
      LyricsService.wordProgress(
        line,
        const Duration(seconds: 3),
        nextTime: const Duration(seconds: 4),
      ),
      closeTo(0.75, 0.001),
    );
    expect(
      LyricsService.wordProgress(
        line,
        const Duration(seconds: 9),
        nextTime: const Duration(seconds: 4),
      ),
      1,
    );
    // 无逐字行返回 0。
    expect(
      LyricsService.wordProgress(lines.last, const Duration(seconds: 9)),
      0,
    );
  });

  test('当前行下标', () {
    final lines = LyricsService.parseLrc('[00:10]a\n[00:20]b\n[00:30]c');
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 5)), -1);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 20)), 1);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 99)), 2);
  });

  test('歌词按歌缓存：同步命中与预取', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    var calls = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      calls++;
      return '[00:01.000]第一行\n[00:02.000]第二行\n';
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    final song = _song('/music/cache-test.flac');
    // 未加载过：同步缓存为空（UI 据此显示加载中而非暂无歌词）。
    expect(LyricsService.cached(song), isNull);
    final lines = await LyricsService.load(song);
    expect(lines.length, 2);
    // 加载后同步命中，切歌/切页首帧可直接用。
    expect(LyricsService.cached(song)!.length, 2);
    await LyricsService.load(song);
    LyricsService.prefetch(song);
    expect(calls, 1);
  });

  test('确认无歌词也缓存空列表', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    final song = _song('/music/no-lyrics.flac');
    expect(await LyricsService.load(song), isEmpty);
    // 空列表也是命中：与「还没加载」的 null 区分，不再闪加载/空状态。
    expect(LyricsService.cached(song), isEmpty);
  });

  test('在线歌空歌词不缓存，自动续播切到时可重试', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final song = SongFile(
      id: 0,
      path: SongFile.onlinePath('src-lyric-test', 'id1'),
      displayName: '在线曲',
      title: '在线曲',
      artist: '歌手',
      album: '',
      durationMs: 200000,
      sizeBytes: 0,
      extension: '',
      sourceId: 'src-lyric-test',
      onlineId: 'id1',
    );
    // 无对应音源插件时歌词为空；空结果不能缓存成
    // 「确认无歌词」，否则预取失败后切到这首永远无歌词。
    expect(await LyricsService.load(song), isEmpty);
    expect(LyricsService.cached(song), isNull);
  });

  test('同时间戳原文译文成组', () {
    final lines = LyricsService.parseLrc(
      '[00:10]原文\n[00:10]译文\n[00:10]注音\n[00:20]下一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '原文');
    expect(lines.first.subs, ['译文', '注音']);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 15)), 0);
  });

  test('同时间戳逐字行作原文译文进 subs', () {
    final lines = LyricsService.parseLrc(
      '[00:10]译文\n[00:10]夜[00:10.500]色\n[00:20]下一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '夜色');
    expect(lines.first.hasWords, isTrue);
    expect(lines.first.subs, ['译文']);
  });

  test('TTML 逐字与译文小字', () {
    final lines = LyricsService.parseLyrics(
      '<tt xmlns:ttm="http://www.w3.org/ns/ttml#metadata"><body><div>'
      '<p begin="00:01.000" end="00:03.000">'
      '<span begin="00:01.000" end="00:01.500">夜</span>'
      '<span begin="00:01.500" end="00:02.000">色</span>'
      '<span ttm:role="x-translation">night</span></p>'
      '<p begin="00:04.000" end="00:05.000">整行</p>'
      '</div></body></tt>',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '夜色');
    expect(lines.first.words.length, 2);
    expect(lines.first.words.last.end, const Duration(seconds: 2));
    expect(lines.first.subs, ['night']);
    expect(lines.last.hasWords, isFalse);
    expect(
      LyricsService.wordFractions(
        lines.first,
        const Duration(milliseconds: 1250),
      ),
      [0.5, 0.0],
    );
  });

  test('YRC 逐字时长', () {
    final lines = LyricsService.parseLyrics(
      '[1000,2000](1000,500,0)夜(1500,500,0)色\n[4000,1000]整行\n',
    );
    expect(lines.first.text, '夜色');
    expect(lines.first.words.first.end, const Duration(milliseconds: 1500));
    expect(lines.first.end, const Duration(seconds: 3));
    expect(
      LyricsService.wordProgress(
        lines.first,
        const Duration(milliseconds: 1250),
      ),
      closeTo(0.25, 0.001),
    );
  });

  test('KRC 与 QRC 明文逐字', () {
    final krc = LyricsService.parseLyrics(
      '[1000,2000]<0,500,0>夜<500,500,0>色\n',
    );
    expect(krc.first.words.last.time, const Duration(milliseconds: 1500));
    final qrc = LyricsService.parseLyrics('[1000,2000]夜(0,500)色(500,500)\n');
    expect(qrc.first.text, '夜色');
    expect(qrc.first.words.last.end, const Duration(seconds: 2));
  });

  test('ASS 卡拉OK逐字与译文轨', () {
    final lines = LyricsService.parseLyrics(
      '[Script Info]\n[Events]\n'
      'Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\k50}夜{\\k50}色\n'
      'Dialogue: 0,0:00:01.00,0:00:03.00,Translation,,0,0,0,,night\n',
    );
    expect(lines.length, 1);
    expect(lines.first.text, '夜色');
    expect(lines.first.words.length, 2);
    expect(lines.first.words.first.end, const Duration(milliseconds: 1500));
    expect(lines.first.subs, ['night']);
  });

  test('SRT 整行与译文小字', () {
    final lines = LyricsService.parseLyrics(
      '1\n00:00:01,000 --> 00:00:03,000\n原文\n译文\n\n'
      '2\n00:00:04,000 --> 00:00:05,000\n下一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.subs, ['译文']);
    expect(lines.first.hasWords, isFalse);
  });

  test('增强 LRC 行尾空戳作词尾与单字行', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]<00:01.000>夜<00:02.000>\n',
    );
    expect(lines.first.hasWords, isTrue);
    expect(lines.first.words.single.end, const Duration(seconds: 2));
    expect(
      LyricsService.wordProgress(
        lines.first,
        const Duration(milliseconds: 1500),
      ),
      closeTo(0.5, 0.001),
    );
  });
}
