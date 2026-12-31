/// MusicFree 插件沙箱 shim（注入每个插件的独立 JS runtime）。
///
/// require 只给白名单：axios / qs / he / dayjs / big-integer /
/// crypto-js 给可用实现，cheerio / webdav 第一版明确抛错，
/// 其余模块一律抛错——插件碰不到文件系统与数据库。
/// axios 与全局 fetch 都走宿主代发 HTTP（Dart HttpClient，
/// sendMessage('__ql_http')），插件自己开不了连接。
///
/// crypto-js 覆盖：MD5 / SHA1 / SHA256 / Hmac（MD5/SHA1/SHA256）、
/// AES（CBC/ECB，Pkcs7/Zero/NoPadding，口令走 OpenSSL 盐格式）、
/// RC4、PBKDF2、enc Utf8/Hex/Base64/Base64url/Latin1、WordArray。
/// SHA512 / DES / 3DES 不支持，调用时抛明确错误。
const String musicFreeShimJs = r'''
(function () {
  'use strict';
  var g = globalThis;

  // 宿主注入的安全随机种子：捕获进闭包后立刻删掉
  // 全局，插件读不到种子。Math.random 用派生状态
  // （观察输出最多预测 Math.random 本身）；盐值与
  // randomBytes 走独立密钥的 SHA-256 计数器流，
  // 密钥只在闭包里，插件拿到输出也推不回密钥。
  var secureRandomBytes = function (n) {
    var out = [];
    for (var i = 0; i < n; i++) out.push(Math.floor(Math.random() * 256));
    return out;
  };
  if (Array.isArray(g.__ql_random_seed) && g.__ql_random_seed.length >= 16) {
    var seedBytes = g.__ql_random_seed.slice();
    delete g.__ql_random_seed;
    var mathKey = sha256Bytes(seedBytes.concat(utf8EncodeTag('math')));
    var byteKey = sha256Bytes(seedBytes.concat(utf8EncodeTag('bytes')));
    seedBytes = null;
    var seedState = 0;
    mathKey.forEach(function (b, i) {
      seedState = (seedState ^ ((b & 0xff) << ((i % 4) * 8))) >>> 0;
      seedState = (Math.imul(seedState, 2654435761) >>> 0);
    });
    if (seedState === 0) seedState = 0x9e3779b9;
    Math.random = function () {
      seedState = (seedState + 0x6d2b79f5) >>> 0;
      var t = seedState;
      t = Math.imul(t ^ (t >>> 15), t | 1);
      t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
    var byteCounter = 0;
    var bytePool = [];
    secureRandomBytes = function (n) {
      var out = [];
      while (out.length < n) {
        if (bytePool.length === 0) {
          byteCounter++;
          var ctr = [
            (byteCounter >>> 24) & 0xff, (byteCounter >>> 16) & 0xff,
            (byteCounter >>> 8) & 0xff, byteCounter & 0xff
          ];
          bytePool = sha256Bytes(byteKey.concat(ctr));
        }
        var take = Math.min(bytePool.length, n - out.length);
        out = out.concat(bytePool.slice(0, take));
        bytePool = bytePool.slice(take);
      }
      return out;
    };
  } else {
    delete g.__ql_random_seed;
  }
  function utf8EncodeTag(tag) {
    var out = [];
    for (var i = 0; i < tag.length; i++) out.push(tag.charCodeAt(i) & 0xff);
    return out;
  }

  // ---------- 基础工具 ----------
  function utf8Encode(str) {
    var bytes = [];
    for (var i = 0; i < str.length; i++) {
      var c = str.codePointAt(i);
      if (c > 0xffff) i++;
      if (c < 0x80) bytes.push(c);
      else if (c < 0x800) bytes.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
      else if (c < 0x10000) bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
      else bytes.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 0x3f), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
    }
    return bytes;
  }
  function utf8Decode(bytes) {
    var out = '', i = 0;
    while (i < bytes.length) {
      var b = bytes[i];
      if (b < 0x80) { out += String.fromCharCode(b); i++; }
      else if ((b & 0xe0) === 0xc0 && i + 1 < bytes.length) {
        out += String.fromCharCode(((b & 0x1f) << 6) | (bytes[i + 1] & 0x3f)); i += 2;
      } else if ((b & 0xf0) === 0xe0 && i + 2 < bytes.length) {
        out += String.fromCharCode(((b & 0x0f) << 12) | ((bytes[i + 1] & 0x3f) << 6) | (bytes[i + 2] & 0x3f)); i += 3;
      } else if ((b & 0xf8) === 0xf0 && i + 3 < bytes.length) {
        var cp = ((b & 0x07) << 18) | ((bytes[i + 1] & 0x3f) << 12) | ((bytes[i + 2] & 0x3f) << 6) | (bytes[i + 3] & 0x3f);
        out += String.fromCodePoint(cp); i += 4;
      } else { out += '\ufffd'; i++; }
    }
    return out;
  }
  var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function bytesToBase64(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i += 3) {
      var a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0, c = i + 2 < bytes.length ? bytes[i + 2] : 0;
      out += B64[a >> 2] + B64[((a & 3) << 4) | (b >> 4)] +
        (i + 1 < bytes.length ? B64[((b & 15) << 2) | (c >> 6)] : '=') +
        (i + 2 < bytes.length ? B64[c & 63] : '=');
    }
    return out;
  }
  function base64ToBytes(str) {
    var clean = String(str).replace(/[^A-Za-z0-9+/=]/g, '');
    var bytes = [], buf = 0, bits = 0;
    for (var i = 0; i < clean.length; i++) {
      if (clean[i] === '=') break;
      buf = (buf << 6) | B64.indexOf(clean[i]); bits += 6;
      if (bits >= 8) { bits -= 8; bytes.push((buf >> bits) & 0xff); }
    }
    return bytes;
  }
  function bytesToHex(bytes) {
    return bytes.map(function (b) { return ('0' + b.toString(16)).slice(-2); }).join('');
  }
  function hexToBytes(str) {
    var clean = String(str).replace(/[^0-9a-fA-F]/g, '');
    if (clean.length % 2) clean = '0' + clean;
    var bytes = [];
    for (var i = 0; i < clean.length; i += 2) bytes.push(parseInt(clean.substr(i, 2), 16));
    return bytes;
  }

  if (typeof g.btoa !== 'function') g.btoa = function (s) {
    var bytes = []; for (var i = 0; i < s.length; i++) bytes.push(s.charCodeAt(i) & 0xff);
    return bytesToBase64(bytes);
  };
  if (typeof g.atob !== 'function') g.atob = function (s) {
    return base64ToBytes(s).map(function (b) { return String.fromCharCode(b); }).join('');
  };
  if (typeof g.TextEncoder !== 'function') {
    g.TextEncoder = function () {};
    g.TextEncoder.prototype.encode = function (s) { return new Uint8Array(utf8Encode(String(s))); };
  }
  if (typeof g.TextDecoder !== 'function') {
    g.TextDecoder = function () {};
    g.TextDecoder.prototype.decode = function (buf) {
      var bytes = buf instanceof Uint8Array ? Array.from(buf) : Array.from(new Uint8Array(buf));
      return utf8Decode(bytes);
    };
  }
  if (typeof g.console === 'undefined') {
    g.console = { log: function () {}, info: function () {}, warn: function () {}, error: function () {}, debug: function () {} };
  }

  // ---------- Buffer（最小子集） ----------
  function QBuffer(bytes) {
    var arr = new Uint8Array(bytes);
    arr.toString = function (enc) {
      var list = Array.from(arr);
      if (enc === 'base64') return bytesToBase64(list);
      if (enc === 'hex') return bytesToHex(list);
      if (enc === 'latin1' || enc === 'binary') return list.map(function (b) { return String.fromCharCode(b); }).join('');
      return utf8Decode(list);
    };
    return arr;
  }
  var BufferShim = {
    from: function (input, enc, length) {
      if (typeof input === 'string') {
        if (enc === 'base64') return QBuffer(base64ToBytes(input));
        if (enc === 'base64url') {
          return QBuffer(base64ToBytes(input.replace(/-/g, '+').replace(/_/g, '/')));
        }
        if (enc === 'hex') return QBuffer(hexToBytes(input));
        if (enc === 'latin1' || enc === 'binary') {
          var bytes = []; for (var i = 0; i < input.length; i++) bytes.push(input.charCodeAt(i) & 0xff);
          return QBuffer(bytes);
        }
        return QBuffer(utf8Encode(input));
      }
      if (input instanceof ArrayBuffer) {
        // Buffer.from(arrayBuffer, byteOffset, length) 形状。
        var offset = typeof enc === 'number' ? enc : 0;
        var view = length === undefined
          ? new Uint8Array(input, offset)
          : new Uint8Array(input, offset, length);
        return QBuffer(Array.from(view));
      }
      if (Array.isArray(input) || input instanceof Uint8Array) return QBuffer(Array.from(input));
      if (ArrayBuffer.isView(input)) {
        return QBuffer(Array.from(new Uint8Array(input.buffer, input.byteOffset, input.byteLength)));
      }
      return QBuffer([]);
    },
    alloc: function (n) { return QBuffer(new Array(n).fill(0)); },
    concat: function (list) {
      var out = []; list.forEach(function (b) { out = out.concat(Array.from(b)); });
      return QBuffer(out);
    },
    isBuffer: function (x) { return x instanceof Uint8Array; },
    byteLength: function (s) { return utf8Encode(String(s)).length; }
  };
  if (typeof g.Buffer === 'undefined') g.Buffer = BufferShim;

  // ---------- URL / URLSearchParams ----------
  function QSearchParams(init) {
    this._pairs = [];
    if (typeof init === 'string') {
      var s = init.replace(/^\?/, '');
      if (s) s.split('&').forEach(function (part) {
        var idx = part.indexOf('=');
        var k = idx < 0 ? part : part.slice(0, idx);
        var v = idx < 0 ? '' : part.slice(idx + 1);
        this._pairs.push([decodeURIComponent(k.replace(/\+/g, ' ')), decodeURIComponent(v.replace(/\+/g, ' '))]);
      }, this);
    } else if (init && typeof init === 'object') {
      if (Array.isArray(init)) init.forEach(function (p) { this._pairs.push([String(p[0]), String(p[1])]); }, this);
      else Object.keys(init).forEach(function (k) { this._pairs.push([k, String(init[k])]); }, this);
    }
  }
  QSearchParams.prototype.get = function (k) {
    for (var i = 0; i < this._pairs.length; i++) if (this._pairs[i][0] === k) return this._pairs[i][1];
    return null;
  };
  QSearchParams.prototype.getAll = function (k) {
    return this._pairs.filter(function (p) { return p[0] === k; }).map(function (p) { return p[1]; });
  };
  QSearchParams.prototype.has = function (k) { return this.get(k) !== null; };
  QSearchParams.prototype.set = function (k, v) { this.delete(k); this._pairs.push([k, String(v)]); };
  QSearchParams.prototype.append = function (k, v) { this._pairs.push([k, String(v)]); };
  QSearchParams.prototype.delete = function (k) {
    this._pairs = this._pairs.filter(function (p) { return p[0] !== k; });
  };
  QSearchParams.prototype.toString = function () {
    return this._pairs.map(function (p) {
      return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
    }).join('&');
  };
  QSearchParams.prototype.entries = function () { return this._pairs[Symbol.iterator](); };
  QSearchParams.prototype.keys = function () { return this._pairs.map(function (p) { return p[0]; })[Symbol.iterator](); };
  QSearchParams.prototype.values = function () { return this._pairs.map(function (p) { return p[1]; })[Symbol.iterator](); };
  QSearchParams.prototype.forEach = function (fn) { this._pairs.forEach(function (p) { fn(p[1], p[0]); }); };
  if (typeof g.URLSearchParams === 'undefined') g.URLSearchParams = QSearchParams;

  function QURL(url, base) {
    var str = String(url);
    if (base && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(str)) {
      var b = new QURL(base);
      if (str.indexOf('//') === 0) str = b.protocol + str;
      else if (str.charAt(0) === '/') str = b.origin + str;
      else if (str.charAt(0) === '?') str = b.origin + b.pathname + str;
      else str = b.origin + b.pathname.replace(/[^/]*$/, '') + str;
    }
    var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(str);
    if (!m) throw new Error('Invalid URL: ' + str);
    this.protocol = m[1] || '';
    this.host = m[3] || '';
    var hostParts = this.host.split('@');
    var hostPort = hostParts[hostParts.length - 1];
    var colon = hostPort.lastIndexOf(':');
    this.hostname = colon > 0 ? hostPort.slice(0, colon) : hostPort;
    this.port = colon > 0 ? hostPort.slice(colon + 1) : '';
    this.pathname = m[4] || (this.host ? '/' : '');
    this.search = m[5] || '';
    this.hash = m[6] || '';
    this.origin = this.protocol && this.host ? this.protocol + '//' + this.host : 'null';
    this.searchParams = new QSearchParams(this.search);
    this.href = this.toString();
  }
  QURL.prototype.toString = function () {
    var q = this.searchParams.toString();
    return (this.protocol ? this.protocol : '') +
      (this.host ? '//' + this.host : '') + this.pathname +
      (q ? '?' + q : '') + this.hash;
  };
  if (typeof g.URL === 'undefined') g.URL = QURL;

  // ---------- 宿主 HTTP 代发 ----------
  async function hostHttp(req) {
    var raw = await sendMessage('__ql_http', JSON.stringify(req));
    var resp = typeof raw === 'string' ? JSON.parse(raw) : raw;
    if (resp && resp.__ql_error) throw new Error(resp.__ql_error);
    return resp;
  }
  function buildUrl(url, params) {
    if (!params || typeof params !== 'object') return url;
    var qs = qsStringify(params);
    if (!qs) return url;
    return url + (url.indexOf('?') >= 0 ? '&' : '?') + qs;
  }
  function prepareBody(data, headers) {
    if (data === undefined || data === null) return undefined;
    if (typeof data === 'string') return data;
    if (data instanceof QSearchParams || (typeof URLSearchParams !== 'undefined' && data instanceof URLSearchParams)) {
      if (!hasHeader(headers, 'content-type')) headers['Content-Type'] = 'application/x-www-form-urlencoded';
      return data.toString();
    }
    if (data instanceof Uint8Array) return { __ql_base64: bytesToBase64(Array.from(data)) };
    if (!hasHeader(headers, 'content-type')) headers['Content-Type'] = 'application/json';
    return JSON.stringify(data);
  }
  function hasHeader(headers, name) {
    return Object.keys(headers).some(function (k) { return k.toLowerCase() === name; });
  }

  // ---------- qs ----------
  function qsStringify(obj, prefix) {
    if (obj === null || obj === undefined) return '';
    var parts = [];
    Object.keys(obj).forEach(function (k) {
      var v = obj[k];
      if (v === undefined) return;
      var key = prefix ? prefix + '[' + k + ']' : k;
      if (v !== null && typeof v === 'object') {
        if (Array.isArray(v)) {
          v.forEach(function (item, i) {
            if (item !== null && typeof item === 'object') parts.push(qsStringify(item, key + '[' + i + ']'));
            else parts.push(encodeURIComponent(key + '[]') + '=' + encodeURIComponent(item === null ? '' : item));
          });
        } else parts.push(qsStringify(v, key));
      } else {
        parts.push(encodeURIComponent(key) + '=' + encodeURIComponent(v === null ? '' : v));
      }
    });
    return parts.filter(Boolean).join('&');
  }
  function qsParse(str) {
    var out = {};
    String(str || '').replace(/^\?/, '').split('&').forEach(function (part) {
      if (!part) return;
      var idx = part.indexOf('=');
      var k = decodeURIComponent((idx < 0 ? part : part.slice(0, idx)).replace(/\+/g, ' '));
      var v = idx < 0 ? '' : decodeURIComponent(part.slice(idx + 1).replace(/\+/g, ' '));
      var keys = k.replace(/\]/g, '').split('[');
      var cur = out;
      for (var i = 0; i < keys.length - 1; i++) {
        if (typeof cur[keys[i]] !== 'object' || cur[keys[i]] === null) cur[keys[i]] = {};
        cur = cur[keys[i]];
      }
      cur[keys[keys.length - 1]] = v;
    });
    return out;
  }
  var qsModule = { stringify: qsStringify, parse: qsParse };

  // ---------- he ----------
  var heModule = {
    encode: function (s) {
      return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    },
    decode: function (s) {
      return String(s)
        .replace(/&#x([0-9a-fA-F]+);/g, function (_, h) { return String.fromCodePoint(parseInt(h, 16)); })
        .replace(/&#(\d+);/g, function (_, d) { return String.fromCodePoint(parseInt(d, 10)); })
        .replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&#39;/g, "'")
        .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&nbsp;/g, ' ')
        .replace(/&amp;/g, '&');
    },
    escape: function (s) { return heModule.encode(s); },
    unescape: function (s) { return heModule.decode(s); }
  };

  // ---------- dayjs（最小子集） ----------
  function dayjsModule(input) {
    var d = input === undefined ? new Date()
      : input instanceof Date ? input
      : typeof input === 'number' ? new Date(input < 1e12 ? input * 1000 : input)
      : new Date(input);
    var api = {
      format: function (fmt) {
        fmt = fmt || 'YYYY-MM-DD HH:mm:ss';
        function pad(n, l) { return String(n).padStart(l || 2, '0'); }
        return fmt.replace(/YYYY/g, d.getFullYear()).replace(/MM/g, pad(d.getMonth() + 1))
          .replace(/DD/g, pad(d.getDate())).replace(/HH/g, pad(d.getHours()))
          .replace(/mm/g, pad(d.getMinutes())).replace(/ss/g, pad(d.getSeconds()))
          .replace(/SSS/g, pad(d.getMilliseconds(), 3));
      },
      unix: function () { return Math.floor(d.getTime() / 1000); },
      valueOf: function () { return d.getTime(); },
      toDate: function () { return d; },
      toISOString: function () { return d.toISOString(); },
      year: function () { return d.getFullYear(); },
      month: function () { return d.getMonth(); },
      date: function () { return d.getDate(); },
      hour: function () { return d.getHours(); },
      minute: function () { return d.getMinutes(); },
      second: function () { return d.getSeconds(); },
      add: function (n, unit) { return dayjsModule(d.getTime() + n * unitMs(unit)); },
      subtract: function (n, unit) { return dayjsModule(d.getTime() - n * unitMs(unit)); },
      isValid: function () { return !isNaN(d.getTime()); }
    };
    function unitMs(unit) {
      return { millisecond: 1, milliseconds: 1, second: 1000, seconds: 1000, minute: 60000, minutes: 60000, hour: 3600000, hours: 3600000, day: 86400000, days: 86400000 }[unit] || 1;
    }
    return api;
  }
  dayjsModule.unix = function (s) { return dayjsModule(s * 1000); };
  dayjsModule.extend = function () {};

  // ---------- 纯 JS 大整数 ----------
  // flutter_js_runtime 的 QuickJS(2020-11-08) 没编
  // CONFIG_BIGNUM/libbf：大整数字面量直接
  // SyntaxError: invalid number literal，大整数构造也不
  // 存在（星海导入卡在垫片第 373 行就是这个）。
  // big-integer 模块与落雪 RSA 都改用这份纯 JS 实现：
  // 符号 + 2^26 进制小端肢，乘积 <2^52 在 double
  // 精确整数范围内；除法逐位长除，RSA 公钥指数小
  // （通常 65537）模幂足够快。
  var BN_BASE = 67108864; // 2^26
  function bnNorm(sign, limbs) {
    var n = limbs.length;
    while (n > 0 && limbs[n - 1] === 0) n--;
    limbs.length = n;
    return { s: n === 0 ? 0 : (sign < 0 ? -1 : 1), a: limbs };
  }
  function bnZero() { return { s: 0, a: [] }; }
  function bnFromNumber(v) {
    if (!isFinite(v)) throw new Error('大整数数值不正确');
    v = Math.trunc(v);
    var sign = v < 0 ? -1 : 1;
    v = Math.abs(v);
    var limbs = [];
    while (v > 0) { limbs.push(v % BN_BASE); v = Math.floor(v / BN_BASE); }
    return bnNorm(sign, limbs);
  }
  function bnFromString(str) {
    var t = String(str).trim();
    var sign = 1;
    if (t.charAt(0) === '-') { sign = -1; t = t.slice(1); }
    else if (t.charAt(0) === '+') t = t.slice(1);
    var radix = 10;
    if (/^0[xX]/.test(t)) { radix = 16; t = t.slice(2); }
    else if (/^0[bB]/.test(t)) { radix = 2; t = t.slice(2); }
    else if (/^0[oO]/.test(t)) { radix = 8; t = t.slice(2); }
    if (t === '') throw new Error('大整数格式不正确');
    var result = bnZero();
    for (var i = 0; i < t.length; i++) {
      var d = parseInt(t.charAt(i), 16);
      if (isNaN(d) || d >= radix) throw new Error('大整数格式不正确');
      result = bnAddSmall(bnMulSmall(result, radix), d);
    }
    if (result.s !== 0) result.s = sign;
    return result;
  }
  function bnFromBytes(bytes) {
    var result = bnZero();
    for (var i = 0; i < bytes.length; i++) {
      result = bnAddSmall(bnMulSmall(result, 256), bytes[i] & 255);
    }
    return result;
  }
  function bnMulSmall(x, m) {
    if (x.s === 0 || m === 0) return bnZero();
    var limbs = [], carry = 0;
    for (var i = 0; i < x.a.length; i++) {
      var cur = x.a[i] * m + carry;
      limbs.push(cur % BN_BASE);
      carry = Math.floor(cur / BN_BASE);
    }
    while (carry > 0) { limbs.push(carry % BN_BASE); carry = Math.floor(carry / BN_BASE); }
    return bnNorm(x.s, limbs);
  }
  function bnAddSmall(x, d) {
    if (d === 0) return bnNorm(x.s, x.a.slice());
    if (x.s === 0) return bnFromNumber(d);
    var limbs = x.a.slice(), carry = d, i = 0;
    while (carry > 0) {
      var cur = (limbs[i] || 0) + carry;
      limbs[i] = cur % BN_BASE;
      carry = Math.floor(cur / BN_BASE);
      i++;
    }
    return bnNorm(x.s, limbs);
  }
  function bnCmpAbs(x, y) {
    if (x.a.length !== y.a.length) return x.a.length < y.a.length ? -1 : 1;
    for (var i = x.a.length - 1; i >= 0; i--) {
      if (x.a[i] !== y.a[i]) return x.a[i] < y.a[i] ? -1 : 1;
    }
    return 0;
  }
  function bnCmp(x, y) {
    if (x.s !== y.s) return x.s < y.s ? -1 : 1;
    if (x.s === 0) return 0;
    var c = bnCmpAbs(x, y);
    return x.s > 0 ? c : -c;
  }
  function bnAddAbs(x, y, sign) {
    var limbs = [], carry = 0, n = Math.max(x.a.length, y.a.length);
    for (var i = 0; i < n; i++) {
      var cur = (x.a[i] || 0) + (y.a[i] || 0) + carry;
      limbs.push(cur % BN_BASE);
      carry = Math.floor(cur / BN_BASE);
    }
    if (carry) limbs.push(carry);
    return bnNorm(sign, limbs);
  }
  function bnSubAbs(x, y, sign) { // |x| >= |y|
    var limbs = [], borrow = 0;
    for (var i = 0; i < x.a.length; i++) {
      var cur = x.a[i] - (y.a[i] || 0) - borrow;
      if (cur < 0) { cur += BN_BASE; borrow = 1; } else borrow = 0;
      limbs.push(cur);
    }
    return bnNorm(sign, limbs);
  }
  function bnAdd(x, y) {
    if (x.s === 0) return bnNorm(y.s, y.a.slice());
    if (y.s === 0) return bnNorm(x.s, x.a.slice());
    if (x.s === y.s) return bnAddAbs(x, y, x.s);
    var c = bnCmpAbs(x, y);
    if (c === 0) return bnZero();
    return c > 0 ? bnSubAbs(x, y, x.s) : bnSubAbs(y, x, y.s);
  }
  function bnNeg(x) { return { s: -x.s, a: x.a.slice() }; }
  function bnSub(x, y) { return bnAdd(x, bnNeg(y)); }
  function bnMul(x, y) {
    if (x.s === 0 || y.s === 0) return bnZero();
    var limbs = new Array(x.a.length + y.a.length).fill(0);
    for (var i = 0; i < x.a.length; i++) {
      var carry = 0;
      for (var j = 0; j < y.a.length; j++) {
        var cur = limbs[i + j] + x.a[i] * y.a[j] + carry;
        limbs[i + j] = cur % BN_BASE;
        carry = Math.floor(cur / BN_BASE);
      }
      var k = i + y.a.length;
      while (carry > 0) {
        var c2 = limbs[k] + carry;
        limbs[k] = c2 % BN_BASE;
        carry = Math.floor(c2 / BN_BASE);
        k++;
      }
    }
    return bnNorm(x.s * y.s, limbs);
  }
  function bnBitLen(x) {
    if (x.s === 0) return 0;
    var top = x.a[x.a.length - 1], bits = 0;
    while (top > 0) { bits++; top = Math.floor(top / 2); }
    return (x.a.length - 1) * 26 + bits;
  }
  function bnTestBit(x, i) {
    var limb = Math.floor(i / 26);
    if (limb >= x.a.length) return 0;
    return Math.floor(x.a[limb] / Math.pow(2, i % 26)) % 2;
  }
  function bnShl1(x) { // |x| 左移一位，符号保留
    if (x.s === 0) return bnZero();
    var limbs = [], carry = 0;
    for (var i = 0; i < x.a.length; i++) {
      var cur = x.a[i] * 2 + carry;
      limbs.push(cur % BN_BASE);
      carry = Math.floor(cur / BN_BASE);
    }
    if (carry) limbs.push(carry);
    return bnNorm(x.s, limbs);
  }
  function bnDivModAbs(x, y) { // y 非零，返回 [商, 余] 均为非负
    if (bnCmpAbs(x, y) < 0) return [bnZero(), bnNorm(1, x.a.slice())];
    var q = bnZero(), r = bnZero();
    for (var i = bnBitLen(x) - 1; i >= 0; i--) {
      r = bnShl1(r);
      if (bnTestBit(x, i)) r = bnAddSmall(r, 1);
      q = bnShl1(q);
      if (bnCmpAbs(r, y) >= 0) {
        r = bnSubAbs(r, y, 1);
        q = bnAddSmall(q, 1);
      }
    }
    return [q, r];
  }
  function bnDivMod(x, y) {
    if (y.s === 0) throw new Error('大整数除以零');
    var dm = bnDivModAbs(bnNorm(1, x.a.slice()), bnNorm(1, y.a.slice()));
    var q = dm[0], r = dm[1];
    if (q.s !== 0) q.s = x.s * y.s;
    if (r.s !== 0) r.s = x.s; // 与 BigInt % 同号（被除数符号）
    return [q, r];
  }
  function bnToString(x, radix) {
    radix = radix || 10;
    if (x.s === 0) return '0';
    var digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    var cur = bnNorm(1, x.a.slice()), out = '';
    var divisor = bnFromNumber(radix);
    while (cur.s !== 0) {
      var dm = bnDivModAbs(cur, divisor);
      out = digits.charAt(dm[1].a[0] || 0) + out;
      cur = dm[0];
    }
    return (x.s < 0 ? '-' : '') + out;
  }
  function bnToNumber(x) { return Number(bnToString(x, 10)); }
  function bnModPow(base, exp, mod) {
    if (mod.s <= 0) throw new Error('模数不正确');
    var result = bnFromNumber(1);
    var b = bnDivMod(base, mod)[1];
    if (b.s < 0) b = bnAdd(b, mod);
    var bits = bnBitLen(exp);
    for (var i = bits - 1; i >= 0; i--) {
      result = bnDivMod(bnMul(result, result), mod)[1];
      if (bnTestBit(exp, i)) result = bnDivMod(bnMul(result, b), mod)[1];
    }
    return result;
  }
  var BN = {
    fromNumber: bnFromNumber, fromString: bnFromString,
    fromBytes: bnFromBytes, cmp: bnCmp, add: bnAdd, sub: bnSub,
    mul: bnMul, divMod: bnDivMod, neg: bnNeg,
    toString: bnToString, toNumber: bnToNumber, modPow: bnModPow,
    zero: bnZero, one: function () { return bnFromNumber(1); }
  };

  // ---------- big-integer（纯 JS 大整数包装子集） ----------
  function bigIntModule(value) {
    var v;
    if (value && value._isBigInt) v = value._v;
    else if (value && typeof value === 'object' && Array.isArray(value.a)) v = value;
    else if (typeof value === 'number') v = bnFromNumber(value);
    else v = bnFromString(String(value === undefined ? 0 : value).trim() || '0');
    function wrap(x) { return bigIntModule(x); }
    return {
      _isBigInt: true, _v: v,
      toString: function (radix) { return bnToString(v, radix || 10); },
      valueOf: function () { return bnToNumber(v); },
      toJSNumber: function () { return bnToNumber(v); },
      add: function (o) { return wrap(bnAdd(v, bigIntModule(o)._v)); },
      subtract: function (o) { return wrap(bnSub(v, bigIntModule(o)._v)); },
      multiply: function (o) { return wrap(bnMul(v, bigIntModule(o)._v)); },
      divide: function (o) { return wrap(bnDivMod(v, bigIntModule(o)._v)[0]); },
      mod: function (o) { return wrap(bnDivMod(v, bigIntModule(o)._v)[1]); },
      pow: function (o) {
        var e = bigIntModule(o)._v;
        if (e.s < 0) throw new Error('大整数负指数不支持');
        var result = bnFromNumber(1), base = v;
        var bits = bnBitLen(e);
        for (var i = bits - 1; i >= 0; i--) {
          result = bnMul(result, result);
          if (bnTestBit(e, i)) result = bnMul(result, base);
        }
        return wrap(result);
      },
      compare: function (o) { return bnCmp(v, bigIntModule(o)._v); },
      equals: function (o) { return bnCmp(v, bigIntModule(o)._v) === 0; },
      isZero: function () { return v.s === 0; },
      abs: function () { return wrap(bnNorm(1, v.a.slice())); },
      negate: function () { return wrap(bnNeg(v)); }
    };
  }
  bigIntModule.zero = bigIntModule(0);
  bigIntModule.one = bigIntModule(1);

  // ---------- crypto-js 子集 ----------
  function WordArray(words, sigBytes) {
    this.words = words || [];
    this.sigBytes = sigBytes === undefined ? this.words.length * 4 : sigBytes;
  }
  WordArray.prototype.toString = function (encoder) {
    return (encoder || HexEnc).stringify(this);
  };
  WordArray.prototype.concat = function (other) {
    var bytes = wordArrayToBytes(this).concat(wordArrayToBytes(other));
    var wa = bytesToWordArray(bytes);
    this.words = wa.words; this.sigBytes = wa.sigBytes;
    return this;
  };
  WordArray.prototype.clamp = function () {
    this.words.length = Math.ceil(this.sigBytes / 4);
    var excess = this.words.length * 4 - this.sigBytes;
    if (excess > 0) this.words[this.words.length - 1] &= 0xffffffff << (excess * 8);
    return this;
  };
  WordArray.prototype.clone = function () { return new WordArray(this.words.slice(), this.sigBytes); };
  function bytesToWordArray(bytes) {
    var words = [];
    for (var i = 0; i < bytes.length; i++) {
      words[i >> 2] = (words[i >> 2] || 0) | (bytes[i] << (24 - (i % 4) * 8));
    }
    return new WordArray(words.map(function (w) { return w | 0; }), bytes.length);
  }
  function wordArrayToBytes(wa) {
    var bytes = [];
    for (var i = 0; i < wa.sigBytes; i++) {
      bytes.push((wa.words[i >> 2] >>> (24 - (i % 4) * 8)) & 0xff);
    }
    return bytes;
  }
  function toWordArray(input) {
    if (input instanceof WordArray) return input;
    if (typeof input === 'string') return bytesToWordArray(utf8Encode(input));
    if (input instanceof Uint8Array) return bytesToWordArray(Array.from(input));
    if (Array.isArray(input)) return bytesToWordArray(input);
    return bytesToWordArray(utf8Encode(String(input)));
  }
  var HexEnc = {
    parse: function (s) { return bytesToWordArray(hexToBytes(s)); },
    stringify: function (wa) { return bytesToHex(wordArrayToBytes(wa)); }
  };
  var Utf8Enc = {
    parse: function (s) { return bytesToWordArray(utf8Encode(String(s))); },
    stringify: function (wa) { return utf8Decode(wordArrayToBytes(wa)); }
  };
  var Base64Enc = {
    parse: function (s) { return bytesToWordArray(base64ToBytes(s)); },
    stringify: function (wa) { return bytesToBase64(wordArrayToBytes(wa)); }
  };
  var Base64urlEnc = {
    parse: function (s) { return bytesToWordArray(base64ToBytes(String(s).replace(/-/g, '+').replace(/_/g, '/'))); },
    stringify: function (wa) {
      return bytesToBase64(wordArrayToBytes(wa)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    }
  };
  var Latin1Enc = {
    parse: function (s) {
      var bytes = []; for (var i = 0; i < s.length; i++) bytes.push(s.charCodeAt(i) & 0xff);
      return bytesToWordArray(bytes);
    },
    stringify: function (wa) {
      return wordArrayToBytes(wa).map(function (b) { return String.fromCharCode(b); }).join('');
    }
  };

  function rotl(x, n) { return (x << n) | (x >>> (32 - n)); }
  function rotr(x, n) { return (x >>> n) | (x << (32 - n)); }

  function md5Bytes(input) {
    var bytes = input.slice();
    var bitLen = bytes.length * 8;
    bytes.push(0x80);
    while (bytes.length % 64 !== 56) bytes.push(0);
    for (var i = 0; i < 8; i++) bytes.push(Math.floor(bitLen / Math.pow(2, i * 8)) & 0xff);
    var S = [];
    [[7,12,17,22],[5,9,14,20],[4,11,16,23],[6,10,15,21]].forEach(function (row) {
      for (var r = 0; r < 4; r++) S.push.apply(S, row);
    });
    var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
    for (var chunk = 0; chunk < bytes.length; chunk += 64) {
      var M = [];
      for (var j = 0; j < 16; j++) {
        M[j] = bytes[chunk + j * 4] | (bytes[chunk + j * 4 + 1] << 8) |
          (bytes[chunk + j * 4 + 2] << 16) | (bytes[chunk + j * 4 + 3] << 24);
      }
      var A = a0, B = b0, C = c0, D = d0;
      for (var i2 = 0; i2 < 64; i2++) {
        var F, gg;
        if (i2 < 16) { F = (B & C) | (~B & D); gg = i2; }
        else if (i2 < 32) { F = (D & B) | (~D & C); gg = (5 * i2 + 1) % 16; }
        else if (i2 < 48) { F = B ^ C ^ D; gg = (3 * i2 + 5) % 16; }
        else { F = C ^ (B | ~D); gg = (7 * i2) % 16; }
        var K = Math.floor(Math.abs(Math.sin(i2 + 1)) * 4294967296);
        var tmp = D; D = C; C = B;
        B = (B + rotl((A + F + K + M[gg]) | 0, S[i2])) | 0;
        A = tmp;
      }
      a0 = (a0 + A) | 0; b0 = (b0 + B) | 0; c0 = (c0 + C) | 0; d0 = (d0 + D) | 0;
    }
    var out = [];
    [a0, b0, c0, d0].forEach(function (w) {
      for (var i3 = 0; i3 < 4; i3++) out.push((w >>> (i3 * 8)) & 0xff);
    });
    return out;
  }
  function sha1Bytes(input) {
    var bytes = input.slice();
    var bitLen = bytes.length * 8;
    bytes.push(0x80);
    while (bytes.length % 64 !== 56) bytes.push(0);
    for (var i = 7; i >= 0; i--) bytes.push(Math.floor(bitLen / Math.pow(2, i * 8)) & 0xff);
    var h = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0];
    for (var chunk = 0; chunk < bytes.length; chunk += 64) {
      var w = [];
      for (var j = 0; j < 16; j++) {
        w[j] = (bytes[chunk + j * 4] << 24) | (bytes[chunk + j * 4 + 1] << 16) |
          (bytes[chunk + j * 4 + 2] << 8) | bytes[chunk + j * 4 + 3];
      }
      for (var t = 16; t < 80; t++) w[t] = rotl(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1);
      var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
      for (var t2 = 0; t2 < 80; t2++) {
        var f, k;
        if (t2 < 20) { f = (b & c) | (~b & d); k = 0x5a827999; }
        else if (t2 < 40) { f = b ^ c ^ d; k = 0x6ed9eba1; }
        else if (t2 < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc; }
        else { f = b ^ c ^ d; k = 0xca62c1d6; }
        var tmp = (rotl(a, 5) + f + e + k + w[t2]) | 0;
        e = d; d = c; c = rotl(b, 30); b = a; a = tmp;
      }
      h = [(h[0] + a) | 0, (h[1] + b) | 0, (h[2] + c) | 0, (h[3] + d) | 0, (h[4] + e) | 0];
    }
    var out = [];
    h.forEach(function (word) {
      for (var i2 = 3; i2 >= 0; i2--) out.push((word >>> (i2 * 8)) & 0xff);
    });
    return out;
  }
  function sha256Bytes(input) {
    var primes = [];
    for (var n = 2; primes.length < 64; n++) {
      var isPrime = true;
      for (var p = 2; p * p <= n; p++) if (n % p === 0) { isPrime = false; break; }
      if (isPrime) primes.push(n);
    }
    var K = primes.map(function (p) {
      var cbrt = Math.cbrt(p);
      return Math.floor((cbrt - Math.floor(cbrt)) * 4294967296) | 0;
    });
    var H = primes.slice(0, 8).map(function (p) {
      var sqrt = Math.sqrt(p);
      return Math.floor((sqrt - Math.floor(sqrt)) * 4294967296) | 0;
    });
    var bytes = input.slice();
    var bitLen = bytes.length * 8;
    bytes.push(0x80);
    while (bytes.length % 64 !== 56) bytes.push(0);
    for (var i = 7; i >= 0; i--) bytes.push(Math.floor(bitLen / Math.pow(2, i * 8)) & 0xff);
    for (var chunk = 0; chunk < bytes.length; chunk += 64) {
      var w = [];
      for (var j = 0; j < 16; j++) {
        w[j] = (bytes[chunk + j * 4] << 24) | (bytes[chunk + j * 4 + 1] << 16) |
          (bytes[chunk + j * 4 + 2] << 8) | bytes[chunk + j * 4 + 3];
      }
      for (var t = 16; t < 64; t++) {
        var s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >>> 3);
        var s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >>> 10);
        w[t] = (w[t - 16] + s0 + w[t - 7] + s1) | 0;
      }
      var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], gg = H[6], h = H[7];
      for (var t2 = 0; t2 < 64; t2++) {
        var S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        var ch = (e & f) ^ (~e & gg);
        var temp1 = (h + S1 + ch + K[t2] + w[t2]) | 0;
        var S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        var maj = (a & b) ^ (a & c) ^ (b & c);
        var temp2 = (S0 + maj) | 0;
        h = gg; gg = f; f = e; e = (d + temp1) | 0;
        d = c; c = b; b = a; a = (temp1 + temp2) | 0;
      }
      H = [(H[0] + a) | 0, (H[1] + b) | 0, (H[2] + c) | 0, (H[3] + d) | 0,
           (H[4] + e) | 0, (H[5] + f) | 0, (H[6] + gg) | 0, (H[7] + h) | 0];
    }
    var out = [];
    H.forEach(function (word) {
      for (var i2 = 3; i2 >= 0; i2--) out.push((word >>> (i2 * 8)) & 0xff);
    });
    return out;
  }
  function hashFn(bytesFn) {
    return function (input) { return bytesToWordArray(bytesFn(wordArrayToBytes(toWordArray(input)))); };
  }
  function hmacFn(bytesFn) {
    return function (message, key) {
      var keyBytes = wordArrayToBytes(toWordArray(key));
      if (keyBytes.length > 64) keyBytes = bytesFn(keyBytes);
      while (keyBytes.length < 64) keyBytes.push(0);
      var ipad = keyBytes.map(function (b) { return b ^ 0x36; });
      var opad = keyBytes.map(function (b) { return b ^ 0x5c; });
      var inner = bytesFn(ipad.concat(wordArrayToBytes(toWordArray(message))));
      return bytesToWordArray(bytesFn(opad.concat(inner)));
    };
  }

  // AES：S 盒由 GF(2^8) 求逆 + 仿射变换生成，不抄表。
  var aesSbox = null, aesInvSbox = null;
  function gfMul(a, b) {
    var r = 0;
    while (b) {
      if (b & 1) r ^= a;
      a = (a << 1) ^ ((a & 0x80) ? 0x11b : 0);
      b >>= 1;
    }
    return r & 0xff;
  }
  function buildSbox() {
    aesSbox = new Array(256); aesInvSbox = new Array(256);
    for (var i = 0; i < 256; i++) {
      var inv = 0;
      if (i !== 0) {
        inv = 1;
        for (var e = 0; e < 254; e++) inv = gfMul(inv, i);
      }
      var s = inv ^ rotl8(inv, 1) ^ rotl8(inv, 2) ^ rotl8(inv, 3) ^ rotl8(inv, 4) ^ 0x63;
      aesSbox[i] = s & 0xff;
      aesInvSbox[s & 0xff] = i;
    }
    function rotl8(x, n) { return ((x << n) | (x >>> (8 - n))) & 0xff; }
  }
  function aesKeyExpand(keyBytes) {
    if (!aesSbox) buildSbox();
    var Nk = keyBytes.length / 4;
    var Nr = Nk + 6;
    var w = keyBytes.slice();
    var rcon = 1;
    for (var i = Nk; i < 4 * (Nr + 1); i++) {
      var temp = w.slice((i - 1) * 4, i * 4);
      if (i % Nk === 0) {
        temp = [aesSbox[temp[1]] ^ rcon, aesSbox[temp[2]], aesSbox[temp[3]], aesSbox[temp[0]]];
        rcon = gfMul(rcon, 2);
      } else if (Nk > 6 && i % Nk === 4) {
        temp = temp.map(function (b) { return aesSbox[b]; });
      }
      for (var j = 0; j < 4; j++) w.push(w[(i - Nk) * 4 + j] ^ temp[j]);
    }
    return { roundKeys: w, Nr: Nr };
  }
  function aesBlock(block, expanded, decrypt) {
    var s = block.slice();
    var Nr = expanded.Nr, rk = expanded.roundKeys;
    function addRoundKey(round) {
      for (var i = 0; i < 16; i++) s[i] ^= rk[round * 16 + i];
    }
    function subBytes(inv) {
      for (var i = 0; i < 16; i++) s[i] = inv ? aesInvSbox[s[i]] : aesSbox[s[i]];
    }
    function shiftRows(inv) {
      var t = s.slice();
      for (var r = 0; r < 4; r++) {
        for (var c = 0; c < 4; c++) {
          var src = inv ? (c - r + 4) % 4 : (c + r) % 4;
          s[r + 4 * c] = t[r + 4 * src];
        }
      }
    }
    function mixColumns(inv) {
      for (var c = 0; c < 4; c++) {
        var a = s.slice(4 * c, 4 * c + 4);
        if (!inv) {
          s[4 * c] = gfMul(a[0], 2) ^ gfMul(a[1], 3) ^ a[2] ^ a[3];
          s[4 * c + 1] = a[0] ^ gfMul(a[1], 2) ^ gfMul(a[2], 3) ^ a[3];
          s[4 * c + 2] = a[0] ^ a[1] ^ gfMul(a[2], 2) ^ gfMul(a[3], 3);
          s[4 * c + 3] = gfMul(a[0], 3) ^ a[1] ^ a[2] ^ gfMul(a[3], 2);
        } else {
          s[4 * c] = gfMul(a[0], 14) ^ gfMul(a[1], 11) ^ gfMul(a[2], 13) ^ gfMul(a[3], 9);
          s[4 * c + 1] = gfMul(a[0], 9) ^ gfMul(a[1], 14) ^ gfMul(a[2], 11) ^ gfMul(a[3], 13);
          s[4 * c + 2] = gfMul(a[0], 13) ^ gfMul(a[1], 9) ^ gfMul(a[2], 14) ^ gfMul(a[3], 11);
          s[4 * c + 3] = gfMul(a[0], 11) ^ gfMul(a[1], 13) ^ gfMul(a[2], 9) ^ gfMul(a[3], 14);
        }
      }
    }
    if (!decrypt) {
      addRoundKey(0);
      for (var round = 1; round < Nr; round++) {
        subBytes(false); shiftRows(false); mixColumns(false); addRoundKey(round);
      }
      subBytes(false); shiftRows(false); addRoundKey(Nr);
    } else {
      addRoundKey(Nr);
      for (var round2 = Nr - 1; round2 >= 1; round2--) {
        shiftRows(true); subBytes(true); addRoundKey(round2); mixColumns(true);
      }
      shiftRows(true); subBytes(true); addRoundKey(0);
    }
    return s;
  }
  function evpBytesToKey(passwordBytes, salt, keyLen, ivLen) {
    var out = [], prev = [];
    while (out.length < keyLen + ivLen) {
      prev = md5Bytes(prev.concat(passwordBytes).concat(salt));
      out = out.concat(prev);
    }
    return { key: out.slice(0, keyLen), iv: out.slice(keyLen, keyLen + ivLen) };
  }
  function aesCrypt(message, key, cfg, decrypt) {
    cfg = cfg || {};
    var mode = cfg.mode || 'CBC';
    var modeName = typeof mode === 'string' ? mode : (mode && mode._name) || 'CBC';
    var padding = cfg.padding || 'Pkcs7';
    var padName = typeof padding === 'string' ? padding : (padding && padding._name) || 'Pkcs7';
    var keyBytes, ivBytes = cfg.iv ? wordArrayToBytes(toWordArray(cfg.iv)) : null;
    var salt = null;
    var dataBytes;
    if (typeof key === 'string') {
      // 口令模式：OpenSSL Salted__ 格式（crypto-js 默认）
      if (decrypt) {
        var raw = typeof message === 'string' ? base64ToBytes(message) : wordArrayToBytes(toWordArray(message));
        if (utf8Decode(raw.slice(0, 8)) === 'Salted__') {
          salt = raw.slice(8, 16);
          dataBytes = raw.slice(16);
        } else dataBytes = raw;
      } else {
        salt = secureRandomBytes(8);
        dataBytes = wordArrayToBytes(toWordArray(message));
      }
      var derived = evpBytesToKey(utf8Encode(key), salt || [], 32, 16);
      keyBytes = derived.key;
      if (!ivBytes) ivBytes = derived.iv;
    } else {
      keyBytes = wordArrayToBytes(toWordArray(key));
      dataBytes = decrypt && typeof message === 'string'
        ? base64ToBytes(message)
        : wordArrayToBytes(toWordArray(message && message.ciphertext ? message.ciphertext : message));
    }
    if (![16, 24, 32].includes(keyBytes.length)) {
      throw new Error('AES 密钥长度不支持：' + keyBytes.length + ' 字节');
    }
    if (modeName === 'CBC' && !ivBytes) ivBytes = new Array(16).fill(0);
    var expanded = aesKeyExpand(keyBytes);
    var out = [];
    if (!decrypt) {
      var padded = dataBytes.slice();
      if (padName === 'Pkcs7') {
        var padLen = 16 - (padded.length % 16);
        for (var p = 0; p < padLen; p++) padded.push(padLen);
      } else if (padName === 'ZeroPadding') {
        while (padded.length % 16) padded.push(0);
      }
      var prev = ivBytes;
      for (var off = 0; off < padded.length; off += 16) {
        var block = padded.slice(off, off + 16);
        while (block.length < 16) block.push(0);
        if (modeName === 'CBC') block = block.map(function (b, idx) { return b ^ prev[idx]; });
        var enc = aesBlock(block, expanded, false);
        out = out.concat(enc);
        prev = enc;
      }
      var cipherWa = bytesToWordArray(out);
      return {
        ciphertext: cipherWa,
        salt: salt ? bytesToWordArray(salt) : undefined,
        toString: function () {
          if (salt) {
            return bytesToBase64(utf8Encode('Salted__').concat(salt).concat(out));
          }
          return bytesToBase64(out);
        }
      };
    }
    var prevD = ivBytes;
    for (var off2 = 0; off2 < dataBytes.length; off2 += 16) {
      var blockD = dataBytes.slice(off2, off2 + 16);
      while (blockD.length < 16) blockD.push(0);
      var dec = aesBlock(blockD, expanded, true);
      if (modeName === 'CBC') dec = dec.map(function (b, idx) { return b ^ prevD[idx]; });
      out = out.concat(dec);
      prevD = blockD;
    }
    if (padName === 'Pkcs7' && out.length) {
      var pad = out[out.length - 1];
      if (pad > 0 && pad <= 16) out = out.slice(0, out.length - pad);
    } else if (padName === 'ZeroPadding') {
      while (out.length && out[out.length - 1] === 0) out.pop();
    }
    return bytesToWordArray(out);
  }
  function rc4Crypt(message, key) {
    var keyBytes = wordArrayToBytes(toWordArray(key));
    var data = wordArrayToBytes(toWordArray(message && message.ciphertext ? message.ciphertext : message));
    var S = [];
    for (var i = 0; i < 256; i++) S[i] = i;
    var j = 0;
    for (var i2 = 0; i2 < 256; i2++) {
      j = (j + S[i2] + keyBytes[i2 % keyBytes.length]) & 0xff;
      var tmp = S[i2]; S[i2] = S[j]; S[j] = tmp;
    }
    var a = 0, b = 0, out = [];
    data.forEach(function (byte) {
      a = (a + 1) & 0xff; b = (b + S[a]) & 0xff;
      var t = S[a]; S[a] = S[b]; S[b] = t;
      out.push(byte ^ S[(S[a] + S[b]) & 0xff]);
    });
    return out;
  }
  function unsupportedCrypto(name) {
    return function () { throw new Error('当前版本音源沙箱不支持 CryptoJS.' + name); };
  }
  var CryptoJS = {
    enc: { Utf8: Utf8Enc, Hex: HexEnc, Base64: Base64Enc, Base64url: Base64urlEnc, Latin1: Latin1Enc },
    lib: {
      WordArray: {
        create: function (words, sigBytes) {
          if (Array.isArray(words) && words.length && words[0] > 255) return new WordArray(words, sigBytes);
          return bytesToWordArray(words || []);
        },
        random: function (n) {
          return bytesToWordArray(secureRandomBytes(Math.max(0, n | 0)));
        }
      }
    },
    MD5: hashFn(md5Bytes),
    SHA1: hashFn(sha1Bytes),
    SHA256: hashFn(sha256Bytes),
    SHA224: unsupportedCrypto('SHA224'),
    SHA384: unsupportedCrypto('SHA384'),
    SHA512: unsupportedCrypto('SHA512'),
    HmacMD5: hmacFn(md5Bytes),
    HmacSHA1: hmacFn(sha1Bytes),
    HmacSHA256: hmacFn(sha256Bytes),
    HmacSHA512: unsupportedCrypto('HmacSHA512'),
    AES: {
      encrypt: function (msg, key, cfg) { return aesCrypt(msg, key, cfg, false); },
      decrypt: function (msg, key, cfg) { return aesCrypt(msg, key, cfg, true); }
    },
    RC4: {
      encrypt: function (msg, key) {
        var out = rc4Crypt(msg, key);
        return { ciphertext: bytesToWordArray(out), toString: function () { return bytesToBase64(out); } };
      },
      decrypt: function (msg, key) {
        var input = typeof msg === 'string' ? bytesToWordArray(base64ToBytes(msg)) : msg;
        return bytesToWordArray(rc4Crypt(input, key));
      }
    },
    DES: { encrypt: unsupportedCrypto('DES'), decrypt: unsupportedCrypto('DES') },
    TripleDES: { encrypt: unsupportedCrypto('TripleDES'), decrypt: unsupportedCrypto('TripleDES') },
    mode: { CBC: { _name: 'CBC' }, ECB: { _name: 'ECB' }, CFB: { _name: 'CFB' }, OFB: { _name: 'OFB' }, CTR: { _name: 'CTR' } },
    pad: {
      Pkcs7: { _name: 'Pkcs7' }, ZeroPadding: { _name: 'ZeroPadding' },
      NoPadding: { _name: 'NoPadding' }, AnsiX923: { _name: 'AnsiX923' }, Iso10126: { _name: 'Iso10126' }
    },
    format: { OpenSSL: {}, Hex: {} },
    PBKDF2: function (password, salt, cfg) {
      cfg = cfg || {};
      var keySize = (cfg.keySize || 4) * 4;
      var iterations = cfg.iterations || 1;
      var hasher = cfg.hasher === CryptoJS.algo.SHA256 ? sha256Bytes : sha1Bytes;
      var passBytes = wordArrayToBytes(toWordArray(password));
      var saltBytes = wordArrayToBytes(toWordArray(salt));
      var out = [], blockIndex = 1;
      while (out.length < keySize) {
        var idx = [(blockIndex >>> 24) & 0xff, (blockIndex >>> 16) & 0xff, (blockIndex >>> 8) & 0xff, blockIndex & 0xff];
        var u = wordArrayToBytes(hmacFn(hasher)(bytesToWordArray(saltBytes.concat(idx)), bytesToWordArray(passBytes)));
        var t = u.slice();
        for (var i = 1; i < iterations; i++) {
          u = wordArrayToBytes(hmacFn(hasher)(bytesToWordArray(u), bytesToWordArray(passBytes)));
          for (var j = 0; j < t.length; j++) t[j] ^= u[j];
        }
        out = out.concat(t);
        blockIndex++;
      }
      return bytesToWordArray(out.slice(0, keySize));
    },
    algo: {}
  };
  CryptoJS.algo = { MD5: {}, SHA1: {}, SHA256: {}, Hmac: {} };

  // ---------- axios ----------
  function makeAxios(defaults) {
    defaults = defaults || {};
    async function request(config) {
      if (typeof config === 'string') config = { url: config };
      config = Object.assign({}, defaults, config || {});
      var url = config.url || '';
      if (config.baseURL && !/^https?:\/\//.test(url)) {
        url = config.baseURL.replace(/\/$/, '') + '/' + url.replace(/^\//, '');
      }
      url = buildUrl(url, config.params);
      var headers = Object.assign({}, defaults.headers || {}, config.headers || {});
      var body = prepareBody(config.data, headers);
      var resp = await hostHttp({
        method: (config.method || 'get').toUpperCase(),
        url: url,
        headers: headers,
        body: body === undefined ? null : body,
        responseType: config.responseType || null,
        timeout: config.timeout || null
      });
      var data = resp.data;
      if (config.responseType === 'arraybuffer' && resp.dataBase64) {
        data = new Uint8Array(base64ToBytes(resp.dataBase64)).buffer;
      }
      var response = {
        data: data, status: resp.status, statusText: resp.statusText || '',
        headers: resp.headers || {}, config: config, request: {}
      };
      var validate = config.validateStatus || function (s) { return s >= 200 && s < 300; };
      if (!validate(resp.status)) {
        var err = new Error('Request failed with status code ' + resp.status);
        err.response = response; err.config = config; err.isAxiosError = true;
        throw err;
      }
      return response;
    }
    function instance(configOrUrl, config) {
      if (typeof configOrUrl === 'string') return request(Object.assign({}, config, { url: configOrUrl }));
      return request(configOrUrl);
    }
    ['get', 'delete', 'head', 'options'].forEach(function (m) {
      instance[m] = function (url, config) { return request(Object.assign({}, config, { method: m, url: url })); };
    });
    ['post', 'put', 'patch'].forEach(function (m) {
      instance[m] = function (url, data, config) {
        return request(Object.assign({}, config, { method: m, url: url, data: data }));
      };
    });
    instance.request = request;
    instance.create = function (cfg) { return makeAxios(Object.assign({}, defaults, cfg || {})); };
    instance.defaults = defaults;
    instance.interceptors = {
      request: { use: function () { return 0; }, eject: function () {} },
      response: { use: function () { return 0; }, eject: function () {} }
    };
    instance.all = function (ps) { return Promise.all(ps); };
    instance.spread = function (fn) { return function (arr) { return fn.apply(null, arr); }; };
    instance.isAxiosError = function (e) { return !!(e && e.isAxiosError); };
    instance.CancelToken = function () {};
    return instance;
  }
  var axiosModule = makeAxios({ headers: {} });
  // 有些插件不写 require、直接用全局 axios：与 require
  // 给的是同一实例，缺了它导入成功但搜索恒空。
  g.axios = axiosModule;

  // ---------- fetch ----------
  g.fetch = async function (url, opts) {
    opts = opts || {};
    var headers = {};
    if (opts.headers) {
      if (typeof opts.headers.forEach === 'function' && !Array.isArray(opts.headers)) {
        opts.headers.forEach(function (v, k) { headers[k] = v; });
      } else if (Array.isArray(opts.headers)) {
        opts.headers.forEach(function (p) { headers[p[0]] = p[1]; });
      } else Object.assign(headers, opts.headers);
    }
    var body = prepareBody(opts.body, headers);
    var resp = await hostHttp({
      method: (opts.method || 'GET').toUpperCase(),
      url: String(url),
      headers: headers,
      body: body === undefined ? null : body,
      responseType: null,
      timeout: null
    });
    var text = resp.dataText !== undefined && resp.dataText !== null
      ? resp.dataText
      : (typeof resp.data === 'string' ? resp.data : JSON.stringify(resp.data));
    var respHeaders = resp.headers || {};
    return {
      ok: resp.status >= 200 && resp.status < 300,
      status: resp.status,
      statusText: resp.statusText || '',
      url: String(url),
      headers: {
        get: function (name) {
          var lower = String(name).toLowerCase();
          for (var k in respHeaders) if (k.toLowerCase() === lower) return respHeaders[k];
          return null;
        },
        has: function (name) { return this.get(name) !== null; },
        forEach: function (fn) { for (var k in respHeaders) fn(respHeaders[k], k); }
      },
      text: async function () { return text; },
      json: async function () { return typeof resp.data === 'string' ? JSON.parse(resp.data) : resp.data; },
      arrayBuffer: async function () {
        return new Uint8Array(resp.dataBase64 ? base64ToBytes(resp.dataBase64) : utf8Encode(text)).buffer;
      },
      clone: function () { return this; }
    };
  };

  // ---------- require 白名单 ----------
  var modules = {
    'axios': axiosModule,
    'qs': qsModule,
    'he': heModule,
    'dayjs': dayjsModule,
    'big-integer': bigIntModule,
    'crypto-js': CryptoJS
  };
  g.require = function (name) {
    if (Object.prototype.hasOwnProperty.call(modules, name)) return modules[name];
    if (name === 'cheerio' || name === 'webdav') {
      throw new Error('当前版本音源沙箱不支持 ' + name + '，该音源暂时无法使用');
    }
    throw new Error('音源沙箱不提供模块：' + name);
  };

  // ---------- 宿主调用桥 ----------
  g.__ql_probe = function () {
    var p = g.__ql_plugin || {};
    var methods = ['search', 'getMediaSource', 'getLyric', 'getMusicSheetInfo',
      'importMusicSheet', 'importMusicItem', 'getTopLists', 'getTopListDetail',
      'getRecommendSheetTags', 'getRecommendSheetsByTag', 'getAlbumInfo',
      'getArtistWorks', 'getMusicInfo'];
    return JSON.stringify({
      platform: p.platform || null,
      version: p.version || '',
      author: p.author || '',
      description: p.description || '',
      srcUrl: p.srcUrl || '',
      supportedSearchType: p.supportedSearchType || [],
      userVariables: p.userVariables || [],
      methods: methods.filter(function (m) { return typeof p[m] === 'function'; })
    });
  };
  // 落雪垫片（lx_shims.dart）复用的内部工具：同一沙箱口径，
  // 不另抄一份加密/编码实现。只给宿主垫片用，插件代码
  // 本来就在同一 runtime 里，这不扩大隔离边界。
  g.__ql_internal = {
    utf8Encode: utf8Encode,
    utf8Decode: utf8Decode,
    bytesToBase64: bytesToBase64,
    base64ToBytes: base64ToBytes,
    bytesToHex: bytesToHex,
    hexToBytes: hexToBytes,
    QBuffer: QBuffer,
    BufferShim: BufferShim,
    hostHttp: hostHttp,
    qsStringify: qsStringify,
    md5Bytes: md5Bytes,
    secureRandomBytes: secureRandomBytes,
    aesKeyExpand: aesKeyExpand,
    aesBlock: aesBlock,
    BN: BN
  };

  g.__ql_call = async function (name, argsJson) {
    try {
      var p = g.__ql_plugin || {};
      if (typeof p[name] !== 'function') {
        return JSON.stringify({ ok: false, error: '该音源不支持 ' + name });
      }
      var args = JSON.parse(argsJson);
      var result = await p[name].apply(p, args);
      return JSON.stringify({
        ok: true,
        data: result === undefined ? null : result
      }, function (k, v) { return typeof v === 'bigint' ? v.toString() : v; });
    } catch (e) {
      return JSON.stringify({
        ok: false,
        error: String((e && e.message) || e || '音源调用失败')
      });
    }
  };
})();
''';
