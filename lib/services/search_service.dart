import '../models/song_file.dart';
import 'pinyin_initial.dart';

/// 歌手/专辑聚合结果。
class SearchGroup {
  const SearchGroup({
    required this.name,
    required this.songs,
    required this.isAlbum,
    this.subtitle = '',
  });
  final String name;
  final List<SongFile> songs;
  final bool isAlbum;

  /// 文件夹分组的完整路径（区分同名不同路径）；其余分组为空。
  final String subtitle;
}

class SearchResults {
  const SearchResults({
    required this.songs,
    required this.artists,
    required this.albums,
  });
  final List<SongFile> songs;
  final List<SearchGroup> artists;
  final List<SearchGroup> albums;
  bool get isEmpty => songs.isEmpty && artists.isEmpty && albums.isEmpty;
}

/// 曲库搜索：歌名/歌手/专辑直搜 + 拼音首字母搜，
/// 结果按歌曲/歌手/专辑/歌单标签页切换。纯逻辑，可单测。
class SearchService {
  static String normalizeQuery(String q) =>
      q.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');

  static String _nameOf(SongFile s) =>
      s.title.isEmpty ? s.displayName : s.title;

  /// 字段是否命中：原文包含，或拼音首字母串包含
  /// （查询为纯字母数字时才走首字母，避免中文查询误配）。
  static bool fieldMatches(String field, String query) {
    if (field.isEmpty || query.isEmpty) return false;
    if (field.toLowerCase().replaceAll(RegExp(r'\s+'), '').contains(query)) {
      return true;
    }
    if (!RegExp(r'^[a-z0-9]+$').hasMatch(query)) return false;
    return pinyinInitials(field).contains(query);
  }

  static int _rank(SongFile s, String q) {
    final title = _nameOf(s).toLowerCase();
    if (title.startsWith(q)) return 0;
    if (title.contains(q)) return 1;
    if (s.artist.toLowerCase().contains(q)) return 2;
    if (s.album.toLowerCase().contains(q)) return 3;
    if (pinyinInitials(_nameOf(s)).startsWith(q)) return 4;
    return 5;
  }

  static SearchResults search(List<SongFile> source, String rawQuery) {
    final q = normalizeQuery(rawQuery);
    if (q.isEmpty) {
      return const SearchResults(songs: [], artists: [], albums: []);
    }
    final songs =
        source
            .where(
              (s) =>
                  fieldMatches(_nameOf(s), q) ||
                  fieldMatches(s.artist, q) ||
                  fieldMatches(s.album, q),
            )
            .toList()
          ..sort((a, b) {
            final r = _rank(a, q).compareTo(_rank(b, q));
            if (r != 0) return r;
            final byName = _nameOf(
              a,
            ).toLowerCase().compareTo(_nameOf(b).toLowerCase());
            return byName != 0 ? byName : a.path.compareTo(b.path);
          });

    List<SearchGroup> groups(String Function(SongFile) keyOf, bool isAlbum) {
      final map = <String, List<SongFile>>{};
      for (final s in source) {
        final name = keyOf(s).trim();
        if (name.isEmpty || !fieldMatches(name, q)) continue;
        map.putIfAbsent(name, () => []).add(s);
      }
      final list =
          [
            for (final e in map.entries)
              SearchGroup(name: e.key, songs: e.value, isAlbum: isAlbum),
          ]..sort((a, b) {
            final byCount = b.songs.length.compareTo(a.songs.length);
            return byCount != 0
                ? byCount
                : a.name.toLowerCase().compareTo(b.name.toLowerCase());
          });
      return list;
    }

    return SearchResults(
      songs: songs,
      artists: groups((s) => s.artist, false),
      albums: groups((s) => s.album, true),
    );
  }

