package com.qingling.app

import android.app.Activity
import android.content.ContentUris
import android.database.Cursor
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.ByteArrayOutputStream
import java.io.File
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/// 扫描通道：歌曲/LRC 查询、文件哈希、音频元数据与声学分析。
/// 通道存引用，供后台扫描线程上报进度（scanProgress）。
internal class ScanChannel(private val activity: Activity) {
    private var channel: MethodChannel? = null

    private val mainHandler =
        android.os.Handler(android.os.Looper.getMainLooper())

    // 封面/标签/歌词共用有界线程池：每请求一个新 Thread 时，冷启动
    // 字母跳转几百行并发读内嵌原图+解码位图，Java 堆 OOM 崩溃
    // （2026-12-27 实证）。4 线程封顶，队列也有界（256），
    // 队列满回退空结果，不无上限堆积任务与待回传 result。
    private val metadataExecutor = ThreadPoolExecutor(
        4, 4, 30, TimeUnit.SECONDS, ArrayBlockingQueue(256),
    ) { r -> Thread(r, "qingling-meta").apply { isDaemon = true } }

    // 全库扫描/查询单线程串行（队列 8）：避免两轮扫描并发
    // 抢磁盘与 MediaStore，也不再裸起 Thread。
    private val scanExecutor = ThreadPoolExecutor(
        1, 1, 30, TimeUnit.SECONDS, ArrayBlockingQueue(8),
    ) { r -> Thread(r, "qingling-scan").apply { isDaemon = true } }

    // 声学分析/哈希（解码重活）2 线程 + 队列 32 有界。
    private val analysisExecutor = ThreadPoolExecutor(
        2, 2, 30, TimeUnit.SECONDS, ArrayBlockingQueue(32),
    ) { r -> Thread(r, "qingling-analysis").apply { isDaemon = true } }

    fun shutdown() {
        metadataExecutor.shutdownNow()
        scanExecutor.shutdownNow()
        analysisExecutor.shutdownNow()
    }

    /// 提交到有界池；队列满时用 [onRejected] 回退（必须回传
    /// result，否则 Dart 侧永远等）。
    private fun submit(
        executor: ThreadPoolExecutor,
        onRejected: () -> Unit,
        block: () -> Unit,
    ) {
        try {
            executor.execute(block)
        } catch (_: RejectedExecutionException) {
            onRejected()
        }
    }

