import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_file.dart';
import 'app_log.dart';

/// 歌单里的一首歌：以文件路径为键，另存标题/歌手等快照，
/// 文件被删或曲库还没扫到时也能显示名字、识别失效项，
/// 不靠曲库缓存才能渲染。播放时优先用曲库里的完整 [SongFile]
/// （封面/码率齐全），曲库没有但文件还在时用快照兜底播放。
class PlaylistEntry {
  final String path;
  final String title;
  final String artist;
  final String album;
  final String displayName;
  final int durationMs;
  final String extension;

  // 在线歌快照（本地歌全空）：path 是 online:// 键，
  // rawJson 是插件媒体项整项，播放时还原交给音源解析。
  final String? sourceId;
  final String? sourceName;
  final String? onlineId;
  final String? artworkUrl;
  final String? rawJson;

  bool get isOnline => sourceId != null && sourceId!.isNotEmpty;

  const PlaylistEntry({
    required this.path,
    this.title = '',
    this.artist = '',
    this.album = '',
    this.displayName = '',
    this.durationMs = 0,
    this.extension = '',
    this.sourceId,
    this.sourceName,
    this.onlineId,
    this.artworkUrl,
    this.rawJson,
  });

  factory PlaylistEntry.fromSong(SongFile s) => PlaylistEntry(
    path: s.path,
    title: s.title,
    artist: s.artist,
    album: s.album,
    displayName: s.displayName,
    durationMs: s.durationMs,
    extension: s.extension,
    sourceId: s.sourceId,
    sourceName: s.sourceName,
    onlineId: s.onlineId,
    artworkUrl: s.artworkUrl,
    rawJson: s.rawJson,
  );

  String get displayTitle {
    if (title.isNotEmpty) return title;
    if (displayName.isNotEmpty) return displayName;
    final name = path.split('/').last;
    return name.isEmpty ? path : name;
  }

  String get subtitle =>
      [if (artist.isNotEmpty) artist, if (album.isNotEmpty) album].join(' · ');

  /// 快照兜底的歌曲对象（曲库里找不到这首时播放用）。
  SongFile toSongFile() => SongFile(
    id: 0,
    path: path,
    displayName: displayName.isEmpty ? displayTitle : displayName,
    title: title,
    artist: artist,
    album: album,
    durationMs: durationMs,
    sizeBytes: 0,
    extension: extension,
    sourceId: sourceId,
    sourceName: sourceName,
    onlineId: onlineId,
    artworkUrl: artworkUrl,
    rawJson: rawJson,
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    'title': title,
    'artist': artist,
    'album': album,
    'displayName': displayName,
    'durationMs': durationMs,
    'extension': extension,
    // 在线字段只在在线歌写出，旧备份/旧版本双向兼容。
    if (isOnline) ...{
      'sourceId': sourceId,
      'sourceName': sourceName,
      'onlineId': onlineId,
      'artworkUrl': artworkUrl,
      'rawJson': rawJson,
    },
  };

  /// 路径缺失/类型不对直接抛，备份导入靠它整份拒绝坏数据；
  /// 本地读取时逐条捕获跳过，不因一条坏记录丢掉整个歌单。
  factory PlaylistEntry.fromJson(Map<String, dynamic> j) {
    final path = j['path'];
    if (path is! String || path.isEmpty) {
      throw const FormatException('playlist entry missing path');
    }
    String str(String k) => j[k] is String ? j[k] as String : '';
    String? opt(String k) => j[k] is String ? j[k] as String : null;
    return PlaylistEntry(
      path: path,
      title: str('title'),
      artist: str('artist'),
      album: str('album'),
      displayName: str('displayName'),
      durationMs: j['durationMs'] is int ? j['durationMs'] as int : 0,
      extension: str('extension'),
      sourceId: opt('sourceId'),
      sourceName: opt('sourceName'),
      onlineId: opt('onlineId'),
      artworkUrl: opt('artworkUrl'),
      rawJson: opt('rawJson'),
    );
  }
}

/// 一个歌单。「我喜欢」是特殊歌单：id 固定 [PlaylistService.favoritesId]，
/// 永远排第一，不可重命名/删除，点心收藏就是往里加歌。
class Playlist {
  final String id;
  final String name;
  final DateTime createdAt;
  final List<PlaylistEntry> entries;

