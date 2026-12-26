import "package:flutter_test/flutter_test.dart";
import "package:song_dedup/main.dart";

void main() {
  testWidgets("App loads prism shell", (WidgetTester tester) async {
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();
    expect(find.text("曲库"), findsWidgets);
    expect(find.text("整理"), findsOneWidget);
    expect(find.text("我的"), findsOneWidget);
  });
  testWidgets("library empty state", (WidgetTester tester) async {
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();
    expect(find.textContaining("共 0 首"), findsOneWidget);
  });
}
