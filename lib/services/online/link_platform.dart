// 歌单链接平台识别（纯函数）：从分享文本里抽链接、判平台，
// 再交对应平台的音源插件 importMusicSheet 解析。
// 只认域名不猜路径，识别不了返回 null 由界面提示。

enum LinkPlatform { netease, qq, kuwo, kugou, migu }

extension LinkPlatformLabel on LinkPlatform {
  String get label => switch (this) {
    LinkPlatform.netease => '网易云音乐',
    LinkPlatform.qq => 'QQ音乐',
    LinkPlatform.kuwo => '酷我音乐',
    LinkPlatform.kugou => '酷狗音乐',
    LinkPlatform.migu => '咪咕音乐',
  };

  /// 与插件 platform 名匹配的关键词（中英文都认）：
  /// 插件名如「网易云音乐」「QQ音乐」「酷我」都能对上。
  List<String> get pluginKeywords => switch (this) {
    LinkPlatform.netease => ['网易', 'netease', '163'],
    LinkPlatform.qq => ['qq', '腾讯'],
    LinkPlatform.kuwo => ['酷我', 'kuwo'],
    LinkPlatform.kugou => ['酷狗', 'kugou'],
    LinkPlatform.migu => ['咪咕', 'migu'],
  };

  bool matchesPluginName(String platform) {
    final lower = platform.toLowerCase();
    return pluginKeywords.any((k) => lower.contains(k));
  }
}

class DetectedLink {
  const DetectedLink({required this.platform, required this.url});
  final LinkPlatform platform;
  final String url;
}

const _hostPlatforms = <String, LinkPlatform>{
  'music.163.com': LinkPlatform.netease,
  'y.music.163.com': LinkPlatform.netease,
  '163cn.tv': LinkPlatform.netease,
  'y.qq.com': LinkPlatform.qq,
  'i.y.qq.com': LinkPlatform.qq,
  'c.y.qq.com': LinkPlatform.qq,
  'kuwo.cn': LinkPlatform.kuwo,
  'www.kuwo.cn': LinkPlatform.kuwo,
  'm.kuwo.cn': LinkPlatform.kuwo,
  'kugou.com': LinkPlatform.kugou,
  'www.kugou.com': LinkPlatform.kugou,
  'm.kugou.com': LinkPlatform.kugou,
  'music.migu.cn': LinkPlatform.migu,
  'm.music.migu.cn': LinkPlatform.migu,
};

// 从粘贴文本（可能是「分享歌单：xxx https://...」整段分享语）
// 抽第一个链接并判平台；无链接或平台不认识返回 null。
DetectedLink? detectLinkPlatform(String text) {
  final match = RegExp(r'https?://[^\s<>"，。；、）】]+').firstMatch(text.trim());
  if (match == null) return null;
  var url = match.group(0)!;
  // 分享语常把链接裹在括号/引号里，尾部标点不属于链接。
  url = url.replaceAll(
    RegExp(
      r'[)\]}>」』"'
      "'"
      r']+$',
    ),
    '',
  );
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return null;
  final host = uri.host.toLowerCase();
  var platform = _hostPlatforms[host];
  if (platform == null) {
    // 子域名兜底：*.163.com 只认 music 相关已在表里，
    // 这里只放宽酷我/酷狗/咪咕/qq 的任意子域。
    if (host.endsWith('.kuwo.cn')) {
      platform = LinkPlatform.kuwo;
    } else if (host.endsWith('.kugou.com')) {
      platform = LinkPlatform.kugou;
    } else if (host.endsWith('.migu.cn')) {
      platform = LinkPlatform.migu;
    } else if (host.endsWith('.qq.com')) {
      platform = LinkPlatform.qq;
    }
  }
  if (platform == null) return null;
  return DetectedLink(platform: platform, url: url);
}