  /// 歌单封面 URL（在线歌单加入主页时落盘）：主页边栏
  /// 优先用它，加载失败回退借首曲封面。本地自建歌单
  /// 为空，封面借歌单内第一首有封面的歌。
  final String? artworkUrl;

  const Playlist({
    required this.id,
    required this.name,
    required this.createdAt,
    this.entries = const [],
    this.artworkUrl,
  });

  /// 有效封面 URL：歌单自身封面优先，缺失时借第一首
  /// 有封面 URL 的歌（旧歌单自愈补封面的来源）。
  String? get effectiveArtworkUrl {
    final own = artworkUrl;
    if (own != null && own.isNotEmpty) return own;
    for (final e in entries) {
      final url = e.artworkUrl;
      if (url != null && url.isNotEmpty) return url;
    }
    return null;
  }

  bool get isFavorites => id == PlaylistService.favoritesId;

  bool contains(String path) => entries.any((e) => e.path == path);

  Playlist copyWith({
    String? name,
    List<PlaylistEntry>? entries,
    String? artworkUrl,
  }) => Playlist(
    id: id,
    name: name ?? this.name,
    createdAt: createdAt,
    entries: entries ?? this.entries,
    artworkUrl: artworkUrl ?? this.artworkUrl,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'createdAt': createdAt.toIso8601String(),
    if (artworkUrl != null && artworkUrl!.isNotEmpty) 'artworkUrl': artworkUrl,
    'entries': entries.map((e) => e.toJson()).toList(),
  };

  /// [tolerantEntries] 本地读取用：坏条目逐条跳过；
  /// 备份导入不用，坏一条整份拒绝（parseBackup 试解析）。
  factory Playlist.fromJson(
    Map<String, dynamic> j, {
    bool tolerantEntries = false,
  }) {
    final id = j['id'];
    final name = j['name'];
    if (id is! String || id.isEmpty || name is! String) {
      throw const FormatException('playlist missing id/name');
    }
    final rawEntries = j['entries'];
    if (rawEntries != null && rawEntries is! List) {
      throw const FormatException('playlist entries malformed');
    }
    final seen = <String>{};
    final entries = <PlaylistEntry>[];
    for (final e in (rawEntries as List? ?? [])) {
      if (e is! Map) {
        if (tolerantEntries) continue;
        throw const FormatException('playlist entry malformed');
      }
      final PlaylistEntry entry;
      try {
        entry = PlaylistEntry.fromJson(Map<String, dynamic>.from(e));
      } on FormatException {
        if (!tolerantEntries) rethrow;
        continue;
      }
      // 同一首歌在一个歌单里只留一份，导入/旧数据去重。
      if (seen.add(entry.path)) entries.add(entry);
    }
    return Playlist(
      id: id,
      name: id == PlaylistService.favoritesId
          ? PlaylistService.favoritesName
          : name,
      createdAt:
          DateTime.tryParse(j['createdAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      entries: entries,
      artworkUrl:
          j['artworkUrl'] is String && (j['artworkUrl'] as String).isNotEmpty
          ? j['artworkUrl'] as String
          : null,
    );
  }
}

/// 加入/移出切换结果：失败与移出明确区分，
/// 界面不得把落盘失败报成已移出/已取消收藏。
enum PlaylistToggleResult { added, removed, failed }

/// 收藏与自建歌单：SharedPreferences 存 JSON（与忽略分组同路子），
/// [playlists] 通知界面刷新。写操作落盘失败回滚内存并透传
/// 失败（M23）：返回值报实，不让界面以为已保存重启却消失。
/// 落盘损坏时隔离副本到 playlists_v1.corrupt-* 键再空表
/// 启动，绝不直接覆盖损坏原文。
class PlaylistService {
  static const favoritesId = 'favorites';
  static const favoritesName = '我喜欢';
  static const _prefsKey = 'playlists_v1';
  static const maxNameLength = 40;

  static Playlist _emptyFavorites() => Playlist(
    id: favoritesId,
    name: favoritesName,
    createdAt: DateTime.fromMillisecondsSinceEpoch(0),
  );

  static final ValueNotifier<List<Playlist>> playlists = ValueNotifier([
    _emptyFavorites(),
  ]);

  static Playlist get favorites =>
      playlists.value.firstWhere((p) => p.isFavorites, orElse: _emptyFavorites);

  static Playlist? byId(String id) {
    for (final p in playlists.value) {
      if (p.id == id) return p;
    }
    return null;
  }

  static bool isFavorite(String path) => favorites.contains(path);

  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawValue = prefs.get(_prefsKey);
      if (rawValue == null || (rawValue is String && rawValue.isEmpty)) {
        lastDecodeHadBad = false;
        playlists.value = [_emptyFavorites()];
        return;
      }
      if (rawValue is! String) {
        lastDecodeHadBad = true;
        await _quarantine(prefs, '$rawValue');
        playlists.value = [_emptyFavorites()];
        return;
      }
      try {
        playlists.value = decodePlaylists(rawValue);
        if (lastDecodeHadBad) await _quarantine(prefs, rawValue);
      } catch (e) {
        // 损坏隔离（M23）：原文存隔离键，后续保存覆盖正键
        // 也不丢损坏数据，可人工/后续版本修复。
        AppLog.error('playlist_service corrupt, quarantined', e);
        lastDecodeHadBad = true;
        await _quarantine(prefs, rawValue);
        playlists.value = [_emptyFavorites()];
      }
    } catch (e) {
      AppLog.error('playlist_service load error', e);
      lastDecodeHadBad = true;
      playlists.value = [_emptyFavorites()];
    }
  }

