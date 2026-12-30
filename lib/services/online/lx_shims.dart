/// 落雪（LX）自定义源垫片：在 MusicFree 沙箱 shim 之上
/// 注入 globalThis.lx（EVENT_NAMES / request / on / send /
/// utils），与官方移动版协议对齐。网络只走宿主代发
/// （__ql_http 拦局域网），zlib 走宿主 __ql_zlib，
/// require 仍是原白名单，插件碰不到文件系统。
///
/// utils.crypto：md5 / aesEncrypt（aes-128/192/256 的
/// cbc/ecb，PKCS7 填充，Node createCipheriv 口径）/
/// rsaEncrypt（PEM 公钥，RSA_NO_PADDING 左填充零到
/// 模数字节数，1024 位密钥即 128 字节）/ randomBytes
/// （宿主安全种子播种）。不支持的模式/格式明确抛错。
const String lxShimJs = r'''
(function () {
  'use strict';
  var g = globalThis;
  var internal = g.__ql_internal;
  if (!internal) throw new Error('音源沙箱内部工具未就绪');
  if (typeof g.window === 'undefined') g.window = g;

  var state = { inited: null, updateAlert: null, handlers: {} };
  g.__ql_lx_state = state;

  function toBytes(input) {
    if (input === null || input === undefined) return [];
    if (typeof input === 'string') return internal.utf8Encode(input);
    if (input instanceof Uint8Array) return Array.from(input);
    if (Array.isArray(input)) return input.slice();
    if (input instanceof ArrayBuffer) return Array.from(new Uint8Array(input));
    if (ArrayBuffer.isView(input)) {
      return Array.from(new Uint8Array(input.buffer, input.byteOffset, input.byteLength));
    }
    return internal.utf8Encode(String(input));
  }

  // ---------- utils.crypto ----------
  function md5(str) {
    return internal.bytesToHex(internal.md5Bytes(internal.utf8Encode(String(str))));
  }
  function randomBytes(size) {
    var n = Math.max(0, Math.min(1024 * 1024, size | 0));
    var bytes = [];
    for (var i = 0; i < n; i++) bytes.push(Math.floor(Math.random() * 256));
    return internal.QBuffer(bytes);
  }
  function aesEncrypt(buffer, mode, key, iv) {
    var m = /^aes-(128|192|256)-(cbc|ecb)$/i.exec(String(mode || ''));
    if (!m) throw new Error('不支持的 AES 模式：' + mode);
    var keyBytes = toBytes(key);
    var expectedKeyLen = parseInt(m[1], 10) / 8;
    if (keyBytes.length !== expectedKeyLen) {
      throw new Error('AES 密钥长度应为 ' + expectedKeyLen + ' 字节，实际 ' + keyBytes.length);
    }
    var isCbc = m[2].toLowerCase() === 'cbc';
    var ivBytes = toBytes(iv);
    if (isCbc) {
      if (ivBytes.length === 0) ivBytes = new Array(16).fill(0);
      if (ivBytes.length !== 16) throw new Error('AES CBC 的 iv 应为 16 字节');
    }
    var data = toBytes(buffer).slice();
    var padLen = 16 - (data.length % 16);
    for (var p = 0; p < padLen; p++) data.push(padLen);
    var expanded = internal.aesKeyExpand(keyBytes);
    var out = [];
    var prev = ivBytes;
    for (var off = 0; off < data.length; off += 16) {
      var block = data.slice(off, off + 16);
      if (isCbc) block = block.map(function (b, idx) { return b ^ prev[idx]; });
      var enc = internal.aesBlock(block, expanded, false);
      out = out.concat(enc);
      prev = enc;
    }
    return internal.QBuffer(out);
  }

  // DER 解析：只认 SubjectPublicKeyInfo 与 PKCS#1 两种
  // RSA 公钥形状，取模数与指数做 BigInt 模幂。
  function derRead(bytes, offset) {
    if (offset >= bytes.length) throw new Error('RSA 公钥格式不正确');
    var tag = bytes[offset++];
    if (offset >= bytes.length) throw new Error('RSA 公钥格式不正确');
    var lenByte = bytes[offset++];
    var len;
    if (lenByte & 0x80) {
      var lenBytes = lenByte & 0x7f;
      if (lenBytes === 0 || lenBytes > 4) throw new Error('RSA 公钥格式不正确');
      len = 0;
      for (var i = 0; i < lenBytes; i++) len = (len << 8) | bytes[offset++];
    } else {
      len = lenByte;
    }
    if (offset + len > bytes.length) throw new Error('RSA 公钥格式不正确');
    return { tag: tag, start: offset, length: len, next: offset + len };
  }
  function derInteger(bytes, node) {
    if (node.tag !== 0x02 || node.length === 0) throw new Error('RSA 公钥格式不正确');
    var slice = bytes.slice(node.start, node.start + node.length);
    while (slice.length > 1 && slice[0] === 0) slice.shift();
    return { value: BigInt('0x' + (internal.bytesToHex(slice) || '0')), byteLength: slice.length };
  }
  function parseRsaPublicKey(pem) {
    var base64 = String(pem || '')
      .replace(/-----BEGIN [^-]+-----/g, '')
      .replace(/-----END [^-]+-----/g, '')
      .replace(/\s+/g, '');
    if (!base64) throw new Error('RSA 公钥为空');
    var der = internal.base64ToBytes(base64);
    var top = derRead(der, 0);
    if (top.tag !== 0x30) throw new Error('RSA 公钥格式不正确');
    var first = derRead(der, top.start);
    var seqStart;
    if (first.tag === 0x30) {
      // SubjectPublicKeyInfo: SEQUENCE { SEQUENCE {OID..}, BIT STRING }
      var bitString = derRead(der, first.next);
      if (bitString.tag !== 0x03 || bitString.length < 1) {
        throw new Error('RSA 公钥格式不正确');
      }
      var inner = derRead(der, bitString.start + 1);
      if (inner.tag !== 0x30) throw new Error('RSA 公钥格式不正确');
      seqStart = inner.start;
    } else if (first.tag === 0x02) {
      // PKCS#1: SEQUENCE { modulus, exponent }
      seqStart = top.start;
    } else {
      throw new Error('RSA 公钥格式不正确');
    }
    var modulusNode = derRead(der, seqStart);
    var exponentNode = derRead(der, modulusNode.next);
    var modulus = derInteger(der, modulusNode);
    var exponent = derInteger(der, exponentNode);
    if (modulus.value <= 0n || exponent.value <= 0n) {
      throw new Error('RSA 公钥格式不正确');
    }
    return { modulus: modulus.value, exponent: exponent.value, byteLength: modulus.byteLength };
  }
  function rsaEncrypt(buffer, keyPem) {
    var key = parseRsaPublicKey(keyPem);
    var data = toBytes(buffer);
    if (data.length > key.byteLength) {
      throw new Error('RSA 待加密数据超过密钥长度');
    }
    // RSA_NO_PADDING 左填充零到模数字节数（1024 位即 128）。
    var padded = new Array(key.byteLength - data.length).fill(0).concat(data);
    var message = BigInt('0x' + (internal.bytesToHex(padded) || '0'));
    if (message >= key.modulus) throw new Error('RSA 待加密数据不小于模数');
    var result = 1n;
    var base = message % key.modulus;
    var exp = key.exponent;
    while (exp > 0n) {
      if (exp & 1n) result = (result * base) % key.modulus;
      exp >>= 1n;
      base = (base * base) % key.modulus;
    }
    var hex = result.toString(16);
    if (hex.length % 2) hex = '0' + hex;
    var out = internal.hexToBytes(hex);
    while (out.length < key.byteLength) out.unshift(0);
    return internal.QBuffer(out);
  }

  // ---------- utils.buffer / zlib ----------
  var bufferUtils = {
    from: function () {
      return internal.BufferShim.from.apply(null, arguments);
    },
    bufToString: function (buf, format) {
      return internal.QBuffer(toBytes(buf)).toString(format || 'utf8');
    }
  };
  async function zlibCall(op, data) {
    var raw = await sendMessage('__ql_zlib', JSON.stringify({
      op: op,
      dataBase64: internal.bytesToBase64(toBytes(data))
    }));
    var resp = typeof raw === 'string' ? JSON.parse(raw) : raw;
    if (resp && resp.__ql_error) throw new Error(resp.__ql_error);
    return internal.QBuffer(internal.base64ToBytes(resp.dataBase64 || ''));
  }
  var zlibUtils = {
    inflate: function (buf) { return zlibCall('inflate', buf); },
    deflate: function (data) { return zlibCall('deflate', data); }
  };

  // ---------- request（宿主代发，callback 口径对齐官方） ----------
  function hasHeader(headers, name) {
    return Object.keys(headers).some(function (k) { return k.toLowerCase() === name; });
  }
  function buildMultipart(formData) {
    var boundary = '----QingLingFormBoundary' +
      Math.floor(Math.random() * 1e12).toString(16);
    var bytes = [];
    function pushText(s) { bytes = bytes.concat(internal.utf8Encode(s)); }
    Object.keys(formData).forEach(function (name) {
      var value = formData[name];
      pushText('--' + boundary + '\r\n');
      if (value !== null && typeof value === 'object' &&
          !(value instanceof Uint8Array) && !Array.isArray(value) &&
          ('value' in value || 'filename' in value)) {
        var filename = value.filename || 'file';
        var contentType = value.contentType || value.type || 'application/octet-stream';
        pushText('Content-Disposition: form-data; name="' + name +
          '"; filename="' + filename + '"\r\n');
        pushText('Content-Type: ' + contentType + '\r\n\r\n');
        bytes = bytes.concat(toBytes(value.value));
        pushText('\r\n');
      } else if (value instanceof Uint8Array || Array.isArray(value)) {
        pushText('Content-Disposition: form-data; name="' + name +
          '"; filename="file"\r\n');
        pushText('Content-Type: application/octet-stream\r\n\r\n');
        bytes = bytes.concat(toBytes(value));
        pushText('\r\n');
      } else {
        pushText('Content-Disposition: form-data; name="' + name + '"\r\n\r\n');
        pushText(String(value === null || value === undefined ? '' : value));
        pushText('\r\n');
      }
    });
    pushText('--' + boundary + '--\r\n');
    return { bytes: bytes, contentType: 'multipart/form-data; boundary=' + boundary };
  }
  function lxRequest(url, options, callback) {
    if (typeof options === 'function') { callback = options; options = {}; }
    options = options || {};
    if (typeof callback !== 'function') {
      throw new Error('lx.request 需要 callback');
    }
    var cancelled = false;
    (async function () {
      try {
        var headers = {};
        if (options.headers && typeof options.headers === 'object') {
          Object.keys(options.headers).forEach(function (k) {
            headers[k] = String(options.headers[k]);
          });
        }
        var body = null;
        if (options.form !== undefined && options.form !== null) {
          if (!hasHeader(headers, 'content-type')) {
            headers['Content-Type'] = 'application/x-www-form-urlencoded';
          }
          body = typeof options.form === 'string'
            ? options.form
            : internal.qsStringify(options.form);
        } else if (options.formData !== undefined && options.formData !== null) {
          if (typeof options.formData !== 'object') {
            throw new Error('lx.request 的 formData 只支持对象');
          }
          var multipart = buildMultipart(options.formData);
          if (!hasHeader(headers, 'content-type')) {
            headers['Content-Type'] = multipart.contentType;
          }
          body = { __ql_base64: internal.bytesToBase64(multipart.bytes) };
        } else if (options.body !== undefined && options.body !== null) {
          if (typeof options.body === 'string') {
            body = options.body;
          } else if (options.body instanceof Uint8Array || Array.isArray(options.body)) {
            body = { __ql_base64: internal.bytesToBase64(toBytes(options.body)) };
          } else if (typeof options.body === 'object') {
            if (!hasHeader(headers, 'content-type')) {
              headers['Content-Type'] = 'application/json';
            }
            body = JSON.stringify(options.body);
          } else {
            body = String(options.body);
          }
        }
        var resp = await internal.hostHttp({
          method: String(options.method || 'get').toUpperCase(),
          url: String(url),
          headers: headers,
          body: body,
          timeout: options.timeout || null
        });
        if (cancelled) return;
        callback(null, {
          statusCode: resp.status,
          headers: resp.headers || {},
          body: resp.data
        });
      } catch (e) {
        if (cancelled) return;
        callback(e instanceof Error ? e : new Error(String(e)));
      }
    })();
    return function cancel() { cancelled = true; };
  }

  // ---------- lx 对象 ----------
  var lx = {
    EVENT_NAMES: {
      request: 'request',
      inited: 'inited',
      updateAlert: 'updateAlert'
    },
    version: '2.0.0',
    env: 'mobile',
    currentScriptInfo: {
      name: '', description: '', version: '',
      author: '', homepage: '', rawScript: ''
    },
    request: lxRequest,
    on: function (eventName, handler) {
      if (typeof handler !== 'function') {
        throw new Error('lx.on 的 handler 必须是函数');
      }
      state.handlers[String(eventName)] = handler;
    },
    send: function (eventName, data) {
      if (eventName === 'inited') {
        state.inited = data || {};
      } else if (eventName === 'updateAlert') {
        if (state.updateAlert === null) state.updateAlert = data || {};
      }
      return Promise.resolve();
    },
    utils: {
      crypto: {
        aesEncrypt: aesEncrypt,
        rsaEncrypt: rsaEncrypt,
        randomBytes: randomBytes,
        md5: md5
      },
      buffer: bufferUtils,
      zlib: zlibUtils
    }
  };
  g.lx = lx;

  g.__ql_lx_install = function (infoJson) {
    var info = JSON.parse(infoJson);
    lx.currentScriptInfo = {
      name: info.name || '',
      description: info.description || '',
      version: info.version || '',
      author: info.author || '',
      homepage: info.homepage || '',
      rawScript: info.rawScript || ''
    };
  };

  // 等脚本 send(inited)：脚本可能先发请求再初始化，
  // 轮询到超时为止，返回 JSON 字符串给宿主。
  g.__ql_lx_wait_inited = async function (timeoutMs) {
    var deadline = Date.now() + timeoutMs;
    while (state.inited === null && Date.now() < deadline) {
      await new Promise(function (resolve) { setTimeout(resolve, 50); });
    }
    return JSON.stringify({
      inited: state.inited,
      updateAlert: state.updateAlert,
      hasRequestHandler: typeof state.handlers.request === 'function'
    });
  };

  g.__ql_lx_call = async function (argsJson) {
    try {
      var args = JSON.parse(argsJson);
      var handler = state.handlers.request;
      if (typeof handler !== 'function') {
        return JSON.stringify({ ok: false, error: '该落雪源没有注册 request 处理' });
      }
      var result = await handler({
        source: args.source,
        action: args.action,
        info: args.info
      });
      return JSON.stringify({
        ok: true,
        data: result === undefined ? null : result
      }, function (k, v) { return typeof v === 'bigint' ? v.toString() : v; });
    } catch (e) {
      return JSON.stringify({
        ok: false,
        error: String((e && e.message) || e || '落雪源调用失败')
      });
    }
  };
})();
''';
