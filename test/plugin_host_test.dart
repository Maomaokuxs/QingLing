import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/plugin_host.dart';

void main() {
  group('isPrivateHost', () {
    test('私网与本机形态全拦', () {
      for (final h in [
        'localhost',
        'a.localhost',
        'nas.local',
        'router.home.arpa',
        'intranet',
        '',
        '127.0.0.1',
        '127.1',
        '2130706433',
        '0x7f000001',
        '0177.0.0.1',
        '10.0.0.5',
        '172.16.0.1',
        '172.31.255.1',
        '192.168.1.1',
        '169.254.1.1',
        '100.64.0.1',
        '100.127.0.1',
        '0.0.0.0',
        '224.0.0.1',
        '::1',
        '::',
        'fe80::1',
        'febf::1',
        'fc00::1',
        'fd12::1',
        'ff02::1',
        '::ffff:127.0.0.1',
        '::ffff:192.168.0.1',
        '64:ff9b::a00:1',
        '[::1]',
      ]) {
        expect(PluginHost.isPrivateHost(h), isTrue, reason: h);
      }
    });
    test('公网放行', () {
      for (final h in [
        'example.com',
        'api.example.co.uk',
        '8.8.8.8',
        '172.15.0.1',
        '172.32.0.1',
        '100.63.0.1',
        '100.128.0.1',
        '192.167.0.1',
        '2606:4700:4700::1111',
        '::ffff:8.8.8.8',
        'fc.example.com',
        'fd.example.com',
      ]) {
        expect(PluginHost.isPrivateHost(h), isFalse, reason: h);
      }
    });
  });

  group('nextRedirect', () {
    final uri = Uri.parse('https://example.com/a/b?x=1');
    test('相对 Location 解析', () {
      final r = PluginHost.nextRedirect(
        method: 'GET',
        uri: uri,
        statusCode: 302,
        location: '/c',
      );
      expect(r!.uri.toString(), 'https://example.com/c');
      expect(r.method, 'GET');
    });
    test('303 与 301/302 POST 改 GET 丢 body', () {
      for (final code in [303]) {
        final r = PluginHost.nextRedirect(
          method: 'PUT',
          uri: uri,
          statusCode: code,
          location: 'https://example.com/d',
        );
        expect(r!.method, 'GET');
        expect(r.sendBody, isFalse);
      }
      final r = PluginHost.nextRedirect(
        method: 'POST',
        uri: uri,
        statusCode: 302,
        location: 'https://example.com/d',
      );
      expect(r!.method, 'GET');
      expect(r.sendBody, isFalse);
    });
    test('307/308 保持方法与 body', () {
      for (final code in [307, 308]) {
        final r = PluginHost.nextRedirect(
          method: 'POST',
          uri: uri,
          statusCode: code,
          location: 'https://example.com/d',
        );
        expect(r!.method, 'POST');
        expect(r.sendBody, isTrue);
      }
    });
    test('非重定向或无 Location 返回 null', () {
      expect(
        PluginHost.nextRedirect(
          method: 'GET',
          uri: uri,
          statusCode: 200,
          location: '/c',
        ),
        isNull,
      );
      expect(
        PluginHost.nextRedirect(
          method: 'GET',
          uri: uri,
          statusCode: 302,
          location: null,
        ),
        isNull,
      );
    });
  });

  group('validateDirectUrl', () {
    test('公网 http/https 放行', () {
      expect(
        PluginHost.validateDirectUrl('https://cdn.example.com/a.mp3?sig=1'),
        isNotNull,
      );
      expect(PluginHost.validateDirectUrl('http://8.8.8.8/a.mp3'), isNotNull);
    });
    test('私网与怪形态拦截', () {
      for (final u in [
        'http://192.168.1.1/a.mp3',
        'http://127.1/a.mp3',
        'http://2130706433/a.mp3',
        'http://[::ffff:127.0.0.1]/a.mp3',
        'file:///etc/passwd',
        'https:///a.mp3',
        '',
        'not a url',
        'https://example.com/${'a' * 8192}',
      ]) {
        expect(PluginHost.validateDirectUrl(u), isNull, reason: u);
      }
      expect(PluginHost.validateDirectUrl(null), isNull);
    });
  });
}