  static Future<void> _quarantine(
    SharedPreferences prefs,
    String raw,
  ) async {
    try {
      var h = 0x811c9dc5;
      for (final unit in raw.codeUnits) {
        h ^= unit;
        h = (h * 0x01000193) & 0xffffffff;
      }
      final key =
          '$_prefsKey.corrupt-${h.toRadixString(16).padLeft(8, '0')}';
      if (!prefs.containsKey(key)) await prefs.setString(key, raw);
    } catch (e) {
      AppLog.error('playlist_service quarantine failed', e);
    }
  }

  /// 解析落盘/备份的歌单 JSON。坏条目逐条跳过不整表丢弃；
  /// 保证「我喜欢」存在且排第一、id 不重复。
  static bool lastDecodeHadBad = false;
  static List<Playlist> decodePlaylists(String raw) {
    final decoded = jsonDecode(raw);
    final List rawList;
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map && decoded['playlists'] is List) {
      rawList = decoded['playlists'] as List;
    } else {
      throw const FormatException('playlists structure malformed');
    }
    final parsed = rawList
        .whereType<Map>()
        .map((e) => _tryParse(Map<String, dynamic>.from(e)))
        .whereType<Playlist>()
        .toList();
    lastDecodeHadBad = parsed.length != rawList.length;
    return normalizePlaylists(parsed);
  }

  static Playlist? _tryParse(Map<String, dynamic> j) {
    try {
      return Playlist.fromJson(j, tolerantEntries: true);
    } catch (e) {
      AppLog.warn('playlist_service skip bad playlist', e);
      return null;
    }
  }

  /// 归一化：我喜欢置顶（缺失补空的）、同 id 只留第一份。
  static List<Playlist> normalizePlaylists(List<Playlist> input) {
    Playlist? fav;
    final rest = <Playlist>[];
    final seen = <String>{};
    for (final p in input) {
      if (!seen.add(p.id)) continue;
      if (p.isFavorites) {
        fav = p;
      } else {
        rest.add(p);
      }
    }
    return [fav ?? _emptyFavorites(), ...rest];
  }

  static String encodePlaylists(List<Playlist> list) => jsonEncode({
    'version': 1,
    'playlists': list.map((p) => p.toJson()).toList(),
  });

  /// 测试注入落盘成败；生产保持 null 走真实落盘。
  @visibleForTesting
  static bool? testSaveSucceeds;

  /// 落盘并回读校验；失败返回 false（调用方回滚内存）。
  static Future<bool> _save() async {
    if (testSaveSucceeds != null) return testSaveSucceeds!;
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = encodePlaylists(playlists.value);
      if (!await prefs.setString(_prefsKey, encoded)) return false;
      return prefs.getString(_prefsKey) == encoded;
    } catch (e) {
      AppLog.error('playlist_service save error', e);
      return false;
    }
  }

  /// 提交新列表：先改内存落盘，失败回滚旧列表返回 false。
  static Future<void> _commitChain = Future.value();
  static Future<bool> _commit(List<Playlist> next) {
    final run = _commitChain.then((_) => _commitInner(next));
    _commitChain = run.then((_) {}, onError: (_) {});
    return run;
  }
  static Future<bool> _commitInner(List<Playlist> next) async {
    final prev = playlists.value;
    playlists.value = next;
    if (await _save()) return true;
    playlists.value = prev;
    return false;
  }

  static Future<bool> _replace(Playlist next) => _commit([
    for (final p in playlists.value) p.id == next.id ? next : p,
  ]);

  static String? _cleanName(String name) {
    final clean = name.trim();
    if (clean.isEmpty) return null;
    return clean.length > maxNameLength
        ? clean.substring(0, maxNameLength)
        : clean;
  }

  /// 新建歌单，名字为空或落盘失败返回 null。同名允许（靠 id 区分）。
  /// [artworkUrl] 在线歌单加入主页时传歌单封面一并落盘。
  static Future<Playlist?> create(String name, {String? artworkUrl}) async {
    final clean = _cleanName(name);
    if (clean == null) return null;
    final now = DateTime.now();
    final created = Playlist(
      id: 'pl_${now.microsecondsSinceEpoch}',
      name: clean,
      createdAt: now,
      artworkUrl: artworkUrl != null && artworkUrl.isNotEmpty
          ? artworkUrl
          : null,
    );
    if (!await _commit([...playlists.value, created])) return null;
    return created;
  }

  /// 重命名；我喜欢不可改名，名字为空/未变不改。返回是否已落盘改名，
  /// false 含未变与落盘失败，界面先排除未变再报失败。
  static Future<bool> rename(String id, String name) async {
    final target = byId(id);
    final clean = _cleanName(name);
    if (target == null || target.isFavorites || clean == null) return false;
    if (target.name == clean) return false;
    return _replace(target.copyWith(name: clean));
  }

  /// 补/更新歌单封面 URL 并落盘（在线歌单加入/同步时
  /// 用歌单封面，旧歌单自愈时借首曲封面）。空 URL 或
  /// 与现有相同不写。返回是否写了。
  static Future<bool> setArtworkUrl(String id, String? artworkUrl) async {
    final target = byId(id);
    if (target == null || artworkUrl == null || artworkUrl.isEmpty) {
      return false;
    }
    if (target.artworkUrl == artworkUrl) return false;
    return _replace(target.copyWith(artworkUrl: artworkUrl));
  }

  /// 旧歌单自愈补封面：自身没封面但歌里有封面 URL 时
  /// 借第一首的落盘，打开边栏/歌单时调用。已有封面
  /// 或无可借封面不写。返回是否补了。
  static Future<bool> healArtworkUrl(String id) async {
    final target = byId(id);
    if (target == null) return false;
    if (target.artworkUrl != null && target.artworkUrl!.isNotEmpty) {
      return false;
    }
    return setArtworkUrl(id, target.effectiveArtworkUrl);
  }

  /// 删除歌单；我喜欢不可删。返回是否已落盘删除，false 不得报已删除。
  static Future<bool> delete(String id) async {
    final target = byId(id);
    if (target == null || target.isFavorites) return false;
    return _commit(playlists.value.where((p) => p.id != id).toList());
  }

  /// 加歌到歌单末尾；已在歌单里不重复加。返回是否新加。
  static Future<bool> addSong(String playlistId, SongFile song) async {
    final target = byId(playlistId);
    if (target == null || target.contains(song.path)) return false;
    return _replace(
      target.copyWith(
        entries: [...target.entries, PlaylistEntry.fromSong(song)],
      ),
    );
  }

  /// 批量加歌到歌单末尾（选歌多选加入）：已在歌单里的与
  /// 批内重复的跳过，一次落盘。返回实际新加首数；
  /// 有待加歌曲却返回 0 为歌单不存在或落盘失败。
  static Future<int> addSongs(String playlistId, List<SongFile> songs) async {
    final target = byId(playlistId);
    if (target == null || songs.isEmpty) return 0;
    final seen = {for (final e in target.entries) e.path};
    final fresh = [
      for (final song in songs)
        if (seen.add(song.path)) PlaylistEntry.fromSong(song),
    ];
    if (fresh.isEmpty) return 0;
    final ok = await _replace(
      target.copyWith(entries: [...target.entries, ...fresh]),
    );
    return ok ? fresh.length : 0;
  }

  /// 从歌单移除一首。返回是否已落盘移除，false 不得报已移出。
  static Future<bool> removeSong(String playlistId, String path) async {
    final target = byId(playlistId);
    if (target == null || !target.contains(path)) return false;
    return _replace(
      target.copyWith(
        entries: target.entries.where((e) => e.path != path).toList(),
      ),
    );
  }

  /// 加入/移出切换（加入歌单弹层点行用）。三态返回：
  /// 已加入/已移出/失败（歌单不存在或落盘失败已回滚），
  /// 界面按三态分流提示，不把失败报成移出。
  static Future<PlaylistToggleResult> toggleSong(
    String playlistId,
    SongFile song,
  ) async {
    final target = byId(playlistId);
    if (target == null) return PlaylistToggleResult.failed;
    if (target.contains(song.path)) {
      final ok = await removeSong(playlistId, song.path);
      return ok ? PlaylistToggleResult.removed : PlaylistToggleResult.failed;
    }
    final ok = await addSong(playlistId, song);
    return ok ? PlaylistToggleResult.added : PlaylistToggleResult.failed;
  }

  /// 点心收藏切换。三态返回，失败不报成已取消收藏。
  static Future<PlaylistToggleResult> toggleFavorite(SongFile song) =>
      toggleSong(favoritesId, song);

  /// [toggleSong] 的记录形适配：[ok] 为是否切换成功，
  /// [inPlaylist] 为切换后实际是否在歌单里，界面提示先看 ok。
  static Future<({bool ok, bool inPlaylist})> toggleSongResult(
    String playlistId,
    SongFile song,
  ) async {
    final result = await toggleSong(playlistId, song);
    return (
      ok: result != PlaylistToggleResult.failed,
      inPlaylist: byId(playlistId)?.contains(song.path) ?? false,
    );
  }

  /// 点心收藏切换的记录形适配，见 [toggleSongResult]。
  static Future<({bool ok, bool inPlaylist})> toggleFavoriteResult(
    SongFile song,
  ) => toggleSongResult(favoritesId, song);

  /// 拖动排序：[newIndex] 是移动后的最终索引
  /// （ReorderableListView.onReorderItem 口径）。
  static Future<bool> reorder(
    String playlistId,
    int oldIndex,
    int newIndex,
  ) async {
    final target = byId(playlistId);
    if (target == null) return false;
    final entries = [...target.entries];
    if (oldIndex < 0 || oldIndex >= entries.length) return false;
    final to = newIndex.clamp(0, entries.length - 1);
    if (to == oldIndex) return false;
    final moved = entries.removeAt(oldIndex);
    entries.insert(to, moved);
    return _replace(target.copyWith(entries: entries));
  }

  /// 边栏歌单排序：只动自建/手动添加的歌单（我喜欢
  /// 固定置顶不参与），[oldIndex]/[newIndex] 是自建
  /// 歌单列表内的索引，[newIndex] 为移动后最终索引
  /// （ReorderableListView.onReorderItem 口径）。顺序
  /// 即 playlists 列表顺序，落盘后重启保持，曲库与
  /// 在线页边栏共用同一份。
  static Future<bool> reorderPlaylists(int oldIndex, int newIndex) async {
    final custom = [
      for (final p in playlists.value)
        if (!p.isFavorites) p,
    ];
    if (oldIndex < 0 || oldIndex >= custom.length) return false;
    final to = newIndex.clamp(0, custom.length - 1);
    if (to == oldIndex) return false;
    final moved = custom.removeAt(oldIndex);
    custom.insert(to, moved);
    return _commit([favorites, ...custom]);
  }

  /// 清理失效项：[isMissing] 判定为失效的条目整批移除，
  /// 返回清掉的条数；有失效项却返回 0 为落盘失败。
  /// 判定口径由界面给（曲库+文件存在性），
  /// 服务层不自己猜，免得曲库没扫完时误删。
  static Future<int> pruneMissing(
    String playlistId,
    bool Function(PlaylistEntry entry) isMissing,
  ) async {
    final target = byId(playlistId);
    if (target == null) return 0;
    final kept = target.entries.where((e) => !isMissing(e)).toList();
    final removed = target.entries.length - kept.length;
    if (removed == 0) return 0;
    final ok = await _replace(target.copyWith(entries: kept));
    return ok ? removed : 0;
  }

  /// 备份导入合并：自建歌单按 id 去重新增（已有的不动），
  /// 我喜欢按路径并集（不丢本机收藏）。返回新增歌单数与
  /// 我喜欢新并入的歌曲数。
  static Future<({int playlistsAdded, int favoritesAdded})> mergeImported(
    List<Playlist> incoming,
  ) async {
    final current = [...playlists.value];
    final knownIds = current.map((p) => p.id).toSet();
    var playlistsAdded = 0;
    var favoritesAdded = 0;
    for (final p in incoming) {
      if (p.isFavorites) {
        final favIndex = current.indexWhere((e) => e.isFavorites);
        final fav = favIndex >= 0 ? current[favIndex] : _emptyFavorites();
        final have = fav.entries.map((e) => e.path).toSet();
        final extra = p.entries.where((e) => !have.contains(e.path)).toList();
        if (extra.isNotEmpty) {
          favoritesAdded += extra.length;
          final merged = fav.copyWith(entries: [...fav.entries, ...extra]);
          if (favIndex >= 0) {
            current[favIndex] = merged;
          } else {
            current.insert(0, merged);
          }
        }
      } else if (!knownIds.contains(p.id)) {
        knownIds.add(p.id);
        current.add(p);
        playlistsAdded++;
      }
    }
    if (!await _commit(normalizePlaylists(current))) {
      throw StateError('playlist save failed');
    }
    return (playlistsAdded: playlistsAdded, favoritesAdded: favoritesAdded);
  }

  /// 备份导入回滚：整表恢复歌单快照并落盘，失败抛错透传。
  static Future<void> replaceAllForBackup(List<Playlist> snapshot) async {
    if (!await _commit(normalizePlaylists([...snapshot]))) {
      throw StateError('playlist save failed');
    }
  }

  /// 歌单文件导入：我喜欢按路径并入（不丢本机收藏），
  /// 自建歌单一律新建（同名加「（导入）」后缀区分），
  /// 不覆盖已有歌单。返回新建歌单数与我喜欢并入首数。
  static Future<({int playlistsAdded, int favoritesAdded})> importTransfer(
    List<Playlist> incoming,
  ) async {
    final current = [...playlists.value];
    final names = current.map((p) => p.name).toSet();
    var playlistsAdded = 0;
    var favoritesAdded = 0;
    for (final p in incoming) {
      if (p.isFavorites) {
        final favIndex = current.indexWhere((e) => e.isFavorites);
        final fav = favIndex >= 0 ? current[favIndex] : _emptyFavorites();
        final have = fav.entries.map((e) => e.path).toSet();
        final extra = p.entries.where((e) => have.add(e.path)).toList();
        if (extra.isNotEmpty) {
          favoritesAdded += extra.length;
          final merged = fav.copyWith(entries: [...fav.entries, ...extra]);
          if (favIndex >= 0) {
            current[favIndex] = merged;
          } else {
            current.insert(0, merged);
          }
        }
        continue;
      }
      if (p.entries.isEmpty) continue;
      var name = _cleanName(p.name) ?? '导入歌单';
      if (names.contains(name)) {
        var candidate = '$name（导入）';
        var n = 2;
        while (names.contains(candidate)) {
          candidate = '$name（导入$n）';
          n++;
        }
        name = candidate;
      }
      names.add(name);
      current.add(
        Playlist(
          id: 'pl_${DateTime.now().microsecondsSinceEpoch}_$playlistsAdded',
          name: name,
          createdAt: DateTime.now(),
          entries: p.entries,
        ),
      );
      playlistsAdded++;
    }
    if (!await _commit(normalizePlaylists(current))) {
      throw StateError('playlist save failed');
    }
    return (playlistsAdded: playlistsAdded, favoritesAdded: favoritesAdded);
  }

  /// 测试用：重置内存态（落盘由 mock prefs 接管）。
  @visibleForTesting
  static void resetForTest() {
    testSaveSucceeds = null;
    playlists.value = [_emptyFavorites()];
  }
}
