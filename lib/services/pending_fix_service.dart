import '../models/song_file.dart';

/// 待完善队列的四类问题。
enum PendingFixKind {
  /// 无内嵌封面（封面检测结果，见 MediaTagsService）。
  noCover,

  /// 无同名 .lrc 歌词文件（歌词检测结果，见 MediaTagsService）。
  noLyrics,

  /// 标签不全：歌手或专辑缺失（扫描元数据字段推导）。
  incompleteTags,

  /// 疑似假无损（频谱检测结果，只在检测开启时列）。
  fakeLossless,
}

/// 待完善分组结果：四类歌曲清单 + 还没检测到的首数。
///
/// 数据口径（全部来自现有检测，不假造）：
/// - 无封面/无歌词用封面歌词检测结果（ScanCoordinator 的
///   hasCoverMap/hasLyricsMap，源头是原生 mediaTags：内嵌封面 +
///   同名 .lrc）。还没检测到的歌不算进任何一类，计入
///   [uncheckedCount] 显示「待检测」，不假装 0。
/// - 标签不全用扫描元数据 artist/album 推导，全库都有，不依赖检测。
/// - 假无损用频谱检测结果（SongFile.isFakeLossless），只在检测
///   开启时列；频谱只分析重复组内的无损文件（见 SimilarityService），
///   这里只列已有结果，不额外触发全库频谱分析。
class PendingFixResult {
  const PendingFixResult({
    required this.byKind,
    required this.uncheckedCount,
    required this.totalSongs,
  });

  /// 每类的歌曲清单（已按歌名排序）。无命中的类为空列表。
  final Map<PendingFixKind, List<SongFile>> byKind;

  /// 封面/歌词还没检测到的首数（检测未跑完或从未跑过）。
  final int uncheckedCount;

  /// 至少命中一类的去重首数（同一首命中多类只算一次），
  /// 整理页「待完善 N 首」的 N。
  final int totalSongs;

  List<SongFile> of(PendingFixKind kind) => byKind[kind] ?? const [];

  int countOf(PendingFixKind kind) => of(kind).length;

  bool get isEmpty => totalSongs == 0;
}

/// 标签值是否算缺失：空串，或 MediaStore 缺标签时填的
/// `<unknown>`（原生 artist 缺失填它、album 缺失填空串，
/// 见 MediaStoreLookup；个别文件标签里也会写 unknown）。
bool isMissingTagValue(String value) {
  final v = value.trim().toLowerCase();
  return v.isEmpty || v == '<unknown>' || v == 'unknown';
}

/// 歌手或专辑任一缺失即标签不全。
bool hasIncompleteTags(SongFile song) =>
    isMissingTagValue(song.artist) || isMissingTagValue(song.album);

/// 缺的标签名（行内副标题用）：如「缺歌手」「缺歌手、专辑」。
String missingTagLabel(SongFile song) {
  final parts = [
    if (isMissingTagValue(song.artist)) '歌手',
    if (isMissingTagValue(song.album)) '专辑',
  ];
  return parts.isEmpty ? '' : '缺${parts.join('、')}';
}

/// 按四类分组待完善歌曲（纯函数，便于测试）。
///
/// [hasCover]/[hasLyrics] 是 path → 检测结果，查不到的歌算待检测；
/// [spectralEnabled] 为假时假无损整类不列（已有结果也不列，
/// 与整理页假无损统计跟随开关的口径一致）。
PendingFixResult computePendingFix({
  required List<SongFile> songs,
  required Map<String, bool> hasCover,
  required Map<String, bool> hasLyrics,
  required bool spectralEnabled,
}) {
  final byKind = <PendingFixKind, List<SongFile>>{
    for (final k in PendingFixKind.values) k: [],
  };
  var unchecked = 0;
  final hitPaths = <String>{};

  void hit(PendingFixKind kind, SongFile song) {
    byKind[kind]!.add(song);
    hitPaths.add(song.path);
  }

  for (final song in songs) {
    final cover = hasCover[song.path];
    final lyrics = hasLyrics[song.path];
    if (cover == null || lyrics == null) unchecked++;
    if (cover == false) hit(PendingFixKind.noCover, song);
    if (lyrics == false) hit(PendingFixKind.noLyrics, song);
    if (hasIncompleteTags(song)) hit(PendingFixKind.incompleteTags, song);
    if (spectralEnabled && song.isFakeLossless) {
      hit(PendingFixKind.fakeLossless, song);
    }
  }

  String nameOf(SongFile s) =>
      (s.title.isEmpty ? s.displayName : s.title).toLowerCase();
  for (final list in byKind.values) {
    list.sort((a, b) {
      final c = nameOf(a).compareTo(nameOf(b));
      return c != 0 ? c : a.path.compareTo(b.path);
    });
  }

  return PendingFixResult(
    byKind: byKind,
    uncheckedCount: unchecked,
    totalSongs: hitPaths.length,
  );
}
