import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/platform_search.dart';

void main() {
  test('歌词字面换行还原', () {
    expect(
      normalizeLyricNewlines(r'[00:01]a\n[00:02]b<br>[00:03]c'),
      '[00:01]a\n[00:02]b\n[00:03]c',
    );
  });

  test('榜单歌词回退挑候选', () {
    const song = OnlineSong(sourceId: 's', sourceName: 's', onlineId: 'r1', title: '歌', artist: '人', raw: {'copyrightId': 'r1'});
    const exact = OnlineSong(sourceId: 's', sourceName: 's', onlineId: 'x', title: '歌', artist: '人');
    const other = OnlineSong(sourceId: 's', sourceName: 's', onlineId: 'y', title: '歌', artist: '别');
    expect(pickLyricCandidate(song, [other, exact])?.onlineId, 'x');
    expect(pickLyricCandidate(song, [exact, exact]), isNull);
  });

  group('内置平台标识', () {
    test('sourceId 往返与非法值', () {
      expect(builtinSourceId('wy'), 'builtin_wy');
      expect(isBuiltinSourceId('builtin_tx'), isTrue);
      expect(isBuiltinSourceId('builtin_xx'), isFalse);
      expect(isBuiltinSourceId('src_123'), isFalse);
      expect(builtinPlatformOf('builtin_kg'), 'kg');
      expect(builtinPlatformOf(null), isNull);
    });
  });

  group('网易云搜索解析', () {
    test('字段/封面/时长/音质档位与 raw 透传形状', () {
      final page = parseWySearch(
        {
          'code': 200,
          'result': {
            'songCount': 1,
            'songs': [
              {
                'id': 186016,
                'name': '晴天',
                'ar': [
                  {'name': '周杰伦'},
                ],
                'al': {
                  'id': 18905,
                  'name': '叶惠美',
                  'picUrl': 'https://p1.example.com/a.jpg',
                },
                'dt': 269000,
                'privilege': {'maxbr': 999000, 'maxBrLevel': 'hires'},
                'l': {'size': 4317292},
                'h': {'size': 10792943},
                'sq': {'size': 55397039},
                'hr': {'size': 90000000},
              },
            ],
          },
        },
        page: 1,
        limit: 30,
      );
      expect(page.isEnd, isTrue);
      final song = page.items.single;
      expect(song.sourceId, 'builtin_wy');
      expect(song.sourceName, '网易云');
      expect(song.onlineId, '186016');
      expect(song.title, '晴天');
      expect(song.artist, '周杰伦');
      expect(song.album, '叶惠美');
      expect(song.artworkUrl, 'https://p1.example.com/a.jpg');
      expect(song.durationMs, 269000);
      expect(song.raw['source'], 'wy');
      expect(song.raw['songmid'], 186016);
      expect(song.raw['albumId'], 18905);
      expect(song.raw['interval'], '04:29');
      final types = (song.raw['types'] as List)
          .map((e) => (e as Map)['type'])
          .toList();
      expect(types, ['128k', '320k', 'flac', 'flac24bit']);
    });

    test('接口失效明确抛错', () {
      expect(
        () => parseWySearch({'code': 500}, page: 1, limit: 30),
        throwsA(isA<OnlineException>()),
      );
    });
  });

  group('QQ搜索解析与签名', () {
    test('zzcSign 形状稳定', () {
      final sign = txZzcSign('{"a":1}');
      expect(sign, startsWith('zzc'));
      expect(sign, sign.toLowerCase());
      expect(sign.length, greaterThan(20));
      expect(txZzcSign('{"a":1}'), sign);
    });

    test('字段/strMediaMid/音质', () {
      final page = parseTxSearch(
        {
          'code': 0,
          'music.search.SearchCgiService': {
            'code': 0,
            'data': {
              'meta': {'sum': 1},
              'body': {
                'song': {
                  'list': [
                    {
                      'id': 97773,
                      'mid': '0039MnYb0qxYhV',
                      'title': '晴天',
                      'singer': [
                        {'name': '周杰伦', 'mid': '0025NhlN2yWrP4'},
                      ],
                      'album': {'name': '叶惠美', 'mid': '000MkMni19ClKG'},
                      'interval': 269,
                      'file': {
                        'media_mid': '003Qui1q2u1Zho',
                        'size_128mp3': 4317292,
                        'size_320mp3': 10792943,
                        'size_flac': 55397039,
                        'size_hires': 0,
                      },
                    },
                    // 缺 media_mid 的条目跳过不整页失败。
                    {'mid': 'x', 'title': '坏数据', 'file': {}},
                  ],
                },
              },
            },
          },
        },
        page: 1,
        limit: 30,
      );
      final song = page.items.single;
      expect(song.sourceId, 'builtin_tx');
      expect(song.onlineId, '0039MnYb0qxYhV');
      expect(song.raw['songId'], 97773);
      expect(song.raw['strMediaMid'], '003Qui1q2u1Zho');
      expect(song.raw['albumMid'], '000MkMni19ClKG');
      expect(song.artworkUrl, contains('T002R500x500M000000MkMni19ClKG'));
      final types = (song.raw['types'] as List)
          .map((e) => (e as Map)['type'])
          .toList();
      expect(types, ['128k', '320k', 'flac']);
    });
  });

  group('酷我搜索解析', () {
    test('N_MINFO 音质与封面拼装', () {
      final page = parseKwSearch(
        {
          'TOTAL': '1',
          'SHOW': '1',
          'abslist': [
            {
              'MUSICRID': 'MUSIC_228908',
              'SONGNAME': '晴天',
              'ARTIST': '周杰伦',
              'ALBUM': '叶惠美',
              'ALBUMID': '1293',
              'DURATION': '269',
              'web_albumpic_short': '120/s3s94/93/211513640.jpg',
              'N_MINFO':
                  'level:ff,bitrate:2000,format:flac,size:52.83Mb;'
                  'level:p,bitrate:320,format:mp3,size:10.29Mb;'
                  'level:h,bitrate:128,format:mp3,size:4.12Mb',
            },
          ],
        },
        page: 1,
        limit: 30,
      );
      final song = page.items.single;
      expect(song.sourceId, 'builtin_kw');
      expect(song.onlineId, '228908');
      expect(song.raw['songmid'], 228908);
      expect(
        song.artworkUrl,
        'https://img1.kuwo.cn/star/albumcover/500/s3s94/93/211513640.jpg',
      );
      final types = (song.raw['types'] as List)
          .map((e) => (e as Map)['type'])
          .toList();
      expect(types, ['128k', '320k', 'flac']);
    });
  });

  group('酷狗搜索解析', () {
    test('hash/各档 hash/Grp 去重', () {
      Map<String, dynamic> item(int audioId, String hash) => {
        'Audioid': audioId,
        'MixSongID': 32100650,
        'OriSongName': '晴天',
        'Suffix': '',
        'Singers': [
          {'name': '周杰伦'},
        ],
        'AlbumName': '叶惠美',
        'AlbumID': 123,
        'Duration': 269,
        'FileHash': hash,
        'FileSize': 4317292,
        'HQFileHash': 'HQHASH',
        'HQFileSize': 10792943,
        'SQFileHash': 'SQHASH',
        'SQFileSize': 55397039,
        'ResFileHash': '',
        'ResFileSize': 0,
        'Image': 'http://imge.kugou.com/stdmusic/{size}/a.jpg',
        'Grp': <dynamic>[],
      };
      final first = item(20505418, 'HASH128');
      first['Grp'] = [item(20505418, 'HASH128'), item(999, 'OTHER')];
      final page = parseKgSearch(
        {
          'error_code': 0,
          'data': {
            'total': 2,
            'lists': [first],
          },
        },
        page: 1,
        limit: 30,
      );
      expect(page.items.length, 2);
      final song = page.items.first;
      expect(song.sourceId, 'builtin_kg');
      expect(song.raw['hash'], 'HASH128');
      expect(song.raw['albumAudioId'], 32100650);
      expect(song.artworkUrl, contains('/400/'));
      final types = song.raw['_types'] as Map;
      expect((types['320k'] as Map)['hash'], 'HQHASH');
      expect((types['flac'] as Map)['hash'], 'SQHASH');
    });
  });

  group('咪咕搜索解析', () {
    test('签名与字段/copyrightId 去重', () {
      final sig = mgSignature('1700000000000', '晴天');
      expect(sig.sign.length, 32);
      expect(sig.deviceId, isNotEmpty);
      Map<String, dynamic> item() => {
        'songId': '1002283667',
        'copyrightId': '60054701923',
        'name': '晴天',
        'singerList': [
          {'name': '周杰伦'},
        ],
        'album': '叶惠美',
        'albumId': '1001',
        'duration': 269,
        'img3': '/data/oss/a',
        'lrcUrl': 'https://example.com/a.lrc',
        'audioFormats': [
          {'formatType': 'PQ', 'asize': '4317292'},
          {'formatType': 'HQ', 'asize': '10792943'},
          {'formatType': 'SQ', 'asize': '55397039'},
          {'formatType': 'ZQ24', 'asize': '90000000'},
        ],
      };
      final page = parseMgSearch(
        {
          'code': '000000',
          'songResultData': {
            'totalCount': '1',
            'resultList': [
              [item(), item()],
            ],
          },
        },
        page: 1,
        limit: 20,
      );
      final song = page.items.single;
      expect(song.sourceId, 'builtin_mg');
      expect(song.raw['copyrightId'], '60054701923');
      expect(song.raw['lrcUrl'], 'https://example.com/a.lrc');
      expect(song.artworkUrl, 'http://d.musicapp.migu.cn/data/oss/a');
      final types = (song.raw['types'] as List)
          .map((e) => (e as Map)['type'])
          .toList();
      expect(types, ['128k', '320k', 'flac', 'flac24bit']);
    });
  });

  group('歌单链接 id 抽取', () {
    test('五平台常见链接形状', () {
      expect(
        extractPlatformPlaylistId(
          'wy',
          'https://music.163.com/#/playlist?id=3778678',
        ),
        '3778678',
      );
      expect(
        extractPlatformPlaylistId(
          'tx',
          'https://y.qq.com/n/ryqq/playlist/7217720898',
        ),
        '7217720898',
      );
      expect(
        extractPlatformPlaylistId(
          'kw',
          'http://www.kuwo.cn/playlist_detail/2886046289',
        ),
        '2886046289',
      );
      expect(
        extractPlatformPlaylistId(
          'kg',
          'https://www.kugou.com/yy/special/single/1067062.html',
        ),
        '1067062',
      );
      expect(
        extractPlatformPlaylistId(
          'mg',
          'https://music.migu.cn/v3/music/playlist/161044573?page=1',
        ),
        '161044573',
      );
      expect(extractPlatformPlaylistId('wy', 'https://music.163.com/'), isNull);
    });
  });

  group('歌单详情解析', () {
    test('网易 tracks+privileges', () {
      final parsed = parseWyPlaylist({
        'code': 200,
        'playlist': {
          'trackIds': [
            {'id': 1},
            {'id': 2},
          ],
          'tracks': [
            {
              'id': 1,
              'name': '歌一',
              'ar': [
                {'name': '歌手'},
              ],
              'al': {'id': 9, 'name': '专辑', 'picUrl': 'https://x/a.jpg'},
              'dt': 200000,
            },
          ],
        },
        'privileges': [
          {'id': 1, 'maxbr': 320000},
        ],
      });
      expect(parsed.songs.single.title, '歌一');
      expect(parsed.trackIds, [1, 2]);
    });

    test('QQ cdlist / 酷我 musiclist / 咪咕 songList / 酷狗 plist', () {
      final tx = parseTxPlaylist({
        'code': 0,
        'cdlist': [
          {
            'songlist': [
              {
                'id': 1,
                'mid': 'mid1',
                'title': '歌',
                'singer': [
                  {'name': '歌手', 'mid': 's1'},
                ],
                'album': {'name': '专辑', 'mid': 'a1'},
                'interval': 200,
                'file': {'media_mid': 'm1', 'size_128mp3': 100},
              },
            ],
          },
        ],
      });
      expect(tx.single.sourceId, 'builtin_tx');

      final kw = parseKwPlaylist({
        'result': 'ok',
        'musiclist': [
          {
            'id': '157908',
            'name': '吻别',
            'artist': '张学友',
            'album': '吻别',
            'albumid': '1087',
            'duration': '302',
            'albumpic': 'http://img2.kuwo.cn/star/albumcover/120/a.jpg',
            'N_MINFO': 'level:p,bitrate:320,format:mp3,size:11.53Mb',
          },
        ],
      });
      expect(kw.single.title, '吻别');
      expect(kw.single.artworkUrl, contains('/500/'));

      final mg = parseMgPlaylist({
        'code': '000000',
        'data': {
          'songList': [
            {
              'songId': '1001',
              'songName': '歌',
              'singerList': [
                {'name': '歌手'},
              ],
              'album': '专辑',
              'duration': 200,
              'copyrightId': 'c1',
              'audioFormats': [
                {'formatType': 'PQ', 'asize': '100'},
              ],
            },
          ],
        },
      });
      expect(mg.single.title, '歌');

      final kg = parseKgPlaylist({
        'list': {
          'list': {
            'total': 1,
            'info': [
              {
                'hash': 'HASH',
                '320hash': 'HASH320',
                'sqhash': '',
                'filesize': 100,
                '320filesize': 200,
                'sqfilesize': 0,
                'filename': '歌手 - 歌名',
                'duration': 200,
                'audio_id': 42,
                'album_audio_id': 43,
                'album_id': '44',
                'trans_param': {
                  'union_cover': 'http://imge.kugou.com/stdmusic/{size}/a.jpg',
                },
              },
            ],
          },
        },
      });
      expect(kg.single.artist, '歌手');
      expect(kg.single.title, '歌名');
      expect(kg.single.raw['hash'], 'HASH');
    });
  });

  group('逐字歌词解码与转换', () {
    test('酷我 lrcx 解码往返 + 词时间转换', () {
      const plain = '[ti:晴天]\n[00:00.000]<1120,-1120>晴<2400,160>天\n';
      const key = 'yeelion';
      final xored = [
        for (var i = 0; i < utf8.encode(plain).length; i++)
          utf8.encode(plain)[i] ^ key.codeUnitAt(i % key.length),
      ];
      final encoded = base64Encode(xored);
      final compressed = ZLibCodec().encode(utf8.encode(encoded));
      final bytes = [
        ...utf8.encode('TP=content\r\nlrcx=1\r\n\r\n'),
        ...compressed,
      ];
      final decoded = decodeKwLyricx(bytes);
      expect(decoded, plain);
      final converted = convertKwLyricx(decoded);
      // |(1120-1120)/2|=0，|(2400+160)/2|=1280。
      expect(converted, contains('[00:00.000]<00:00.000>晴<00:01.280>天'));
    });

    test('酷狗 KRC 解码往返 + 转换含译文', () {
      final lang = base64Encode(
        utf8.encode(
          jsonEncode({
            'content': [
              {
                'type': 1,
                'lyricContent': [
                  ['译文一'],
                ],
              },
            ],
          }),
        ),
      );
      final plain =
          '[ti:歌]\n[language:$lang]\n[1000,2000]<0,500,0>你<500,500,0>好\n';
      final compressed = ZLibCodec().encode(utf8.encode(plain));
      const key = [
        0x40,
        0x47,
        0x61,
        0x77,
        0x5e,
        0x32,
        0x74,
        0x47,
        0x51,
        0x36,
        0x31,
        0x2d,
        0xce,
        0xd2,
        0x6e,
        0x69,
      ];
      final xored = [
        for (var i = 0; i < compressed.length; i++) compressed[i] ^ key[i % 16],
      ];
      final content = base64Encode([0x6b, 0x72, 0x63, 0x31, ...xored]);
      final decoded = decodeKgKrc(content);
      expect(decoded, plain);
      final converted = convertKgKrc(decoded);
      expect(converted.rawLrc, contains('[00:01.000]<00:01.000>你<00:01.500>好'));
      expect(converted.translation, contains('[00:01.000]译文一'));
    });
  });

  group('封面与歌单名特殊字符', () {
    test('榜单条目无封面字段时解析不造假、时长取完整时长', () {
      final kw = parseKwPlaylist({
        'result': 'ok',
        'musiclist': [
          {
            'id': '1',
            'name': '歌',
            'artist': '歌手',
            'album': '专辑',
            'albumid': '2',
            'duration': '46',
            'song_duration': '189',
          },
        ],
      });
      expect(kw.single.artworkUrl, isNull);
      expect(kw.single.durationMs, 189000);
    });

    test('歌单名 emoji/符号/实体还原，孤代理清除', () {
      expect(decodePlatformName('夜跑 🏃‍♀️ | 100%'), '夜跑 🏃‍♀️ | 100%');
      expect(decodePlatformName('&#x1F600; 笑 &amp; 泪'), '😀 笑 & 泪');
      expect(decodePlatformName('&#55357;&#56832;好'), '😀好');
      expect(decodePlatformName('【风靡】『精选』丨热歌~'), '【风靡】『精选』丨热歌~');
      expect(decodePlatformName('坏\uD83D名'), '坏名');
      expect(
        decodePlatformName('[00:01]a\n[00:02]b', keepNewlines: true),
        '[00:01]a\n[00:02]b',
      );
      expect(decodePlatformName('[00:01]a\n[00:02]b'), '[00:01]a[00:02]b');
    });

    test('长名按码点截断不切半个 emoji', () {
      final t = truncateRunes('歌😀歌😀歌', 3);
      expect(t, '歌😀歌');
      expect(t.runes.length, 3);
    });
  });

  group('榜单聚合歌手', () {
    OnlineSong song(String artist, {String? img}) => OnlineSong(
      sourceId: 'builtin_kw',
      sourceName: '测试',
      onlineId: artist,
      title: '歌',
      artist: artist,
      artworkUrl: img,
    );

    test('去重、合唱拆分、次数多者在前、借封面', () {
      final artists = aggregateArtistsFromSongs('kw', [
        song('甲、乙', img: 'https://img.example.com/1.jpg'),
        song('丙'),
        song('甲'),
        song('乙&丙', img: 'https://img.example.com/2.jpg'),
      ]);
      expect(artists.map((a) => a.name), ['甲', '乙', '丙']);
      expect(artists.first.artworkUrl, 'https://img.example.com/1.jpg');
      expect(artists.first.onlineId, '甲');
      expect(artists.first.songCount, isNull);
    });

    test('空歌手跳过，limit 生效', () {
      final artists = aggregateArtistsFromSongs('mg', [
        song(''),
        song('甲'),
        song('乙'),
      ], limit: 1);
      expect(artists.length, 1);
      expect(artists.single.name, '甲');
    });
  });
}
