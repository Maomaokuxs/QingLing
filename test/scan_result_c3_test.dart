import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/home_screen.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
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

GroupCard _card(
  DuplicateGroup g,
  Set<String> sel, {
  Map<String, bool> hasCover = const {},
  Map<String, bool> hasLyrics = const {},
}) => GroupCard(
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
  hasCover: hasCover,
  hasLyrics: hasLyrics,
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
    // 首数胶囊浅中性底深灰字（mock .b-gray），不是深灰底
    final countBadge = badges.firstWhere((b) => b.text == '2 首');
    expect(countBadge.bg, const Color(0xFFEDF1F4));
    expect(countBadge.fg, const Color(0xFF6D7D8B));
    expect(tester.takeException(), isNull);
  });

  testWidgets('顶部瘦身：无搜索无可释放卡无小字，筛选与排序同行，底栏计数保留', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final coordinator = ScanCoordinator()
      ..groups = [
        DuplicateGroup(
          key: 'a',
          displayTitle: '林小满 - 夜色练习曲',
          reason: '文件内容一致',
          songs: [
            _song('夜色练习曲', '/m/a.flac', 11600000),
            _song('夜色练习曲', '/d/a.mp3', 2000000),
            _song('夜色练习曲', '/d/b.mp3', 800000),
          ],
        ),
        DuplicateGroup(
          key: 'b',
          displayTitle: '樱花站台组',
          reason: '标题相似+时长相近',
          noAutoSelect: true,
          songs: [
            _song('樱花站台', '/m/p1.mp3', 7800000),
            _song('樱花站台', '/m/p2.mp3', 7600000),
          ],
        ),
      ]
      ..selections['a'] = {'/d/a.mp3', '/d/b.mp3'};
    await tester.pumpWidget(
      MaterialApp(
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
              size: const Size(390, 844),
              isMobile: true,
              child: prism.MeasureScope(
                measure: prism.Measure.of(context, 1),
                child: HomeScreen(coordinator: coordinator),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 搜索栏、可释放卡、标题下小字全取消，别处也不新加可释放总数
    expect(find.byType(QSearch), findsNothing);
    expect(find.text('可释放空间'), findsNothing);
    expect(find.textContaining('可释放'), findsNothing);
    expect(find.textContaining('移入回收站可恢复'), findsNothing);
    // 旧筛选口径不再出现
    expect(find.text('标题一致'), findsNothing);
    expect(find.text('不同版本'), findsNothing);

    // 筛选全部/确定/需确认 + 清空 + 排序胶囊同行，排序贴右缘
    for (final label in ['全部', '确定', '需确认', '清空', '排序']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    final firstChip = tester.getRect(find.byType(QChip).first);
    expect(firstChip.left, 16);
    expect(firstChip.height, lessThan(34));
    final sortChip = tester.getRect(
      find.ancestor(of: find.text('排序'), matching: find.byType(QChip)),
    );
    expect(sortChip.right, 390 - 16);
    expect(sortChip.center.dy, closeTo(firstChip.center.dy, 1));

    // 底栏计数原样保留
    expect(find.text('智能选中'), findsOneWidget);
    expect(find.text('删除已选 2 首'), findsOneWidget);
    final countBadge = tester
        .widgetList<QBadge>(find.byType(QBadge))
        .firstWhere((b) => b.text == '3 首');
    expect(countBadge.bg, const Color(0xFFEDF1F4));
    expect(countBadge.fg, const Color(0xFF6D7D8B));

    // 确定只留可自动勾选组，需确认只留 noAutoSelect 组，全部恢复
    await tester.tap(find.text('确定'));
    await tester.pump();
    expect(find.text('林小满 - 夜色练习曲'), findsOneWidget);
    expect(find.text('樱花站台组'), findsNothing);
    await tester.tap(find.text('需确认'));
    await tester.pump();
    expect(find.text('林小满 - 夜色练习曲'), findsNothing);
    expect(find.text('樱花站台组'), findsOneWidget);
    await tester.tap(find.text('全部'));
    await tester.pump();
    expect(find.text('林小满 - 夜色练习曲'), findsOneWidget);
    expect(find.text('樱花站台组'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('行尾试听右侧垂直居中，底部标签全显示自然换行', (tester) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final g = DuplicateGroup(
      key: 'a',
      displayTitle: '夜色练习曲',
      reason: '文件内容一致',
      songs: [
        _song('夜色练习曲', '/m/a.flac', 25800000),
        _song('夜色练习曲', '/d/a.mp3', 5300000),
      ],
    );
    await tester.pumpWidget(
      _wrap(
        _card(
          g,
          {'/d/a.mp3'},
          hasCover: const {'/m/a.flac': true, '/d/a.mp3': true},
          hasLyrics: const {'/m/a.flac': true, '/d/a.mp3': true},
        ),
      ),
    );
    await tester.pump();

    // 标签一个不收：建议保留/已选删除/封面/歌词/大小全在
    expect(find.text('建议保留'), findsOneWidget);
    expect(find.text('已选删除'), findsOneWidget);
    expect(find.text('封面'), findsNWidgets(2));
    expect(find.text('歌词'), findsNWidgets(2));
    expect(find.textContaining('MB'), findsNWidgets(2));
    // 窄宽下标签 Wrap 换成两行，卡片自适应长高而非溢出
    expect(find.byType(Wrap), findsNWidgets(2));
    expect(tester.getSize(find.byType(Wrap).first).height, greaterThan(30));

    // 试听钮固定行右侧：右缘贴卡内边距，垂直居中于整行（低于贴顶的勾选圈）
    final play = tester.getRect(find.byType(QIconButton).first);
    expect(play.width, 42);
    expect(play.right, closeTo(320 - 12 - 2, 1));
    final check = tester.getRect(find.byType(QCheckbox).first);
    expect(play.center.dy, greaterThan(check.center.dy));
    final name = tester.getRect(find.text('夜色练习曲').at(1));
    expect(play.center.dy, greaterThan(name.center.dy));
    expect(tester.takeException(), isNull);
  });
}