    // 文件系统直扫认的音频扩展名（与 Dart 层 audioExts 保持一致）
    private val fsAudioExts = setOf(
        "mp3", "flac", "wav", "m4a", "aac", "ogg", "wma", "opus", "aiff", "mp2"
    )

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, NativeChannels.SCAN)
        channel = ch
        ch.setMethodCallHandler { call, rawResult ->
            val result = MainThreadResult(rawResult, mainHandler)
            if (call.method == "querySongs") {
                querySongs(result)
            } else if (call.method == "querySongsFromFs") {
                @Suppress("UNCHECKED_CAST")
                val dirs = (call.argument<List<String>>("dirs") ?: emptyList())
                @Suppress("UNCHECKED_CAST")
                val cached = (call.argument<Map<String, List<Int>>>("cached")
                    ?: emptyMap())
                val expectedTotal =
                    (call.argument<Int>("expectedTotal") ?: 0)
                querySongsFromFs(dirs, cached, expectedTotal, ch, result)
            } else if (call.method == "audioDetails") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    audioDetails(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "queryLrcFiles") {
                queryLrcFiles(result)
            } else if (call.method == "fileContentHash") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    fileContentHash(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "mediaTags") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    mediaTags(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "coverArt") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                val maxSize = call.argument<Int>("maxSize") ?: 512
                if (path != null) {
                    coverArt(id, path, maxSize, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "trashCoverArt") {
                val maxSize = call.argument<Int>("maxSize") ?: 160
                @Suppress("UNCHECKED_CAST")
                val rootDesc = call.argument<Map<String, Any?>>("root")
                trashCoverArt(
                    rootDesc,
                    call.argument<String>("sub") ?: "",
                    call.argument<String>("name") ?: "",
                    call.argument<String>("path"),
                    maxSize, result
                )
            } else if (call.method == "lyricsText") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    lyricsText(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "chromaFingerprint") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    chromaFingerprint(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "spectralCutoff") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    spectralCutoff(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "loudnessStats") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                if (path != null) {
                    loudnessStats(id, path, result)
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else if (call.method == "scanFile") {
                val path = call.argument<String>("path")
                if (path != null) {
                    MediaScannerConnection.scanFile(activity, arrayOf(path), null) { _, uri ->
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
    }

    /// 查询所有 .lrc 歌词文件。
    ///
    /// 不能只查 MediaStore.Files：.lrc 的 mime 是 application/lrc、
    /// media_type 为文档类，App 只有 READ_MEDIA_AUDIO，Android 13+
    /// 分区存储下 Files 查询会把非音频类型整类过滤掉，查回来是空的
    /// （shell 能查到、App 查不到，2026-12-25 K60 实证）。
    /// 与歌曲扫描同理改文件系统直扫，再合并 MediaStore 查到的 id
    /// （删除走系统确认需要 id）；直扫独有的文件 id=0，删除时再按
    /// 路径补查 id。跑在后台线程。
    private fun queryLrcFiles(result: MethodChannel.Result) {
        submit(scanExecutor, {
            result.error("BUSY", "scan already in progress", null)
        }) {
            try {
                // 1. MediaStore 已索引的（旧系统/有权限时能查到，带 id）
                val byPath = LinkedHashMap<String, MutableMap<String, Any>>()
                try {
                    val uri = MediaStore.Files.getContentUri("external")
                    val projection = arrayOf(
                        MediaStore.Files.FileColumns._ID,
                        MediaStore.Files.FileColumns.DISPLAY_NAME,
                        MediaStore.Files.FileColumns.SIZE,
                        MediaStore.Files.FileColumns.DATA
                    )
                    activity.contentResolver.query(
                        uri, projection,
                        "${MediaStore.Files.FileColumns.DISPLAY_NAME} LIKE ?",
                        arrayOf("%.lrc"), null
                    )?.use { c ->
                        val idCol = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns._ID)
                        val nameCol = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns.DISPLAY_NAME)
                        val sizeCol = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns.SIZE)
                        val dataCol = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns.DATA)
                        while (c.moveToNext()) {
                            val path = c.getString(dataCol) ?: continue
                            if (path.isEmpty()) continue
                            byPath[path] = mutableMapOf(
                                "id" to c.getLong(idCol),
                                "displayName" to (c.getString(nameCol) ?: ""),
                                "size" to c.getLong(sizeCol),
                                "path" to path
                            )
                        }
                    }
                } catch (_: Exception) {
                }
                // 2. 文件系统直扫补齐（跳过隐藏/Android/.nomedia 目录，与歌曲扫描一致）
                val found = mutableListOf<java.io.File>()
                collectLrcFiles(java.io.File("/storage/emulated/0"), found, mutableSetOf())
                for (f in found) {
                    val path = f.absolutePath
                    val existing = byPath[path]
                    if (existing == null) {
                        byPath[path] = mutableMapOf(
                            "id" to 0L,
                            "displayName" to f.name,
                            "size" to f.length(),
                            "path" to path
                        )
                    } else {
                        // MediaStore 的 SIZE 可能不随文件修改更新，用实际大小覆盖
                        existing["size"] = f.length()
                    }
                }
                android.util.Log.d("QingLing", "queryLrcFiles: ${byPath.size} lrc files")
                result.success(byPath.values.toList())
            } catch (e: Exception) {
                result.error("LRC_ERROR", e.message, null)
            }
        }
    }

    /// 递归收集 .lrc 文件，跳过规则与 collectAudioFiles 一致。
    private fun collectLrcFiles(
        dir: java.io.File,
        out: MutableList<java.io.File>,
        visited: MutableSet<String>
    ) {
        try {
            if (!dir.exists() || !dir.isDirectory) return
            val canon = try { dir.canonicalPath } catch (_: Exception) { dir.absolutePath }
            if (!visited.add(canon)) return
            if (java.io.File(dir, ".nomedia").exists()) return
            val list = dir.listFiles() ?: return
            for (f in list) {
                try {
                    if (f.isDirectory) {
                        val name = f.name
                        if (name.startsWith(".")) continue
                        if (name == "Android") continue
                        collectLrcFiles(f, out, visited)
                    } else if (f.isFile && f.name.lowercase().endsWith(".lrc")) {
                        out.add(f)
                    }
                } catch (_: Exception) {
                }
            }
        } catch (_: Exception) {
        }
    }

    /// 文件内容 SHA-256。打开顺序：MediaStore.Files URI（lrc 在
    /// Files 集合，不在 Audio 集合，旧实现按 Audio URI 打开必然失败）
    /// → 直接读文件 → Audio URI 兜底（音频文件哈希共用此入口）。
    private fun fileContentHash(id: Long, path: String, result: MethodChannel.Result) {
        submit(analysisExecutor, {
            result.error("BUSY", "too many pending operations", null)
        }) {
            try {
                val digest = MessageDigest.getInstance("SHA-256")
                val input: java.io.InputStream = openLrcInput(id, path)
                    ?: throw IllegalArgumentException("cannot open")
                input.use {
                    val buf = ByteArray(8192)
                    var n: Int
                    while (it.read(buf).also { r -> n = r } != -1) {
                        digest.update(buf, 0, n)
                    }
                }
                val hex = digest.digest().joinToString("") { "%02x".format(it) }
                result.success(hex)
            } catch (e: Exception) {
                result.error("HASH_ERROR", e.message, null)
            }
        }
    }

    private fun openLrcInput(id: Long, path: String): java.io.InputStream? {
        // 1. Files 集合 URI（id 已知时）
        if (id > 0) {
            try {
                val uri = ContentUris.withAppendedId(
                    MediaStore.Files.getContentUri("external"), id)
                activity.contentResolver.openInputStream(uri)?.let { return it }
            } catch (_: Exception) {
            }
        }
        // 2. 直接读文件
        try {
            val f = java.io.File(path)
            if (f.isFile) return java.io.FileInputStream(f)
        } catch (_: Exception) {
        }
        // 3. Audio URI 兜底（音频哈希）
        val pfd = openAudioFdById(id) ?: openAudioFd(path) ?: return null
        return android.os.ParcelFileDescriptor.AutoCloseInputStream(pfd)
    }

    /// 文件系统直扫：对给定目录递归列文件，不依赖 MediaStore 枚举。
    ///
    /// 背景：MediaStore 经常漏索引文件（尤其是经 MTP/adb 拷入的 (1)~(5) 副本），
    /// total 始终 3133 而 /Music/ 下实际 3262 首。文件在磁盘上就一定能扫到。
    /// 元数据优先查 MediaStore（by path）；查不到的用 MediaMetadataRetriever
    /// 直接读文件；再查不到的从文件名解析 `歌手-标题`。
    /// dirs 为空 = 全部目录（扫描 /storage/emulated/0，跳过 Android/ 与隐藏目录）。
    /// 跑在后台线程，避免阻塞 UI。
    /// 文件系统直扫。`cached` 是 Dart 层传来的上次扫描缓存
    /// （path → [dateModified(秒), sizeBytes]）：mtime+size 都对上
    /// 的文件跳过读元数据、只回 path + cached 标记，Dart 层直接用
    /// 缓存的 SongFile；新增/变更的文件才走 metadataForFile。
    /// 处理中定期向 Dart 上报进度（scanProgress），供进度条实时推进。
    /// 文件系统直扫。`cached` 是 Dart 层传来的上次扫描缓存
    /// （path → [dateModified(秒), sizeBytes]）：mtime+size 都对上
    /// 的文件跳过读元数据、只回 path + cached 标记，Dart 层直接用
    /// 缓存的 SongFile；新增/变更的文件才走 metadataForFile。
    /// 处理中定期向 Dart 上报进度（scanProgress），供进度条实时推进。
    /// 遍历目录（walk，约占媒体扫描大半时间）与读元数据（meta）分两段上报，
    /// 否则遍历那 9 秒进度条一直停在 0。
    private fun querySongsFromFs(
        dirs: List<String>,
        cached: Map<String, List<Int>>,
        expectedTotal: Int,
        channel: MethodChannel,
        result: MethodChannel.Result
    ) {
        submit(scanExecutor, {
            result.error("BUSY", "scan already in progress", null)
        }) {
            try {
                val roots = if (dirs.isEmpty()) {
                    listOf("/storage/emulated/0")
                } else {
                    dirs
                }
                val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
                fun reportProgress(stage: String, processed: Int, total: Int) {
                    mainHandler.post {
                        try {
                            channel.invokeMethod(
                                "scanProgress",
                                mapOf(
                                    "stage" to stage,
                                    "processed" to processed,
                                    "total" to total
                                )
                            )
                        } catch (_: Exception) {
                        }
                    }
                }
                val files = mutableListOf<java.io.File>()
                val visited = mutableSetOf<String>()
                // 完整性计数：目录读不了/文件失败都要计数回传，
                // Dart 层据此判定本轮能不能盖完整章
                val stats = ScanStats()
                // 遍历中每发现 50 个音频文件上报一次（分母用上次扫描总数估算）。
                // 间隔不能太大：总数 3187 时若每 200 报一次，3000 之后
                // 要到 3200 才再报、永远到不了，看着像卡在 3000。
                var found = 0
                for (root in roots) {
                    collectAudioFiles(java.io.File(root), files, visited, stats, isRoot = true) {
                        found++
                        if (found % 50 == 0) {
                            reportProgress("walk", found, expectedTotal)
                        }
                    }
                }
                val total = files.size
                reportProgress("walk", total, total)
                val list = mutableListOf<Map<String, Any>>()
                var failedFiles = 0
                var processed = 0
                for (f in files) {
                    try {
                        val path = f.absolutePath
                        val entry = cached[path]
                        // mtime（秒）+ 大小都对上 → 未变，跳过读元数据
                        if (entry != null && entry.size >= 2 &&
                            (f.lastModified() / 1000) == entry[0].toLong() &&
                            f.length() == entry[1].toLong()
                        ) {
                            list.add(mapOf("path" to path, "cached" to true))
                        } else {
                            list.add(metadataForFile(f))
                        }
                    } catch (_: Exception) {
                        // 单个文件损坏可跳过，但计数：超阈值 Dart 层不盖章
                        failedFiles++
                    }
                    processed++
                    // 每 50 首上报一次，末尾必报
                    if (processed % 50 == 0 || processed == total) {
                        reportProgress("meta", processed, total)
                    }
                }
                result.success(
                    mapOf(
                        "songs" to list,
                        "discovered" to total,
                        "unreadableDirs" to stats.unreadableDirs,
                        "failedFiles" to failedFiles + stats.failedFiles
                    )
                )
            } catch (e: Exception) {
                result.error("FS_QUERY_ERROR", e.message, null)
            }
        }
    }

    /// 递归收集音频文件。跳过隐藏目录、Android/ 目录（应用私有数据，
    /// 无权访问且无音乐），用 canonical 路径去重防符号链接循环。
    /// 每发现一个音频文件调一次 [onFound]（供遍历进度上报）。
    /// 遍历完整性计数：读不了的目录与失败文件。
    /// 隐藏/Android/.nomedia/已访问是明确跳过，不计数。
    private class ScanStats {
        var unreadableDirs = 0
        var failedFiles = 0
    }

    private fun collectAudioFiles(
        dir: java.io.File,
        out: MutableList<java.io.File>,
        visited: MutableSet<String>,
        stats: ScanStats,
        isRoot: Boolean = false,
        onFound: () -> Unit = {}
    ) {
        try {
            if (!dir.exists() || !dir.isDirectory) {
                // 扫描根不存在/不是目录：遍历没走完，不完整
                if (isRoot) stats.unreadableDirs++
                return
            }
            val canon = try { dir.canonicalPath } catch (_: Exception) { dir.absolutePath }
            if (!visited.add(canon)) return
            // 带 .nomedia 的目录不扫（数据目录回收站等，避免删掉的歌被扫回来）
            if (java.io.File(dir, ".nomedia").exists()) return
            val list = dir.listFiles()
            if (list == null) {
                // 目录存在却读不了（权限等）：被跳过，不完整
                stats.unreadableDirs++
                return
            }
            for (f in list) {
                try {
                    if (f.isDirectory) {
                        val name = f.name
                        if (name.startsWith(".")) continue
                        if (name == "Android") continue
                        collectAudioFiles(f, out, visited, stats, onFound = onFound)
                    } else if (f.isFile) {
                        val lower = f.name.lowercase()
                        if (fsAudioExts.any { lower.endsWith(".$it") }) {
                            out.add(f)
                            onFound()
                        }
                    }
                } catch (_: Exception) {
                    stats.failedFiles++
                }
            }
        } catch (_: Exception) {
            stats.unreadableDirs++
        }
    }

    /// 单个文件的元数据：MediaStore by path → MediaMetadataRetriever → 文件名解析。
    /// 返回的 map 与 querySongs 相同的 key，Dart 层共用解析逻辑。
    private fun metadataForFile(f: java.io.File): Map<String, Any> {
        val path = f.absolutePath
        // 1. MediaStore by path（时长有效才用）。MediaStore 有 13 首
        // MP3 的 duration 是 NULL（解析失败），直接返回会带 duration=0，
        // 被 Dart 层按无时长过滤掉；此时继续走 MMR 直接读文件取时长。
        // 注意：即使时长无效也要留住 MediaStore 的 id——MMR 兜底路径
        // 返回 id=0 的话，删除时会被分到直接删文件，而 App 无权直接删
        // 共享存储文件（静默失败），只能走 MediaStore 删除请求。
        val msRow = MediaStoreLookup.rowForPath(activity, path)
        if (msRow != null && (msRow["duration"] as? Int ?: 0) > 0) {
            // MediaStore 的 DATE_MODIFIED / SIZE 不随文件实际修改更新
            // （adb touch / 改内容不触发 MediaScanner），用文件实际
            // mtime 与大小覆盖，否则增量扫描永远检不出变更。
            return msRow + mapOf(
                "dateModified" to (f.lastModified() / 1000),
                "size" to f.length().toInt()
            )
        }
        val msId = (msRow?.get("id") as? Int) ?: 0
        // 2. MediaMetadataRetriever 直接读文件
        var title = ""
        var artist = ""
        var album = ""
        var durationMs = 0L
        var bitrate = 0
        try {
            val mmr = MediaMetadataRetriever()
            try {
                mmr.setDataSource(path)
                title = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE) ?: ""
                artist = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST) ?: ""
                album = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUM) ?: ""
                durationMs = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
                bitrate = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_BITRATE)?.toIntOrNull() ?: 0
            } finally {
                try { mmr.release() } catch (_: Exception) {}
            }
        } catch (_: Exception) {
        }
        // 3. MMR 也读不出时长时，从文件头直接读：
        // ASF/WMA（文件实际是 ASF/WMA 却标着 .mp3 后缀，MediaStore 与
        // MMR 都被后缀骗了）读 ASF 文件属性对象；AIFF（MMR 不支持）
        // 读 COMM 块的帧数 ÷ 采样率。仍为 0 才由 Dart 层按无时长过滤。
        if (durationMs <= 0) {
            durationMs = asfDurationMs(f)
        }
        if (durationMs <= 0) {
            durationMs = aiffDurationMs(f)
        }
        // 4. 文件名解析 `歌手-标题`
        if (title.isBlank()) {
            val (a, t) = parseFilename(f.name)
            if (artist.isBlank()) artist = a
            title = t
        }
        if (artist.isBlank()) artist = "<unknown>"
        return mapOf(
            "id" to msId,
            "displayName" to f.name,
            "title" to title,
            "artist" to artist,
            "album" to album,
            "duration" to durationMs.toInt(),
            "size" to f.length().toInt(),
            "path" to path,
            // File.lastModified() 是毫秒，MediaStore DATE_MODIFIED 是秒，统一成秒
            "dateModified" to (f.lastModified() / 1000),
            "bitrate" to bitrate
        )
    }

    /// MediaStore 按 DATA 列精确查一行。查到返回与 querySongs 同格式的 map，
    /// 查不到返回 null（文件未被 MediaStore 索引）。
    /// Object）里，单位 100ns。不是 ASF 或读不到返回 0。
    /// 只读文件头 [max] 字节：时长兜底只需头部结构，整文件
    /// readBytes 对大文件是直接 OOM 风险。读不到返回空数组。
    private fun readFileHead(f: java.io.File, max: Int): ByteArray {
        return try {
            f.inputStream().use { input ->
                val buf = ByteArray(max)
                var off = 0
                while (off < max) {
                    val n = input.read(buf, off, max - off)
                    if (n < 0) break
                    off += n
                }
                if (off == max) buf else buf.copyOf(off)
            }
        } catch (_: Exception) {
            ByteArray(0)
        }
    }

    private fun asfDurationMs(f: java.io.File): Long {
        // ASF Header Object GUID
        val asfGuid = byteArrayOf(
            0x30, 0x26, 0xB2.toByte(), 0x75, 0x8E.toByte(), 0x66,
            0xCF.toByte(), 0x11, 0xA6.toByte(), 0xD9.toByte(), 0x00,
            0xAA.toByte(), 0x00, 0x62, 0xCE.toByte(), 0x6C
        )
        // File Properties Object GUID
        val fpGuid = byteArrayOf(
            0xA1.toByte(), 0xDC.toByte(), 0xAB.toByte(), 0x8C.toByte(),
            0x47, 0xA9.toByte(), 0xCF.toByte(), 0x11, 0x8E.toByte(),
            0xE4.toByte(), 0x00, 0xC0.toByte(), 0x0C, 0x20, 0x53, 0x65
        )
        return try {
            // ASF 头在 ID3 标签之后，头部 16MB 足够定位子对象；
            // 整文件读入对大文件是 OOM 风险。
            val bytes = readFileHead(f, 16 * 1024 * 1024)
            var i = 0
            // 跳过 ID3v2 标签头（10 字节 + synchsafe 长度）
            if (bytes.size >= 10 && bytes[0] == 'I'.code.toByte() &&
                bytes[1] == 'D'.code.toByte() && bytes[2] == '3'.code.toByte()
            ) {
                val size = ((bytes[6].toInt() and 0x7f) shl 21) or
                    ((bytes[7].toInt() and 0x7f) shl 14) or
                    ((bytes[8].toInt() and 0x7f) shl 7) or
                    (bytes[9].toInt() and 0x7f)
                i = 10 + size
            }
            if (i + 30 > bytes.size) return 0L
            for (k in asfGuid.indices) {
                if (bytes[i + k] != asfGuid[k]) return 0L
            }
            // Header Object：size(8) @+16，子对象数(4) @+24，子对象从 +30 开始
            var hdrSize = 0L
            for (k in 0 until 8) {
                hdrSize = hdrSize or
                    ((bytes[i + 16 + k].toLong() and 0xFF) shl (8 * k))
            }
            var numObj = 0
            for (k in 0 until 4) {
                numObj = numObj or
                    ((bytes[i + 24 + k].toInt() and 0xFF) shl (8 * k))
            }
            val end = (i + hdrSize).coerceAtMost(bytes.size.toLong()).toInt()
            var p = i + 30
            // 子对象数设上限，防伪造头让循环空转；块大小必须
            // >= 头部 24 且不越界，否则 p 不前进/溢出死循环。
            if (numObj < 0 || numObj > 1024) return 0L
            repeat(numObj) {
                if (p + 24 > end) return 0L
                var sz = 0L
                for (k in 0 until 8) {
                    sz = sz or
                        ((bytes[p + 16 + k].toLong() and 0xFF) shl (8 * k))
                }
                if (sz < 24 || sz > (end - p).toLong()) return 0L
                var isFp = true
                for (k in fpGuid.indices) {
                    if (bytes[p + k] != fpGuid[k]) { isFp = false; break }
                }
                if (isFp) {
                    // File Properties：GUID(16)+size(8)+file_id(16)+
                    // file_size(8)+creation(8)+packets(8)+play_duration(8)
                    // +send_duration(8)+preroll(8)。
                    // play_duration 含编码器 preroll（ffmpeg 写的 WMA 会多
                    // 出约 3 秒），用 send_duration（真实音频时长）为准，
                    // 读不到再回落 play_duration。
                    var play = 0L
                    for (k in 0 until 8) {
                        play = play or
                            ((bytes[p + 64 + k].toLong() and 0xFF) shl (8 * k))
                    }
                    var send = 0L
                    for (k in 0 until 8) {
                        send = send or
                            ((bytes[p + 72 + k].toLong() and 0xFF) shl (8 * k))
                    }
                    val dur = if (send > 0) send else play
                    return dur / 10000 // 100ns -> ms
                }
                p += sz.toInt()
            }
            0L
        } catch (_: Exception) {
            0L
        }
    }

    /// AIFF 时长兜底：MMR 读不出 AIFF 时长（MediaStore 也是 NULL），
    /// 直接解析 AIFF 头：COMM 块里的帧数 ÷ 采样率。
    /// 采样率是 80 位 IEEE 扩展浮点（大端：符号 1 位 + 指数 15 位，
    /// 偏置 16383 + 尾数 64 位，含显式整数位）。
    private fun aiffDurationMs(f: java.io.File): Long {
        return try {
            // COMM 块在文件头附近，只读头部 16MB，不整文件读入。
            val bytes = readFileHead(f, 16 * 1024 * 1024)
            if (bytes.size < 54) return 0L
            // FORM(4) + size(4) + AIFF/AIFC(4)
            if (!(bytes[0] == 'F'.code.toByte() && bytes[1] == 'O'.code.toByte() &&
                  bytes[2] == 'R'.code.toByte() && bytes[3] == 'M'.code.toByte())) return 0L
            val formType = String(bytes, 8, 4, Charsets.US_ASCII)
            if (formType != "AIFF" && formType != "AIFC") return 0L
            // 找 COMM 块（块大小大端，奇数补 1 字节对齐）
            var p = 12
            while (p + 8 <= bytes.size) {
                val id = String(bytes, p, 4, Charsets.US_ASCII)
                val sz = ((bytes[p + 4].toLong() and 0xFF) shl 24) or
                    ((bytes[p + 5].toLong() and 0xFF) shl 16) or
                    ((bytes[p + 6].toLong() and 0xFF) shl 8) or
                    (bytes[p + 7].toLong() and 0xFF)
                // 块大小伪造为负/超界时 p 不前进会死循环：直接放弃。
                if (sz < 0 || sz > (bytes.size - p - 8).toLong()) return 0L
                if (id == "COMM") {
                    // COMM 数据：channels(2) + frames(4) + sampleSize(2)
                    // + sampleRate(10)，共 18 字节
                    if (p + 26 > bytes.size) return 0L
                    val frames = ((bytes[p + 10].toLong() and 0xFF) shl 24) or
                        ((bytes[p + 11].toLong() and 0xFF) shl 16) or
                        ((bytes[p + 12].toLong() and 0xFF) shl 8) or
                        (bytes[p + 13].toLong() and 0xFF)
                    val rate = decodeExtended80(bytes, p + 16)
                    if (frames <= 0 || rate <= 0.0) return 0L
                    return (frames * 1000.0 / rate).toLong()
                }
                p += 8 + sz.toInt() + (if (sz % 2 == 1L) 1 else 0)
            }
            0L
        } catch (_: Exception) {
            0L
        }
    }

    /// 解 80 位 IEEE 扩展浮点（大端）。
    private fun decodeExtended80(bytes: ByteArray, off: Int): Double {
        if (off + 10 > bytes.size) return 0.0
        val sign = if (bytes[off].toInt() and 0x80 != 0) -1.0 else 1.0
        val exp = (((bytes[off].toInt() and 0x7F) shl 8) or
            (bytes[off + 1].toInt() and 0xFF)) - 16383
        // 尾数：64 位大端整数，实际值 = mant / 2^63 * 2^exp
        var mant = 0.0
        for (k in 0 until 8) {
            mant = mant * 256.0 + (bytes[off + 2 + k].toInt() and 0xFF)
        }
        return sign * mant * Math.pow(2.0, (exp - 63).toDouble())
    }

    /// 文件名解析 `歌手-标题`：优先 ` - `（空格-空格），其次第一个 `-`。
    /// 无分隔符时标题 = 去扩展名文件名，歌手 = <unknown>。
    /// 不去掉 (1) 等下载副本后缀——Dart 层版本标记会处理。
    private fun parseFilename(name: String): Pair<String, String> {
        val base = name.substringBeforeLast('.')
        val sep = when {
            base.contains(" - ") -> " - "
            base.contains("-") -> "-"
            else -> null
        }
        if (sep == null) return "<unknown>" to base.trim()
        val artist = base.substringBefore(sep).trim()
        val title = base.substringAfter(sep).trim()
        return (if (artist.isEmpty()) "<unknown>" else artist) to
            (if (title.isEmpty()) base.trim() else title)
    }

    private fun querySongs(result: MethodChannel.Result) {
        // 全库 MediaStore 查询是重活，绝不在主线程跑。
        submit(scanExecutor, {
            result.error("BUSY", "scan already in progress", null)
        }) {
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
                MediaStore.Audio.Media.DATA,
                MediaStore.Audio.Media.DATE_MODIFIED
            )
            // 不再过滤 IS_MUSIC，避免 (1) 副本因标记问题漏扫；由 Dart 层按扩展名/时长过滤
            val selection: String? = null
            val cursor: Cursor? = activity.contentResolver.query(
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
                // DATE_MODIFIED（秒）：供 Dart 层缓存做有效性校验。
                // 直接 FileStat 走文件路径在 scoped storage 下可能无权限，
                // 用 MediaStore 列最可靠；取不到填 0
                val dateModifiedCol =
                    it.getColumnIndex(MediaStore.Audio.Media.DATE_MODIFIED)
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
                    map["dateModified"] =
                        if (dateModifiedCol != -1) it.getLong(dateModifiedCol) else 0L
                    map["bitrate"] = if (bitrateCol != -1) it.getInt(bitrateCol) else 0
                    list.add(map)
                }
            }
            result.success(list)
        } catch (e: Exception) {
            result.error("QUERY_ERROR", e.message, null)
        }
        }
    }

    /// 用 MediaStore content URI 打开音频文件的 FD。
    ///
    /// scoped storage 下直接文件路径可能无权限（Permission denied），
    /// content URI 走 MediaProvider 鉴权，只要有媒体读取授权就能打开。
    /// 找不到时返回 null，调用方回退到直接路径。
    /// 用 MediaStore ID 直接构造 content URI 打开 FD（最可靠，不依赖 DATA 列）。
    private fun openAudioFdById(id: Long): ParcelFileDescriptor? {
        return try {
            val contentUri = ContentUris.withAppendedId(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
            activity.contentResolver.openFileDescriptor(contentUri, "r")
        } catch (e: Exception) {
            null
        }
    }

    private fun openAudioFd(path: String): ParcelFileDescriptor? {
        return try {
            // /sdcard 是符号链接，MediaStore DATA 列存的是规范路径
            val normPath = when {
                path.startsWith("/sdcard/") ->
                    "/storage/emulated/0/" + path.removePrefix("/sdcard/")
                else -> path
            }
            val uri = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
            val cursor = activity.contentResolver.query(
                uri,
                arrayOf(MediaStore.Audio.Media._ID),
                "${MediaStore.Audio.Media.DATA}=?",
                arrayOf(normPath),
                null
            )
            var pfd: ParcelFileDescriptor? = null
            cursor?.use { c ->
                if (c.moveToFirst()) {
                    val id = c.getLong(0)
                    val contentUri = ContentUris.withAppendedId(uri, id)
                    try {
                        pfd = activity.contentResolver.openFileDescriptor(contentUri, "r")
                    } catch (e: Exception) {
                    }
                }
            }
            pfd
        } catch (e: Exception) {
            null
        }
    }

    /// 读音频技术元数据：采样率/声道。MediaExtractor 只读封装头，不解码，很快。
    private fun audioDetails(id: Long, path: String, result: MethodChannel.Result) {
        // MediaExtractor/MMR 读封装头也是磁盘活，不在主线程跑。
        submit(metadataExecutor, {
            result.error("BUSY", "too many pending operations", null)
        }) {
        val pfd = openAudioFdById(id) ?: openAudioFd(path)
        var extractor: MediaExtractor? = null
        try {
            extractor = MediaExtractor()
            if (pfd != null) {
                extractor.setDataSource(pfd.fileDescriptor)
            } else {
                extractor.setDataSource(path)
            }
            var sampleRate = 0
            var channels = 0
            var bitDepth = 0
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
                    // 位深：优先封装头 bits-per-sample，其次 PCM 编码推导，
                    // 都拿不到就 0（界面不显示，不编造）。
                    if (f.containsKey("bits-per-sample")) {
                        bitDepth = f.getInteger("bits-per-sample")
                    } else if (f.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                        bitDepth = when (f.getInteger(MediaFormat.KEY_PCM_ENCODING)) {
                            AudioFormat.ENCODING_PCM_8BIT -> 8
                            AudioFormat.ENCODING_PCM_16BIT -> 16
                            AudioFormat.ENCODING_PCM_24BIT_PACKED -> 24
                            AudioFormat.ENCODING_PCM_32BIT -> 32
                            else -> 0
                        }
                    }
                    break
                }
            }
            extractor.release()
            extractor = null
            try { pfd?.close() } catch (_: Exception) {}
            // 标签里模型没存的几项，详情页逐行展示；读不到给空串。
            var albumArtist = ""
            var year = ""
            var track = ""
            var genre = ""
            var composer = ""
            var disc = ""
            try {
                val pfd2 = openAudioFdById(id) ?: openAudioFd(path)
                if (pfd2 != null) {
                    val mmr = MediaMetadataRetriever()
                    try {
                        mmr.setDataSource(pfd2.fileDescriptor)
                        fun meta(key: Int) =
                            mmr.extractMetadata(key)?.trim() ?: ""
                        albumArtist = meta(MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST)
                        year = meta(MediaMetadataRetriever.METADATA_KEY_YEAR)
                        if (year.isEmpty()) {
                            // DATE 形如 1993-05-14，只取年份部分
                            year = meta(MediaMetadataRetriever.METADATA_KEY_DATE)
                                .takeWhile { it.isDigit() }
                        }
                        track = meta(MediaMetadataRetriever.METADATA_KEY_CD_TRACK_NUMBER)
                        genre = meta(MediaMetadataRetriever.METADATA_KEY_GENRE)
                        composer = meta(MediaMetadataRetriever.METADATA_KEY_COMPOSER)
                        disc = meta(MediaMetadataRetriever.METADATA_KEY_DISC_NUMBER)
                    } finally {
                        try { mmr.release() } catch (_: Exception) {}
                        try { pfd2.close() } catch (_: Exception) {}
                    }
                }
            } catch (_: Exception) { }
            result.success(mapOf(
                "sampleRate" to sampleRate,
                "channels" to channels,
                "bitDepth" to bitDepth,
                "mime" to mime,
                "albumArtist" to albumArtist,
                "year" to year,
                "track" to track,
                "genre" to genre,
                "composer" to composer,
                "disc" to disc
            ))
        } catch (e: Exception) {
            result.error("DETAILS_ERROR", e.message, null)
        } finally {
            // 异常路径也要释放 extractor 与 FD，不泄漏。
            try { extractor?.release() } catch (_: Exception) {}
            try { pfd?.close() } catch (_: Exception) {}
        }
        }
    }

    /// 封面/歌词检测：内嵌封面 via MediaMetadataRetriever(FD)；
    /// 同目录同名歌词文件（.ttml/.yrc/.lrc/.ass/.srt 等）是否存在。
    /// 跑在后台线程。
    private fun mediaTags(id: Long, path: String, result: MethodChannel.Result) {
        submit(metadataExecutor, {
            result.success(mapOf("hasCover" to false, "hasLyrics" to false))
        }) {
            try {
                result.success(doMediaTags(id, path))
            } catch (e: Throwable) {
                // OutOfMemoryError 是 Error 不是 Exception：不接住就崩进程。
                result.error("TAGS_ERROR", e.message, null)
            }
        }
    }

    private fun doMediaTags(id: Long, path: String): Map<String, Any> {
        var hasCover = false
        try {
            val pfd = openAudioFdById(id) ?: openAudioFd(path)
            if (pfd != null) {
                val mmr = MediaMetadataRetriever()
                try {
                    mmr.setDataSource(pfd.fileDescriptor)
                    hasCover = mmr.embeddedPicture != null
                } finally {
                    try { mmr.release() } catch (_: Exception) {}
                    try { pfd.close() } catch (_: Exception) {}
                }
            }
        } catch (_: Exception) { }
        var hasLyrics = false
        try {
            val dot = path.lastIndexOf('.')
            val base = if (dot > 0) path.substring(0, dot) else path
            hasLyrics = lyricExtPriority.keys.any { ext ->
                File("$base.$ext").isFile || File("$base.${ext.uppercase()}").isFile
            }
            if (!hasLyrics) {
                val uri = MediaStore.Files.getContentUri("external")
                activity.contentResolver.query(
                    uri,
                    arrayOf(MediaStore.Files.FileColumns._ID),
                    "${MediaStore.Files.FileColumns.DATA} = ?",
                    arrayOf("$base.lrc"),
                    null
                )?.use {
                    hasLyrics = it.count > 0
                }
            }
        } catch (_: Exception) { }
        return mapOf("hasCover" to hasCover, "hasLyrics" to hasLyrics)
    }

    /// 读取封面图字节：内嵌图优先，其次同目录 cover/folder 图。
    /// 缩到 maxSize 内转 JPEG，避免大图过通道。无封面返回 null。
    private fun coverArt(id: Long, path: String, maxSize: Int, result: MethodChannel.Result) {
        submit(metadataExecutor, { result.success(null) }) {
            try {
                result.success(doCoverArt(id, path, maxSize.coerceIn(64, 1024)))
            } catch (e: Throwable) {
                // OOM 只丢这一张封面（界面回退占位），绝不崩进程。
                result.success(null)
            }
        }
    }

    private fun doCoverArt(id: Long, path: String, maxSize: Int): ByteArray? {
        var raw: ByteArray? = null
        try {
            val pfd = openAudioFdById(id) ?: openAudioFd(path)
            if (pfd != null) {
                val mmr = MediaMetadataRetriever()
                try {
                    mmr.setDataSource(pfd.fileDescriptor)
                    raw = mmr.embeddedPicture
                } finally {
                    try { mmr.release() } catch (_: Exception) {}
                    try { pfd.close() } catch (_: Exception) {}
                }
            }
        } catch (_: Exception) { }
        if (raw == null) {
            // 同目录封面图（cover.jpg / folder.png 等常见命名）
            try {
                val dir = File(path).parentFile
                if (dir != null) {
                    for (name in listOf("cover.jpg", "cover.png", "folder.jpg",
                            "folder.png", "album.jpg", "album.png", "front.jpg")) {
                        val f = File(dir, name)
                        if (f.isFile && f.length() in 1..8_000_000) {
                            raw = f.readBytes(); break
                        }
                    }
                }
            } catch (_: Exception) { }
        }
        val bytes = raw ?: return null
        return thumbnail(bytes, maxSize)
    }

    /// 回收站封面：按数据目录定位打开回收站文件，只读内嵌图
    /// （不查同目录图，回收站目录没有专辑图）。走同一 4 线程池。
    private fun trashCoverArt(
        rootDesc: Map<String, Any?>?, sub: String, name: String,
        path: String?, maxSize: Int, result: MethodChannel.Result
    ) {
        submit(metadataExecutor, { result.success(null) }) {
            try {
                val pfd = if (path != null) {
                    val f = File(path)
                    if (f.isFile) ParcelFileDescriptor.open(
                        f, ParcelFileDescriptor.MODE_READ_ONLY) else null
                } else {
                    DataDir.openFileDescriptor(
                        activity, DataDir.parseRoot(rootDesc), sub, name)
                }
                var raw: ByteArray? = null
                if (pfd != null) {
                    val mmr = MediaMetadataRetriever()
                    try {
                        mmr.setDataSource(pfd.fileDescriptor)
                        raw = mmr.embeddedPicture
                    } finally {
                        try { mmr.release() } catch (_: Exception) {}
                        try { pfd.close() } catch (_: Exception) {}
                    }
                }
                result.success(
                    raw?.let { thumbnail(it, maxSize.coerceIn(64, 1024)) })
            } catch (e: Throwable) {
                result.success(null)
            }
        }
    }

    /// 内嵌原图缩到 maxSize 内转 JPEG；异常大的图直接放弃。
    private fun thumbnail(bytes: ByteArray, maxSize: Int): ByteArray? {
        // 异常大的内嵌图直接放弃：原图字节本身就占堆，解码更甚。
        if (bytes.size > 12_000_000) return null
        // 解码缩图：先读尺寸算采样率，再转 JPEG
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        // 按长边采样：旧写法要求宽高同时够大，宽幅图 sample 恒为 1，
        // 整图全尺寸解码进堆。
        while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= maxSize)
            sample *= 2
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.RGB_565
        }
        val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            ?: return null
        val scale = maxSize.toFloat() / maxOf(bmp.width, bmp.height)
        val out = if (scale < 1f) Bitmap.createScaledBitmap(
            bmp, (bmp.width * scale).toInt().coerceAtLeast(1),
            (bmp.height * scale).toInt().coerceAtLeast(1), true) else bmp
        try {
            val bos = ByteArrayOutputStream()
            out.compress(Bitmap.CompressFormat.JPEG, 85, bos)
            return bos.toByteArray()
        } finally {
            if (out !== bmp) out.recycle()
            bmp.recycle()
        }
    }


    /// 歌词文本：同目录歌词文件优先（逐字格式 TTML/YRC 在前，
    /// 其次 LRC/QRC/KRC 明文/ASS/SRT），其次内嵌歌词
    /// （MP3 ID3 SYLT/USLT、FLAC/Ogg Vorbis 多键、M4A ©lyr）。
    /// 无歌词返回 null。跑在后台线程，日志不记歌词内容。
    private fun lyricsText(id: Long, path: String, result: MethodChannel.Result) {
        submit(metadataExecutor, { result.success(null) }) {
            try {
                result.success(doLyricsText(id, path))
            } catch (e: Throwable) {
                result.success(null)
            }
        }
    }

    /// 歌词文件名模糊匹配分：归一（去符号空格、转小写）后相等最高，
    /// 互为前缀次之（短边至少 4 字符防误配），其余 0。
    private fun lrcMatchScore(audioBase: String, lrcBase: String): Int {
        fun norm(s: String) = s.lowercase().filter { it.isLetterOrDigit() }
        val a = norm(audioBase)
        val l = norm(lrcBase)
        if (a.isEmpty() || l.isEmpty()) return 0
        if (a == l) return 1000 + l.length
        val short = minOf(a.length, l.length)
        if (short >= 4 && (a.startsWith(l) || l.startsWith(a))) return short
        return 0
    }

    /// 旁挂歌词扩展名优先级：逐字格式优先于整行格式。
    private val lyricExtPriority = mapOf(
        "ttml" to 50, "yrc" to 40, "lrc" to 30, "qrc" to 25,
        "krc" to 20, "ass" to 15, "ssa" to 15, "srt" to 10,
    )

    /// 内容嗅探：加密的 QRC/KRC 等二进制不算歌词，继续找下一份。
    private fun looksLikeLyrics(ext: String, text: String): Boolean {
        if (text.isBlank()) return false
        val head = text.take(4096)
        return when (ext) {
            "ttml" -> head.contains("<tt") || head.contains("<p ")
            "yrc", "qrc", "krc" -> Regex("""\[\d+,\d+\]""").containsMatchIn(head)
            "ass", "ssa" -> head.contains("Dialogue:")
            "srt" -> head.contains("-->")
            else -> true
        }
    }

    private fun doLyricsText(id: Long, path: String): String? {
        // 1. 同目录歌词文件：先同名（按格式优先级），再模糊匹配
        // （音频名带 _320k/_假无损等后缀、歌词名与音频名符号差异
        // 如 & 与 _，归一后互为前缀）。
        try {
            val audio = File(path)
            val dir = audio.parentFile
            val base = audio.nameWithoutExtension
            val exact = lyricExtPriority.keys
                .flatMap { ext -> listOf(File(dir, "$base.$ext"), File(dir, "$base.${ext.uppercase()}")) }
            val fuzzy = dir?.listFiles()
                ?.filter { it.isFile && lyricExtPriority.containsKey(it.extension.lowercase()) }
                ?.map {
                    it to (lrcMatchScore(base, it.nameWithoutExtension) * 100 +
                        (lyricExtPriority[it.extension.lowercase()] ?: 0))
                }
                ?.filter { it.second > 100 }
                ?.sortedByDescending { it.second }
                ?.map { it.first }
                ?: emptyList()
            for (f in exact + fuzzy) {
                if (f.isFile && f.length() in 1..4_000_000) {
                    val text = try { decodeLyricsText(f.readBytes()) } catch (_: Exception) { null }
                    if (text != null &&
                        looksLikeLyrics(f.extension.lowercase(), text)) return text
                }
            }
        } catch (_: Exception) { }
        // 2. 内嵌歌词：读文件头 8MB 内解析标签
        return try {
            val bytes = readHeadBytes(id, path, 8 * 1024 * 1024) ?: return null
            embeddedLyrics(bytes)
        } catch (_: Exception) { null }
    }

    private fun readHeadBytes(id: Long, path: String, max: Int): ByteArray? {
        val pfd = openAudioFdById(id) ?: openAudioFd(path)
        if (pfd != null) {
            try {
                java.io.FileInputStream(pfd.fileDescriptor).use { input ->
                    val buf = ByteArray(max)
                    var off = 0
                    while (off < max) {
                        val n = input.read(buf, off, max - off)
                        if (n < 0) break
                        off += n
                    }
                    return if (off > 0) buf.copyOf(off) else null
                }
            } finally {
                try { pfd.close() } catch (_: Exception) {}
            }
        }
        val f = File(path)
        if (!f.isFile) return null
        // 不能用 InputStream.readNBytes：那是 API 33 才有的，
        // Android 10-12（API 29-32）调它抛 NoSuchMethodError，
        // 内嵌歌词整条失效。手动循环读满/读到 EOF。
        return f.inputStream().use { input ->
            val buf = ByteArray(max)
            var off = 0
            while (off < max) {
                val n = input.read(buf, off, max - off)
                if (n < 0) break
                off += n
            }
            if (off > 0) buf.copyOf(off) else null
        }
    }


    /// ID3 SYLT 同步歌词转增强型 LRC 逐字文本。
    /// 帧：编码1 + 语言3 + 时间格式1(2=毫秒) + 内容类型1 +
    /// 描述符(终止符结尾)，其后重复「文本(终止符) + 4字节时间」。
    private fun syltToEnhancedLrc(b: ByteArray, start: Int, end: Int): String? {
        if (end - start < 7) return null
        val enc = b[start].toInt() and 0xFF
        val timeFormat = b[start + 4].toInt() and 0xFF
        if (timeFormat != 2) return null
        val cs = when (enc) {
            0 -> Charsets.ISO_8859_1
            1 -> Charsets.UTF_16
            2 -> Charsets.UTF_16BE
            else -> Charsets.UTF_8
        }
        val wide = enc == 1 || enc == 2
        fun termEnd(from: Int): Int {
            var i = from
            if (wide) {
                while (i + 1 < end && !(b[i].toInt() == 0 && b[i + 1].toInt() == 0)) i += 2
                return i
            }
            while (i < end && b[i].toInt() != 0) i++
            return i
        }
        var pos = termEnd(start + 6) + if (wide) 2 else 1
        fun stamp(ms: Int): String {
            val m = ms / 60000
            val s = (ms % 60000) / 1000
            val f = ms % 1000
            return "%02d:%02d.%03d".format(m, s, f)
        }
        val out = StringBuilder()
        var lineStart = -1
        while (pos < end) {
            val te = termEnd(pos)
            if (te + (if (wide) 2 else 1) + 4 > end) break
            val rawText = String(b, pos, te - pos, cs)
            val tPos = te + if (wide) 2 else 1
            val ms = ((b[tPos].toInt() and 0xFF) shl 24) or
                ((b[tPos + 1].toInt() and 0xFF) shl 16) or
                ((b[tPos + 2].toInt() and 0xFF) shl 8) or
                (b[tPos + 3].toInt() and 0xFF)
            pos = tPos + 4
            // 文本内换行分行：换行前属当前行，之后另起一行。
            val parts = rawText.split('\n')
            for ((pi, part) in parts.withIndex()) {
                val seg = part.trim('\r')
                if (pi > 0) {
                    if (lineStart >= 0) out.append('\n')
                    lineStart = -1
                }
                if (seg.isEmpty()) continue
                if (lineStart < 0) {
                    lineStart = ms
                    out.append('[').append(stamp(ms)).append(']')
                }
                out.append('<').append(stamp(ms)).append('>').append(seg)
            }
        }
        val text = out.toString().trim()
        return if (text.isBlank()) null else text
    }

    private fun embeddedLyrics(b: ByteArray): String? {
        // MP3 ID3v2：SYLT 逐字优先，其次 USLT 整行
        if (b.size > 10 && b[0] == 'I'.code.toByte() && b[1] == 'D'.code.toByte() &&
            b[2] == '3'.code.toByte()) {
            val major = b[3].toInt() and 0xFF
            val tagSize = ((b[6].toInt() and 0x7F) shl 21) or
                ((b[7].toInt() and 0x7F) shl 14) or
                ((b[8].toInt() and 0x7F) shl 7) or (b[9].toInt() and 0x7F)
            var pos = 10
            var uslt: String? = null
            var sylt: String? = null
            val end = minOf(b.size, 10 + tagSize)
            while (pos + 10 <= end) {
                val frameId = String(b, pos, 4, Charsets.ISO_8859_1)
                if (!frameId.all { it.isLetterOrDigit() }) break
                val frameSize = if (major >= 4) {
                    ((b[pos + 4].toInt() and 0x7F) shl 21) or
                        ((b[pos + 5].toInt() and 0x7F) shl 14) or
                        ((b[pos + 6].toInt() and 0x7F) shl 7) or
                        (b[pos + 7].toInt() and 0x7F)
                } else {
                    ((b[pos + 4].toInt() and 0xFF) shl 24) or
                        ((b[pos + 5].toInt() and 0xFF) shl 16) or
                        ((b[pos + 6].toInt() and 0xFF) shl 8) or
                        (b[pos + 7].toInt() and 0xFF)
                }
                if (frameSize <= 0 || frameSize > b.size - pos - 10) break
                if (frameId == "USLT" && frameSize > 4) {
                    val enc = b[pos + 10].toInt() and 0xFF
                    // 跳过语言 3 字节与描述符（以终止符结尾）
                    var start = pos + 14
                    val frameEnd = pos + 10 + frameSize
                    if (enc == 1 || enc == 2) {
                        while (start + 1 < frameEnd &&
                            !(b[start].toInt() == 0 && b[start + 1].toInt() == 0)) start += 2
                        start += 2
                    } else {
                        while (start < frameEnd && b[start].toInt() != 0) start++
                        start++
                    }
                    if (start < frameEnd) {
                        val cs = when (enc) {
                            0 -> Charsets.ISO_8859_1
                            1 -> Charsets.UTF_16
                            2 -> Charsets.UTF_16BE
                            else -> Charsets.UTF_8
                        }
                        val text = String(b, start, frameEnd - start, cs)
                            .trim('\u0000', ' ', '\n', '\r')
                        if (text.isNotBlank() && uslt == null) uslt = text
                    }
                }
                if (frameId == "SYLT" && frameSize > 6 && sylt == null) {
                    sylt = syltToEnhancedLrc(b, pos + 10, pos + 10 + frameSize)
                }
                pos += 10 + frameSize
            }
            return sylt ?: uslt
        }
        // FLAC Vorbis comment：SYNCEDLYRICS 优先，其次 LYRICS/UNSYNCEDLYRICS
        if (b.size > 4 && String(b, 0, 4, Charsets.ISO_8859_1) == "fLaC") {
            val found = mutableMapOf<String, String>()
            var pos = 4
            while (pos + 4 <= b.size) {
                val last = (b[pos].toInt() and 0x80) != 0
                val type = b[pos].toInt() and 0x7F
                val len = ((b[pos + 1].toInt() and 0xFF) shl 16) or
                    ((b[pos + 2].toInt() and 0xFF) shl 8) or
                    (b[pos + 3].toInt() and 0xFF)
                val dataStart = pos + 4
                if (type == 4 && len >= 0 && dataStart + len <= b.size) {
                    var p = dataStart
                    val blockEnd = dataStart + len
                    fun le32(): Int {
                        if (p + 4 > blockEnd) return -1
                        val v = (b[p].toInt() and 0xFF) or
                            ((b[p + 1].toInt() and 0xFF) shl 8) or
                            ((b[p + 2].toInt() and 0xFF) shl 16) or
                            ((b[p + 3].toInt() and 0xFF) shl 24)
                        p += 4; return v
                    }
                    val vendorLen = le32()
                    if (vendorLen >= 0 && vendorLen <= blockEnd - p) {
                        p += vendorLen
                    } else {
                        p = blockEnd
                    }
                    if (p + 4 <= blockEnd) {
                        // 条目数设上限：伪造 count 可让 repeat
                        // 空转上亿次（每轮只 return@repeat）。
                        val count = le32().coerceIn(0, 10000)
                        repeat(count) {
                            if (p + 4 > dataStart + len) return@repeat
                            val l = le32()
                            if (l < 0 || p + l > dataStart + len) return@repeat
                            val entry = String(b, p, l, Charsets.UTF_8)
                            p += l
                            val eq = entry.indexOf('=')
                            if (eq > 0) {
                                val key = entry.substring(0, eq).uppercase()
                                if (key in setOf("SYNCEDLYRICS", "LYRICS", "UNSYNCEDLYRICS")) {
                                    val text = entry.substring(eq + 1).trim()
                                    if (text.isNotBlank()) found.putIfAbsent(key, text)
                                }
                            }
                        }
                    }
                }
                if (last) break
                // len 伪造为负/零时 pos 不前进会死循环。
                if (len < 0 || dataStart + len <= pos) break
                pos = dataStart + len
            }
            return found["SYNCEDLYRICS"] ?: found["LYRICS"] ?: found["UNSYNCEDLYRICS"]
        }
        // Ogg/Opus Vorbis comment（粗扫 OpusTags / \x03vorbis 标记）
        run {
            val markers = listOf(
                "OpusTags".toByteArray(Charsets.ISO_8859_1),
                byteArrayOf(3) + "vorbis".toByteArray(Charsets.ISO_8859_1),
            )
            for (marker in markers) {
                val idx = indexOfBytes(b, marker)
                if (idx < 0) continue
                var p = idx + marker.size
                fun le32(): Int? {
                    if (p + 4 > b.size) return null
                    val v = (b[p].toInt() and 0xFF) or
                        ((b[p + 1].toInt() and 0xFF) shl 8) or
                        ((b[p + 2].toInt() and 0xFF) shl 16) or
                        ((b[p + 3].toInt() and 0xFF) shl 24)
                    p += 4; return v
                }
                val vendorLen = le32() ?: continue
                if (vendorLen < 0 || p + vendorLen > b.size) continue
                p += vendorLen
                val count = le32() ?: continue
                if (count < 0 || count > 10000) continue
                val found = mutableMapOf<String, String>()
                repeat(count) {
                    val l = le32() ?: return@repeat
                    if (l < 0 || p + l > b.size) return@repeat
                    val entry = String(b, p, l, Charsets.UTF_8)
                    p += l
                    val eq = entry.indexOf('=')
                    if (eq > 0) {
                        val key = entry.substring(0, eq).uppercase()
                        if (key in setOf("SYNCEDLYRICS", "LYRICS", "UNSYNCEDLYRICS")) {
                            val text = entry.substring(eq + 1).trim()
                            if (text.isNotBlank()) found.putIfAbsent(key, text)
                        }
                    }
                }
                val hit = found["SYNCEDLYRICS"] ?: found["LYRICS"] ?: found["UNSYNCEDLYRICS"]
                if (hit != null) return hit
            }
        }
        // M4A ©lyr atom（粗扫标记，取 data 原子文本）
        val marker = byteArrayOf(0xA9.toByte(), 'l'.code.toByte(),
            'y'.code.toByte(), 'r'.code.toByte())
        var idx = indexOfBytes(b, marker)
        if (idx >= 4) {
            // atomSize 伪造为负/过小时 atomEnd 回退，放弃解析。
            val rawAtomSize = ((b[idx - 4].toInt() and 0xFF) shl 24) or
                ((b[idx - 3].toInt() and 0xFF) shl 16) or
                ((b[idx - 2].toInt() and 0xFF) shl 8) or
                (b[idx - 1].toInt() and 0xFF)
            if (rawAtomSize < 8) return null
            val atomSize = ((b[idx - 4].toInt() and 0xFF) shl 24) or
                ((b[idx - 3].toInt() and 0xFF) shl 16) or
                ((b[idx - 2].toInt() and 0xFF) shl 8) or
                (b[idx - 1].toInt() and 0xFF)
            val atomEnd = minOf(b.size, idx - 4 + atomSize)
            val dataMarker = "data".toByteArray(Charsets.ISO_8859_1)
            val d = indexOfBytes(b, dataMarker, idx, atomEnd)
            if (d >= 0 && d + 12 < atomEnd) {
                val text = String(b, d + 12, atomEnd - (d + 12), Charsets.UTF_8)
                    .trim('\u0000', ' ', '\n', '\r')
                if (text.isNotBlank()) return text
            }
        }
        return null
    }

    private fun indexOfBytes(
        b: ByteArray, needle: ByteArray, from: Int = 0, until: Int = b.size,
    ): Int {
        var i = from
        while (i + needle.size <= until) {
            var ok = true
            for (j in needle.indices) if (b[i + j] != needle[j]) { ok = false; break }
            if (ok) return i
            i++
        }
        return -1
    }

    private data class MonoSegment(val samples: FloatArray, val filled: Int, val sampleRate: Int)

    private fun decodeMonoSegment(id: Long, path: String, seekFraction: Double, maxSeconds: Int): MonoSegment {
        val pfd = openAudioFdById(id) ?: openAudioFd(path)
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            if (pfd != null) {
                extractor.setDataSource(pfd.fileDescriptor)
            } else {
                extractor.setDataSource(path)
            }
            val trackIndex = (0 until extractor.trackCount).firstOrNull {
                (extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME) ?: "")
                    .startsWith("audio/")
            } ?: throw IllegalArgumentException("no audio track")
            extractor.selectTrack(trackIndex)
            val format = extractor.getTrackFormat(trackIndex)
            val mime = format.getString(MediaFormat.KEY_MIME)
                ?: throw IllegalArgumentException("no mime")
            val sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            val channelCount = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            // 伪造/损坏封装可给出 0 或离谱的采样率/声道数：
            // 后面要拿它们算数组大小与做除数，先校验。
            require(sampleRate in 4000..384000) { "bad sample rate $sampleRate" }
            require(channelCount in 1..8) { "bad channel count $channelCount" }
            val durationUs = if (format.containsKey(MediaFormat.KEY_DURATION)) {
                format.getLong(MediaFormat.KEY_DURATION)
            } else {
                0L
            }

            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(format, null, null, 0)
            codec.start()
            if (durationUs > 0) {
                try {
                    extractor.seekTo((durationUs * seekFraction).toLong(),
                        MediaExtractor.SEEK_TO_CLOSEST_SYNC)
                } catch (_: Exception) {
                }
            }
            val maxSamples = sampleRate * maxSeconds
            val mono = FloatArray(maxSamples)
            var filled = 0
            val info = MediaCodec.BufferInfo()
            var sawEos = false
            var outEncoding = AudioFormat.ENCODING_PCM_16BIT
            var guard = 0
            while (!sawEos && filled < maxSamples && guard++ < 20000) {
                val inIndex = codec.dequeueInputBuffer(10000)
                if (inIndex >= 0) {
                    val ib = codec.getInputBuffer(inIndex)
                    if (ib == null) {
                        codec.queueInputBuffer(inIndex, 0, 0, 0,
                            MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                    } else {
                        ib.clear()
                        val n = extractor.readSampleData(ib, 0)
                        if (n < 0) {
                            codec.queueInputBuffer(inIndex, 0, 0, 0,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        } else {
                            codec.queueInputBuffer(
                                inIndex, 0, n, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val outIndex = codec.dequeueOutputBuffer(info, 10000)
                if (outIndex >= 0) {
                    try {
                        val ob = codec.getOutputBuffer(outIndex)
                        if (ob != null && info.size > 0 &&
                            info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0) {
                            // 必须按 info.offset/size 切片：输出缓冲
                            // 有效数据不保证从 0 开始，旧写法整缓冲
                            // 从头读会读进偏移前的垃圾/错位采样。
                            val start = info.offset.coerceIn(0, ob.capacity())
                            val endPos = (info.offset + info.size)
                                .coerceIn(start, ob.capacity())
                            ob.position(start)
                            ob.limit(endPos)
                            if (outEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
                                val fb = ob.asFloatBuffer()
                                val tmp = FloatArray(fb.remaining())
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
                                val tmp = ShortArray(sb.remaining())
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
                    } finally {
                        codec.releaseOutputBuffer(outIndex, false)
                    }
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
            return MonoSegment(mono, filled, sampleRate)
        } finally {
            // 任何异常路径都释放 codec/extractor/FD，不泄漏
            // 原生解码器实例（泄漏几次后系统解码器耗尽）。
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            try { extractor.release() } catch (_: Exception) {}
            try { pfd?.close() } catch (_: Exception) {}
        }
    }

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


    /// Chroma 指纹：3 段 × 12 维音高类别能量向量，共 36 个 float（L2 归一化）。
    ///
    /// 同一录音转不同格式后 chroma 几乎不变；不同录音（现场版/重制版/不同歌）
    /// 的音高分布不同。只在同名组内做细分，不做全库比对。
    private fun chromaFingerprint(id: Long, path: String, result: MethodChannel.Result) {
        submit(analysisExecutor, {
            result.error("BUSY", "too many pending operations", null)
        }) {
            try {
                result.success(doChromaFingerprint(id, path))
            } catch (e: Exception) {
                result.error("CHROMA_ERROR", e.message, null)
            }
        }
    }

    /// 频谱截止频率：假无损检测用。解码 3 段（25%/50%/75%，各 5 秒），
    /// 每窗 4096 点 Hann + FFT，找能量高于峰值 -60dB 的最高频点；
    /// 取全部窗口截止频率的 90 分位——真无损偶有高频、假无损从不
    /// 超过转码时的截止线，90 分位既抗静音段干扰又不被个别瞬态带偏。
    /// 返回 map：cutoffHz（90 分位）、sampleRate、windows（窗口数）。
    private fun spectralCutoff(id: Long, path: String, result: MethodChannel.Result) {
        submit(analysisExecutor, {
            result.error("BUSY", "too many pending operations", null)
        }) {
            try {
                result.success(doSpectralCutoff(id, path))
            } catch (e: Exception) {
                result.error("SPECTRAL_ERROR", e.message, null)
            }
        }
    }

    /// 响度统计：解码 3 段（25%/50%/75%，各 5 秒），400ms 窗
    /// 算 RMS，绝对门限 -60dBFS 滤静音、相对门限 -10dB 滤
    /// 弱段（近似 BS.1770 门控），能量平均得综合响度；
    /// 峰值取三段最大。返回 rmsDb / peakDb（dBFS）。
    private fun loudnessStats(id: Long, path: String, result: MethodChannel.Result) {
        submit(analysisExecutor, {
            result.error("BUSY", "too many pending operations", null)
        }) {
            try {
                result.success(doLoudnessStats(id, path))
            } catch (e: Exception) {
                result.error("LOUDNESS_ERROR", e.message, null)
            }
        }
    }

    private fun doLoudnessStats(id: Long, path: String): Map<String, Any> {
        val windowEnergies = mutableListOf<Double>()
        var peak = 0.0
        for (f in doubleArrayOf(0.25, 0.5, 0.75)) {
            val seg = decodeMonoSegment(id, path, f, 5)
            val win = (seg.sampleRate * 0.4).toInt().coerceAtLeast(1)
            var pos = 0
            while (pos + win <= seg.filled) {
                var sum = 0.0
                for (i in pos until pos + win) {
                    val v = seg.samples[i].toDouble()
                    sum += v * v
                    val a = kotlin.math.abs(v)
                    if (a > peak) peak = a
                }
                windowEnergies.add(sum / win)
                pos += win
            }
        }
        if (windowEnergies.isEmpty() || peak <= 0.0) {
            throw IllegalStateException("decoded too few samples")
        }
        val absGate = 1e-6 // -60 dBFS 能量
        val gated = windowEnergies.filter { it > absGate }
        val pool = if (gated.isEmpty()) windowEnergies else gated
        val ungated = pool.average()
        val relGate = ungated * 0.1 // -10 dB
        val kept = pool.filter { it > relGate }
        val meanEnergy = (if (kept.isEmpty()) pool else kept).average()
        val rmsDb = 10.0 * kotlin.math.log10(meanEnergy.coerceAtLeast(1e-12))
        val peakDb = 20.0 * kotlin.math.log10(peak.coerceAtLeast(1e-6))
        return mapOf("rmsDb" to rmsDb, "peakDb" to peakDb)
    }

    private fun doSpectralCutoff(id: Long, path: String): Map<String, Any> {
        val cutoffs = mutableListOf<Double>()
        var sampleRate = 0
        for (f in doubleArrayOf(0.25, 0.5, 0.75)) {
            val seg = decodeMonoSegment(id, path, f, 5)
            sampleRate = seg.sampleRate
            cutoffs.addAll(spectralCutoffsOfSegment(seg))
        }
        if (cutoffs.isEmpty()) throw IllegalStateException("decoded too few samples")
        cutoffs.sort()
        val idx = ((cutoffs.size - 1) * 0.9).toInt()
        return mapOf(
            "cutoffHz" to cutoffs[idx],
            "sampleRate" to sampleRate,
            "windows" to cutoffs.size
        )
    }

    /// 单段各窗口的截止频率：4096 点 Hann + FFT，截止频点为能量高于
    /// 窗口峰值 -60dB（0.1%）的最高 bin 对应频率。
    private fun spectralCutoffsOfSegment(seg: MonoSegment): List<Double> {
        val n = 4096
        val hop = 2048
        val re = DoubleArray(n)
        val im = DoubleArray(n)
        val win = DoubleArray(n) { i ->
            0.5 - 0.5 * kotlin.math.cos(2.0 * kotlin.math.PI * i / (n - 1))
        }
        val out = mutableListOf<Double>()
        var pos = 0
        while (pos + n <= seg.filled) {
            for (i in 0 until n) {
                re[i] = seg.samples[pos + i] * win[i]
                im[i] = 0.0
            }
            fft(re, im, n)
            var peak = 0.0
            val mag = DoubleArray(n / 2)
            for (b in 1 until n / 2) {
                val m = kotlin.math.sqrt(re[b] * re[b] + im[b] * im[b])
                mag[b] = m
                if (m > peak) peak = m
            }
            if (peak > 0.0) {
                val thresh = peak * 0.001 // -60dB
                var cutoffBin = 0
                for (b in n / 2 - 1 downTo 1) {
                    if (mag[b] > thresh) { cutoffBin = b; break }
                }
                if (cutoffBin > 0) {
                    out.add(cutoffBin * seg.sampleRate.toDouble() / n)
                }
            }
            pos += hop
        }
        return out
    }

    private fun doChromaFingerprint(id: Long, path: String): Map<String, Any> {
        val out = mutableListOf<Double>()
        var windows = 0
        for (f in doubleArrayOf(0.25, 0.5, 0.75)) {
            val seg = decodeMonoSegment(id, path, f, 5)
            out.addAll(chromaOfSegment(seg).toList())
            windows++
        }
        return mapOf("chroma" to out, "windows" to windows)
    }

    /// 单段 5 秒音频的 12 维 chroma 向量（L2 归一化）。
    /// 分窗 4096 Hann + FFT，频点按最近 MIDI 音高折叠到 12 音级，
    /// 只统计 55Hz~4kHz（音乐音高主要区间）。
    private fun chromaOfSegment(seg: MonoSegment): DoubleArray {
        val n = 4096
        val hop = 2048
        val chroma = DoubleArray(12)
        val re = DoubleArray(n)
        val im = DoubleArray(n)
        val win = DoubleArray(n) { i ->
            0.5 - 0.5 * kotlin.math.cos(2.0 * kotlin.math.PI * i / (n - 1))
        }
        var pos = 0
        var frames = 0
        while (pos + n <= seg.filled) {
            for (i in 0 until n) {
                re[i] = seg.samples[pos + i] * win[i]
                im[i] = 0.0
            }
            fft(re, im, n)
            for (b in 1 until n / 2) {
                val mag = kotlin.math.sqrt(re[b] * re[b] + im[b] * im[b])
                if (mag <= 0.0) continue
                val freq = b * seg.sampleRate.toDouble() / n
                if (freq < 55.0 || freq > 4096.0) continue
                val midi = 69.0 + 12.0 * kotlin.math.log2(freq / 440.0)
                val pc = ((kotlin.math.round(midi).toInt() % 12) + 12) % 12
                chroma[pc] += mag
            }
            pos += hop
            frames++
        }
        if (frames == 0) throw IllegalStateException("decoded too few samples")
        var norm = 0.0
        for (v in chroma) norm += v * v
        norm = kotlin.math.sqrt(norm)
        if (norm > 0.0) for (i in chroma.indices) chroma[i] /= norm
        return chroma
    }
}

/// 歌词文本解码：BOM 判 UTF-8/UTF-16，严格 UTF-8 失败回退 GB18030。
/// 回退不能用 GBK：藏文等字符在 GB18030 里是四字节序列（如 ANU
/// 《1376》《FLY》的 .lrc），GBK 解不了会整段变替换符；GB18030
/// 是 GBK 超集，旧 GBK 歌词照常解。
internal fun decodeLyricsText(bytes: ByteArray): String? {
    if (bytes.size >= 3 && bytes[0] == 0xEF.toByte() &&
        bytes[1] == 0xBB.toByte() && bytes[2] == 0xBF.toByte()) {
        return String(bytes, 3, bytes.size - 3, Charsets.UTF_8)
    }
    if (bytes.size >= 2 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xFE.toByte()) {
        return String(bytes, 2, bytes.size - 2, Charsets.UTF_16LE)
    }
    if (bytes.size >= 2 && bytes[0] == 0xFE.toByte() && bytes[1] == 0xFF.toByte()) {
        return String(bytes, 2, bytes.size - 2, Charsets.UTF_16BE)
    }
    return try {
        val dec = Charsets.UTF_8.newDecoder()
            .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
        dec.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
    } catch (_: Exception) {
        try { String(bytes, charset("GB18030")) } catch (_: Exception) { null }
    }
}
