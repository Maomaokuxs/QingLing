import 'dart:convert';
import 'dart:io';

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

  group('isPrivateHost 绕过形态', () {
    test('非常规字面量全拦', () {
      for (final h in [
        'localhost..',
        'localhost...',
        'a.localhost..',
        '::127.0.0.1',
        '::8.8.8.8',
        '::ffff:0:127.0.0.1',
        '::ffff:0:7f00:1',
        '64:ff9b:1::7f00:1',
        '64:ff9b::7f00:1',
        'fec0::1',
        'feff::1',
        '100::1',
        '100::dead:beef',
        '2001::1',
        '2001:db8::1',
        '2002:7f00:1::1',
        '5f00::1',
        'fe80::1%eth0',
        'fe80::1%25eth0',
        '%31%32%37.0.0.1',
        '192.88.99.1',
        '198.51.100.1',
        '203.0.113.1',
        'nas.lan',
        'host.internal.',
        'a..b.com',
        '.example.com',
        '-bad.example.com',
        'bad-.example.com',
        'exa mple.com',
        '::ffff:0:192.168.1.1',
        'not-an-ipv6::zzz',
      ]) {
        expect(PluginHost.isPrivateHost(h), isTrue, reason: h);
      }
    });
    test('公网新形态放行', () {
      for (final h in [
        'example.com.',
        '::ffff:0:8.8.8.8',
        '2002:808:808::1',
        '64:ff9b::808:808',
        'a_b.example.com',
      ]) {
        expect(PluginHost.isPrivateHost(h), isFalse, reason: h);
      }
    });
    test('解析结果任一私网整组拒绝', () {
      expect(
        PluginHost.addressesAllPublic([
          InternetAddress('8.8.8.8'),
          InternetAddress('1.1.1.1'),
        ]),
        isTrue,
      );
      expect(
        PluginHost.addressesAllPublic([
          InternetAddress('8.8.8.8'),
          InternetAddress('127.0.0.1'),
        ]),
        isFalse,
      );
      expect(PluginHost.addressesAllPublic(const []), isFalse);
    });
    test('fake-ip 全段认、混真私网与 CGNAT 不认', () {
      expect(
        PluginHost.addressesAllFakeIp([
          InternetAddress('198.18.0.5'),
          InternetAddress('198.19.255.1'),
        ]),
        isTrue,
      );
      expect(
        PluginHost.addressesAllFakeIp([
          InternetAddress('198.18.0.5'),
          InternetAddress('192.168.1.1'),
        ]),
        isFalse,
      );
      expect(
        PluginHost.addressesAllFakeIp([InternetAddress('100.64.0.1')]),
        isFalse,
      );
      expect(PluginHost.addressesAllFakeIp(const []), isFalse);
      // 字面量主机仍拦，不因 fake-ip 放行。
      expect(PluginHost.isPrivateHost('198.18.0.5'), isTrue);
    });
  });

  group('重定向与直链凭证', () {
    test('重定向剥账号密码', () {
      final r = PluginHost.nextRedirect(
        method: 'GET',
        uri: Uri.parse('https://example.com/a'),
        statusCode: 302,
        location: 'https://user:pass@other.example.com/b',
      );
      expect(r!.uri.userInfo, isEmpty);
      expect(r.uri.host, 'other.example.com');
    });
    test('直链带账号密码拦截', () {
      expect(
        PluginHost.validateDirectUrl('https://user:pass@cdn.example.com/a'),
        isNull,
      );
      expect(PluginHost.validateDirectUrl('http://[::127.0.0.1]/a'), isNull);
      expect(PluginHost.validateDirectUrl('http://localhost../a'), isNull);
    });
  });

  group('zlib 流式上限', () {
    test('解压超限中止不整包分配', () {
      final bomb = PluginHost.zlibTransform(
        'deflate',
        List.filled(1024 * 1024, 0),
      );
      expect(bomb.length, lessThan(64 * 1024));
      expect(
        () => PluginHost.zlibTransform('inflate', bomb, maxOutput: 4096),
        throwsA(anything),
      );
      final ok = PluginHost.zlibTransform('inflate', bomb);
      expect(ok.length, 1024 * 1024);
    });
  });

  group('固定地址连接', () {
    test('连固定 IP 但 Host 头是原域名', () async {
      String? seenHost;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = server.listen((req) {
        seenHost = req.headers.value(HttpHeaders.hostHeader);
        req.response.write('ok');
        req.response.close();
      });
      try {
        final client = PluginHost.pinnedClientForTest('example.com', [
          InternetAddress.loopbackIPv4,
        ]);
        final req = await client.getUrl(
          Uri.parse('http://example.com:${server.port}/x'),
        );
        final resp = await req.close();
        final body = await resp.transform(utf8.decoder).join();
        expect(body, 'ok');
        expect(seenHost, 'example.com:${server.port}');
        client.close(force: true);
      } finally {
        await sub.cancel();
        await server.close(force: true);
      }
    });
  });
}