  /// 全部歌手/专辑聚合（空输入时标签页浏览用），
  /// 按首数降序、同数按名称序，与搜索聚合同口径。
  static List<SearchGroup> allGroups(
    List<SongFile> source, {
    required bool isAlbum,
  }) {
    final map = <String, List<SongFile>>{};
    for (final song in source) {
      final name = (isAlbum ? song.album : song.artist).trim();
      if (name.isEmpty) continue;
      map.putIfAbsent(name, () => []).add(song);
    }
    return [
      for (final e in map.entries)
        SearchGroup(name: e.key, songs: e.value, isAlbum: isAlbum),
    ]..sort((a, b) {
      final byCount = b.songs.length.compareTo(a.songs.length);
      return byCount != 0
          ? byCount
          : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  /// 文件夹聚合：按歌曲所在目录分组，同名不同路径分开，
  /// 组名取目录名、副标题留完整路径。组内按名称排序，
  /// 组间按首数降序、同数按路径序。
  static List<SearchGroup> folderGroups(List<SongFile> source) {
    final map = <String, List<SongFile>>{};
    for (final song in source) {
      final slash = song.path.lastIndexOf('/');
      final dir = slash > 0 ? song.path.substring(0, slash) : '/';
      map.putIfAbsent(dir, () => []).add(song);
    }
    final groups =
        [
          for (final e in map.entries)
            SearchGroup(
              name: e.key == '/' ? '根目录' : e.key.split('/').last,
              songs: e.value
                ..sort((a, b) {
                  final byName = _nameOf(
                    a,
                  ).toLowerCase().compareTo(_nameOf(b).toLowerCase());
                  return byName != 0 ? byName : a.path.compareTo(b.path);
                }),
              isAlbum: false,
              subtitle: e.key,
            ),
        ]..sort((a, b) {
          final byCount = b.songs.length.compareTo(a.songs.length);
          return byCount != 0 ? byCount : a.subtitle.compareTo(b.subtitle);
        });
    return groups;
  }

  /// 艺术家头像代表歌：取其歌曲最多的专辑封面。
  /// 专辑名为空的不算专辑（有具名专辑时忽略）；同数取
  /// 先出现的那张。专辑内优先取已知有封面的歌，全无
  /// 封面时取第一首，界面回退灰占位。
  static SongFile? artistCoverSong(
    List<SongFile> songs, {
    bool Function(SongFile song)? hasCover,
  }) {
    if (songs.isEmpty) return null;
    final named = songs.where((s) => s.album.trim().isNotEmpty).toList();
    final pool = named.isEmpty ? songs : named;
    final counts = <String, int>{};
    for (final s in pool) {
      final album = s.album.trim();
      counts[album] = (counts[album] ?? 0) + 1;
    }
    var bestAlbum = pool.first.album.trim();
    for (final e in counts.entries) {
      if (e.value > counts[bestAlbum]!) bestAlbum = e.key;
    }
    final inAlbum = pool.where((s) => s.album.trim() == bestAlbum);
    if (hasCover != null) {
      for (final s in inAlbum) {
        if (hasCover(s)) return s;
      }
    }
    return inAlbum.first;
  }

  /// 高亮区间（字符下标，左闭右开）：原文命中标原文，
  /// 首字母命中标对应汉字/字母。无命中返回空。
  static List<(int, int)> highlightRanges(String text, String rawQuery) {
    final q = normalizeQuery(rawQuery);
    if (text.isEmpty || q.isEmpty) return const [];
    final lower = text.toLowerCase();
    final idx = lower.indexOf(q);
    if (idx >= 0) return [(idx, idx + q.length)];
    if (!RegExp(r'^[a-z0-9]+$').hasMatch(q)) return const [];
    // 首字母串与原文字符的映射：跳过符号，与 pinyinInitials 同口径。
    final initials = StringBuffer();
    final charIndex = <int>[];
    final runes = text.runes.toList();
    var offset = 0;
    for (final rune in runes) {
      final ch = String.fromCharCode(rune);
      final initial = pinyinInitials(ch);
      if (initial.isNotEmpty) {
        initials.write(initial);
        charIndex.add(offset);
      }
      offset += ch.length;
    }
    final hit = initials.toString().indexOf(q);
    if (hit < 0) return const [];
    return [
      for (var i = hit; i < hit + q.length && i < charIndex.length; i++)
        (
          charIndex[i],
          charIndex[i] +
              String.fromCharCode(
                text.runes.elementAt(
                  text.substring(0, charIndex[i]).runes.length,
                ),
              ).length,
        ),
    ];
  }
}
