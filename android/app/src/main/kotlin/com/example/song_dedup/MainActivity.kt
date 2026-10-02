package com.example.song_dedup

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.database.Cursor
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaScannerConnection
import android.os.Build
import android.provider.MediaStore
import android.net.Uri
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingResult: MethodChannel.Result? = null
    private var pendingDeletePaths: List<String> = emptyList()
    private val deleteRequestCode = 1001
    private var debugChannel: MethodChannel? = null
    private val debugScanReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            debugChannel?.invokeMethod("startScan", null)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Debug channel: automation can trigger a scan with
        // `adb shell am broadcast -a com.example.song_dedup.DEBUG_SCAN`
        debugChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "song_dedup/debug")
        val debugFilter = IntentFilter("com.example.song_dedup.DEBUG_SCAN")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(debugScanReceiver, debugFilter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(debugScanReceiver, debugFilter)
        }

        // Scanner channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "song_dedup/scanner")
            .setMethodCallHandler { call, result ->
                if (call.method == "querySongs") {
                    querySongs(result)
                } else if (call.method == "audioDetails") {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        audioDetails(path, result)
                    } else {
                        result.error("ARG_ERROR", "path null", null)
                    }
                } else if (call.method == "analyzeSpectrum") {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        analyzeSpectrum(path, result)
                    } else {
                        result.error("ARG_ERROR", "path null", null)
                    }
                } else if (call.method == "scanFile") {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        MediaScannerConnection.scanFile(this, arrayOf(path), null) { _, uri ->
                            // 确保 MediaStore 已入庫再返回，避免恢复后立即扫描扫不到
                            result.success(uri != null)
                        }
                    } else {
                        result.error("ARG_ERROR", "path null", null)
                    }
                } else {
                    result.notImplemented()
                }
            }

        // Delete channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "song_dedup/delete")
            .setMethodCallHandler { call, result ->
                if (call.method == "deleteSongs") {
                    @Suppress("UNCHECKED_CAST")
                    val ids = (call.argument<List<Int>>("ids") ?: emptyList())
                    val paths = (call.argument<List<String>>("paths") ?: emptyList())
                    handleDelete(ids, paths, result)
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun triggerScanForMissing() {
        try {
            fun collect(dir: java.io.File, out: MutableList<java.io.File>) {
                val list = dir.listFiles() ?: return
                for (f in list) {
                    if (f.isDirectory) collect(f, out)
                    else if (f.name.contains("(1)") && (f.name.endsWith(".mp3") || f.name.endsWith(".flac") || f.name.endsWith(".m4a") || f.name.endsWith(".wav"))) out.add(f)
                }
            }
            val musicDir = java.io.File("/storage/emulated/0/Music")
            if (musicDir.exists()) {
                val out = mutableListOf<java.io.File>()
                collect(musicDir, out)
                for (f in out.take(50)) {
                    MediaScannerConnection.scanFile(this, arrayOf(f.absolutePath), null, null)
                }
                // 给 MediaStore 一点时间入庫，避免本次查询仍漏掉
                try { Thread.sleep(400) } catch (_: Exception) {}
            }
        } catch (_: Exception) {}
    }

    private fun querySongs(result: MethodChannel.Result) {
        triggerScanForMissing()
        try {
            val collection = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
            val projection = arrayOf(
                MediaStore.Audio.Media._ID,
                MediaStore.Audio.Media.DISPLAY_NAME,
                MediaStore.Audio.Media.TITLE,
                MediaStore.Audio.Media.ARTIST,
                MediaStore.Audio.Media.ALBUM,
                MediaStore.Audio.Media.DURATION,
                MediaStore.Audio.Media.SIZE,
                MediaStore.Audio.Media.DATA
            )
            // 不再过滤 IS_MUSIC，避免 (1) 副本因标记问题漏扫；由 Dart 层按扩展名/时长过滤
            val selection: String? = null
            val cursor: Cursor? = contentResolver.query(
                collection, projection, selection, null,
                "${MediaStore.Audio.Media.TITLE} ASC"
            )
            val list = mutableListOf<Map<String, Any>>()
            cursor?.use {
                val idCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media._ID)
                val displayNameCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.DISPLAY_NAME)
                val titleCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.TITLE)
                val artistCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.ARTIST)
                val albumCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.ALBUM)
                val durationCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.DURATION)
                val sizeCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.SIZE)
                val dataCol = it.getColumnIndexOrThrow(MediaStore.Audio.Media.DATA)
                // bitrate 列：用原始列名查询，ROM/版本不支持时 getColumnIndex 返回 -1，
                // 此时填 0，Dart 层回退到估算值
                val bitrateCol = it.getColumnIndex("bitrate")

                while (it.moveToNext()) {
                    val map = hashMapOf<String, Any>()
                    map["id"] = it.getLong(idCol).toInt()
                    map["displayName"] = it.getString(displayNameCol) ?: ""
                    map["title"] = it.getString(titleCol) ?: ""
                    map["artist"] = it.getString(artistCol) ?: "<unknown>"
                    map["album"] = it.getString(albumCol) ?: ""
                    map["duration"] = it.getLong(durationCol).toInt()
                    map["size"] = it.getLong(sizeCol).toInt()
                    map["path"] = it.getString(dataCol) ?: ""
                    map["bitrate"] = if (bitrateCol != -1) it.getInt(bitrateCol) else 0
                    list.add(map)
                }
            }
            result.success(list)
        } catch (e: Exception) {
            result.error("QUERY_ERROR", e.message, null)
        }
    }

    /// 读音频技术元数据：采样率/声道。MediaExtractor 只读封装头，不解码，很快。
    private fun audioDetails(path: String, result: MethodChannel.Result) {
        try {
            val extractor = MediaExtractor()
            extractor.setDataSource(path)
            var sampleRate = 0
            var channels = 0
            var mime = ""
            for (i in 0 until extractor.trackCount) {
                val f = extractor.getTrackFormat(i)
                val m = f.getString(MediaFormat.KEY_MIME) ?: ""
                if (m.startsWith("audio/")) {
                    mime = m
                    if (f.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                        sampleRate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    }
                    if (f.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                        channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    }
                    break
                }
            }
            extractor.release()
            result.success(mapOf(
                "sampleRate" to sampleRate,
                "channels" to channels,
                "mime" to mime
            ))
        } catch (e: Exception) {
            result.error("DETAILS_ERROR", e.message, null)
        }
    }

    /// 频谱分析（假无损检测）：解码中间 15 秒，分窗 FFT，
    /// 返回 99% 能量滚降频率 rolloffHz 与 18kHz 以上能量占比。
    /// 真无损滚降一般 ≥20kHz；MP3 转制的"假 FLAC"通常在 16kHz 附近被一刀切。
    /// 解码开销大，跑在后台线程。
    private fun analyzeSpectrum(path: String, result: MethodChannel.Result) {
        Thread {
            try {
                result.success(doAnalyzeSpectrum(path))
            } catch (e: Exception) {
                result.error("SPECTRUM_ERROR", e.message, null)
            }
        }.start()
    }

    private fun doAnalyzeSpectrum(path: String): Map<String, Any> {
        val extractor = MediaExtractor()
        extractor.setDataSource(path)
        val trackIndex = (0 until extractor.trackCount).firstOrNull {
            (extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME) ?: "")
                .startsWith("audio/")
        } ?: throw IllegalArgumentException("no audio track")
        extractor.selectTrack(trackIndex)
        val format = extractor.getTrackFormat(trackIndex)
        val mime = format.getString(MediaFormat.KEY_MIME)!!
        val sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        val channelCount = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        val durationUs = if (format.containsKey(MediaFormat.KEY_DURATION)) {
            format.getLong(MediaFormat.KEY_DURATION)
        } else {
            0L
        }

        val codec = MediaCodec.createDecoderByType(mime)
        codec.configure(format, null, null, 0)
        codec.start()
        // 从中间开始解码 15 秒：开头多为渐入/静音，中间更具代表性
        if (durationUs > 0) {
            try {
                extractor.seekTo(durationUs / 2, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
            } catch (_: Exception) {
            }
        }
        val maxSamples = sampleRate * 15
        val mono = FloatArray(maxSamples)
        var filled = 0
        val info = MediaCodec.BufferInfo()
        var sawEos = false
        var outEncoding = AudioFormat.ENCODING_PCM_16BIT
        var guard = 0
        while (!sawEos && filled < maxSamples && guard++ < 20000) {
            val inIndex = codec.dequeueInputBuffer(10000)
            if (inIndex >= 0) {
                val ib = codec.getInputBuffer(inIndex)!!
                val n = extractor.readSampleData(ib, 0)
                if (n < 0) {
                    codec.queueInputBuffer(inIndex, 0, 0, 0,
                        MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                } else {
                    codec.queueInputBuffer(inIndex, 0, n, extractor.sampleTime, 0)
                    extractor.advance()
                }
            }
            val outIndex = codec.dequeueOutputBuffer(info, 10000)
            if (outIndex >= 0) {
                val ob = codec.getOutputBuffer(outIndex)!!
                if (info.size > 0 &&
                    info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0) {
                    if (outEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
                        val fb = ob.asFloatBuffer()
                        val tmp = FloatArray(info.size / 4)
                        fb.get(tmp)
                        var i = 0
                        while (i < tmp.size && filled < maxSamples) {
                            var sum = 0f
                            for (ch in 0 until channelCount) {
                                val idx = i + ch
                                if (idx < tmp.size) sum += tmp[idx]
                            }
                            mono[filled++] = sum / channelCount
                            i += channelCount
                        }
                    } else {
                        val sb = ob.asShortBuffer()
                        val tmp = ShortArray(info.size / 2)
                        sb.get(tmp)
                        var i = 0
                        while (i < tmp.size && filled < maxSamples) {
                            var sum = 0f
                            for (ch in 0 until channelCount) {
                                val idx = i + ch
                                if (idx < tmp.size) sum += tmp[idx] / 32768f
                            }
                            mono[filled++] = sum / channelCount
                            i += channelCount
                        }
                    }
                }
                codec.releaseOutputBuffer(outIndex, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                    sawEos = true
                }
            } else if (outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                try {
                    val of = codec.outputFormat
                    if (of.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                        outEncoding = of.getInteger(MediaFormat.KEY_PCM_ENCODING)
                    }
                } catch (_: Exception) {
                }
            }
        }
        try {
            codec.stop()
        } catch (_: Exception) {
        }
        codec.release()
        extractor.release()

        if (filled < 4096) throw IllegalStateException("decoded too few samples")

        // 分窗 FFT：4096 点 Hann 窗，50% 重叠
        val n = 4096
        val hann = DoubleArray(n) { i ->
            0.5 * (1.0 - kotlin.math.cos(2 * kotlin.math.PI * i / n))
        }
        val binHz = sampleRate.toDouble() / n
        val magAvg = DoubleArray(n / 2)
        var windows = 0
        var pos = 0
        val re = DoubleArray(n)
        val im = DoubleArray(n)
        while (pos + n <= filled) {
            for (i in 0 until n) {
                re[i] = mono[pos + i] * hann[i]
                im[i] = 0.0
            }
            fft(re, im, n)
            for (b in 1 until n / 2) {
                magAvg[b] += re[b] * re[b] + im[b] * im[b]
            }
            windows++
            pos += n / 2
        }
        var total = 0.0
        for (b in 1 until n / 2) {
            magAvg[b] /= windows
            total += magAvg[b]
        }
        // 99% 能量滚降频率
        var acc = 0.0
        var rolloffBin = n / 2 - 1
        for (b in 1 until n / 2) {
            acc += magAvg[b]
            if (acc >= total * 0.99) {
                rolloffBin = b
                break
            }
        }
        val highBin = (18000.0 / binHz).toInt().coerceIn(1, n / 2 - 1)
        var high = 0.0
        for (b in highBin until n / 2) high += magAvg[b]
        return mapOf(
            "sampleRate" to sampleRate,
            "rolloffHz" to (rolloffBin * binHz).toInt(),
            "highFreqRatio" to if (total > 0) high / total else 0.0,
            "windows" to windows
        )
    }

    /// 基2迭代 FFT，原地计算
    private fun fft(re: DoubleArray, im: DoubleArray, n: Int) {
        var j = 0
        for (i in 1 until n) {
            var bit = n shr 1
            while (j and bit != 0) {
                j = j xor bit
                bit = bit shr 1
            }
            j = j xor bit
            if (i < j) {
                val tr = re[i]; re[i] = re[j]; re[j] = tr
                val ti = im[i]; im[i] = im[j]; im[j] = ti
            }
        }
        var len = 2
        while (len <= n) {
            val ang = -2.0 * kotlin.math.PI / len
            val wr = kotlin.math.cos(ang)
            val wi = kotlin.math.sin(ang)
            var i = 0
            while (i < n) {
                var curR = 1.0
                var curI = 0.0
                for (k in 0 until len / 2) {
                    val ur = re[i + k]
                    val ui = im[i + k]
                    val ar = re[i + k + len / 2]
                    val ai = im[i + k + len / 2]
                    val vr = ar * curR - ai * curI
                    val vi = ar * curI + ai * curR
                    re[i + k] = ur + vr
                    im[i + k] = ui + vi
                    re[i + k + len / 2] = ur - vr
                    im[i + k + len / 2] = ui - vi
                    val nR = curR * wr - curI * wi
                    curI = curR * wi + curI * wr
                    curR = nR
                }
                i += len
            }
            len = len shl 1
        }
    }

    private fun handleDelete(ids: List<Int>, paths: List<String>, result: MethodChannel.Result) {
        if (ids.isEmpty() || paths.isEmpty()) {
            result.success(emptyList<String>())
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val uris = ids.map { id ->
                    Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString())
                }
                val pendingIntent = MediaStore.createDeleteRequest(contentResolver, uris)
                pendingResult = result
                pendingDeletePaths = paths
                startIntentSenderForResult(
                    pendingIntent.intentSender,
                    deleteRequestCode,
                    null, 0, 0, 0, null
                )
            } catch (e: Exception) {
                result.error("DELETE_ERROR", e.message, null)
            }
        } else if (Build.VERSION.SDK_INT == Build.VERSION_CODES.Q) {
            try {
                val uris = ids.map { id ->
                    Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString())
                }
                val pendingIntent = MediaStore.createDeleteRequest(contentResolver, uris)
                pendingResult = result
                pendingDeletePaths = paths
                startIntentSenderForResult(
                    pendingIntent.intentSender,
                    deleteRequestCode,
                    null, 0, 0, 0, null
                )
            } catch (e: Exception) {
                val deleted = directDelete(paths)
                result.success(deleted)
            }
        } else {
            val deleted = directDelete(paths)
            // 同时尝试通过 ContentResolver 删除 MediaStore 记录
            for (id in ids) {
                try {
                    contentResolver.delete(
                        Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString()),
                        null, null
                    )
                } catch (_: Exception) {}
            }
            result.success(deleted)
        }
    }

    private fun directDelete(paths: List<String>): List<String> {
        val deleted = mutableListOf<String>()
        for (p in paths) {
            try {
                val f = java.io.File(p)
                if (f.exists() && f.delete()) {
                    deleted.add(p)
                }
            } catch (_: Exception) {}
        }
        return deleted;
    }

    override fun onDestroy() {
        try {
            unregisterReceiver(debugScanReceiver)
        } catch (_: Exception) {}
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == deleteRequestCode) {
            if (resultCode == Activity.RESULT_OK) {
                pendingResult?.success(pendingDeletePaths)
            } else {
                pendingResult?.success(emptyList<String>())
            }
            pendingResult = null
            pendingDeletePaths = emptyList()
        }
    }
}
