import 'app_log.dart';
import 'native_channels.dart';

/// 单曲音频详情：技术参数 + 标签里模型没存的几项
/// （专辑艺术家/年份/音轨/流派/作曲/碟号），详情页逐行展示。
typedef AudioDetails = ({
  int sampleRate,
  int channels,
  int bitDepth,
  String albumArtist,
  String year,
  String track,
  String genre,
  String composer,
  String disc,
});

const AudioDetails _emptyDetails = (
  sampleRate: 0,
  channels: 0,
  bitDepth: 0,
  albumArtist: '',
  year: '',
  track: '',
  genre: '',
  composer: '',
  disc: '',
);

/// 音频技术元数据（native：ScanChannel 通道）。
class AudioDetailsService {
  /// 采样率/声道/位深 + 标签字段。MediaExtractor 读封装头、
  /// MediaMetadataRetriever 读标签，都不解码，很快。
  static Future<AudioDetails> getDetails(int id, String path) async {
    try {
      final r = await ScanChannel.channel.invokeMethod('audioDetails', {
        'id': id,
        'path': path,
      });
      final m = Map<String, dynamic>.from(r as Map);
      String str(String k) => (m[k] as String?)?.trim() ?? '';
      return (
        sampleRate: (m['sampleRate'] as int?) ?? 0,
        channels: (m['channels'] as int?) ?? 0,
        bitDepth: (m['bitDepth'] as int?) ?? 0,
        albumArtist: str('albumArtist'),
        year: str('year'),
        track: str('track'),
        genre: str('genre'),
        composer: str('composer'),
        disc: str('disc'),
      );
    } catch (e) {
      AppLog.warn('audio_details_service error', e);
      return _emptyDetails;
    }
  }

  static String formatSampleRate(int hz) {
    if (hz <= 0) return '未知';
    if (hz >= 1000) return '${(hz / 1000).toStringAsFixed(1)}kHz';
    return '${hz}Hz';
  }

  static String formatChannels(int ch) {
    return switch (ch) {
      1 => '单声道',
      2 => '立体声',
      > 2 => '$ch 声道',
      _ => '未知',
    };
  }
}
