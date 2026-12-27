import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/ui/qingling_ui.dart';
import 'package:song_dedup/widgets/group_card.dart';

SongFile _song(String name, String path, int size) => SongFile(
  id: path.hashCode,
  path: path,
  displayName: name,
  title: name,
  artist: '林小满',
  album: '微光集',
  durationMs: 53000,
  sizeBytes: size,
  extension: 'mp3',
  realBitrateKbps: 320,
);

Widget _wrap(Widget child) => MaterialApp(
  home: Builder(
    builder: (context) => prism.Theme(
      data: prism.ThemeData(
        colorScheme: prism.ColorScheme.fromSeed(
          seedColor: QTokens.accent,
          brightness: Brightness.light,
          style: prism.ColorStyle.tinted,
        ),
      ),
      child: prism.ViewScope(
        size: const Size(390, 800),
        isMobile: true,
        child: prism.MeasureScope(
          measure: prism.Measure.of(context, 1),
          child: Scaffold(body: SingleChildScrollView(child: child)),
        ),
      ),
    ),
  ),
);

GroupCard _card(DuplicateGroup g, Set<String> sel) => GroupCard(
  group: g,
  selectedPaths: sel,
  onToggle: (_, _) {},
  onSelectWorst: () {},
  onInvert: () {},
  onIgnore: () {},
  onShowDetails: (_) {},
  playingPath: null,
  playProgress: ValueNotifier(0),
  onPreview: (_) {},
  onCompare: () {},
  freeBytes: 1234567,
);

void main() {
  testWidgets('V1 确定组蓝圈蓝徽章，需确认组黄圈黄徽章，无可释放与说明句', (tester) async {
    final certain = DuplicateGroup(
      key: 'a',
      displayTitle: '夜色练习曲',
      reason: '文件内容一致',
      songs: [
        _song('夜色练习曲', '/m/a.flac', 18000000),
        _song('夜色练习曲', '/d/a.flac', 18000000),
      ],
    );
    final fuzzy = DuplicateGroup(
      key: 'b',
      displayTitle: '樱花站台',
      reason: '标题相似+时长相近',
      noAutoSelect: true,
      songs: [
        _song('樱花站台 Part 1', '/m/p1.mp3', 7800000),
        _song('樱花站台 Part 2', '/m/p2.mp3', 7600000),
      ],
    );
    await tester.pumpWidget(
      _wrap(
        Column(
          children: [
            _card(certain, {'/d/a.flac'}),
            _card(fuzzy, const {}),
          ],
        ),
      ),
    );
    await tester.pump();

    final checks = tester
        .widgetList<QCheckbox>(find.byType(QCheckbox))
        .toList();
    expect(checks.length, 4);
    expect(checks[0].color, QTokens.accent);
    expect(checks[1].color, QTokens.accent);
    expect(checks[2].color, const Color(0xFFE8A812));
    expect(checks[3].color, const Color(0xFFE8A812));
    // 模糊组未自动勾
    expect(checks[2].checked, isFalse);
    expect(checks[3].checked, isFalse);

    final badges = tester.widgetList<QBadge>(find.byType(QBadge)).toList();
    final fuzzyBadge = badges.firstWhere((b) => b.text == '标题相似+时长相近');
    expect(fuzzyBadge.bg, const Color(0xFFFFF1D6));
    expect(fuzzyBadge.fg, const Color(0xFFA96A00));
    final certainBadge = badges.firstWhere((b) => b.text == '文件内容一致');
    expect(certainBadge.bg, isNull);

    // 每组不显示可释放、无组别说明句
    expect(find.textContaining('可释放'), findsNothing);
    expect(find.textContaining('只是相像'), findsNothing);
    expect(find.text('建议保留'), findsWidgets);
    expect(find.text('已选删除'), findsOneWidget);
    // 组名/歌名两行可读，首数徽章在组头
    final title = tester.widget<Text>(find.text('夜色练习曲').first);
    expect(title.maxLines, 2);
    expect(find.text('2 首'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
}
