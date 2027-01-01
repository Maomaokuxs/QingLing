package com.qingling.app

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.util.Log
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream

/// 数据目录原生层：统一存放结构（回收站/备份/清单）的读写。
///
/// 两种根：
/// - default：Download/清聆/，走 MediaStore Downloads 集合
///   （RELATIVE_PATH），无感写入、不用授权，卸载不丢。
///   Android 9 及以下回退直接文件路径。
/// - custom：用户用系统选择器选的目录，走 SAF 目录授权
///   （持久保存），DocumentsContract 操作。
///
/// 回收站音频以 application/octet-stream 写入，避免被媒体库
/// 当歌曲索引；每个子目录放 .nomedia，文件系统直扫也会跳过。
object DataDir {
    private const val TAG = "song_dedup"
    private const val DEFAULT_REL = "Download/清聆"

    sealed class Root {
        object Default : Root()
        data class Custom(val treeUri: Uri) : Root()
    }

    fun parseRoot(desc: Map<String, Any?>?): Root {
        if (desc != null && desc["type"] == "custom") {
            val uri = desc["uri"] as? String
            if (!uri.isNullOrEmpty()) return Root.Custom(Uri.parse(uri))
        }
        return Root.Default
    }

    // ---------- 通用操作 ----------

    fun ensureStructure(ctx: Context, root: Root, subs: List<String>): Boolean {
        var ok = true
        for (sub in subs) {
            // .nomedia 同时起到建目录与防媒体库扫描两个作用。
            // 去重三层（2026-12-25 脚本实测：每次卸载重装多一个
            // 「.nomedia (1)」——旧 .nomedia 属主是旧 uid，未授权时
            // MediaStore 查询看不见它，直接 insert 被自动改名）：
            // 1. 先清掉自己名下的 .nomedia (n) 变体（查询只看得见
            //    自有记录，删的必然是自己的，不误删别人的）；
            // 2. 自有记录或文件系统层已有 .nomedia 就不重建；
            // 3. 仍要建时看 insert 后实际落名，被改名说明已有同名
            //    文件挡路（旧属主的 .nomedia 本身有效），删掉刚建的
            //    变体，净增殖为零。
            if (root is Root.Default) deleteOwnVariants(ctx, root, sub, ".nomedia")
            if (exists(ctx, root, sub, ".nomedia")) continue
            if (root is Root.Default &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                defaultFile(sub, ".nomedia").exists()
            ) continue
            ok = writeNomedia(ctx, root, sub) && ok
        }
        return ok
    }

    /// 建 .nomedia；若实际落名被改成变体（已有不可见的同名文件），
    /// 删掉刚建的变体并视为成功——挡路的那个 .nomedia 本身就有效。
    private fun writeNomedia(ctx: Context, root: Root, sub: String): Boolean {
        return try {
            val opened = openOutputEx(ctx, root, sub, ".nomedia") ?: return false
            opened.stream.use { it.flush() }
            if (opened.actualName != null && opened.actualName != ".nomedia") {
                Log.w(TAG, "datadir .nomedia in $sub landed as " +
                    "${opened.actualName}, removing own duplicate")
                opened.uri?.let { uri ->
                    try {
                        when (root) {
                            is Root.Default ->
                                ctx.contentResolver.delete(uri, null, null)
                            is Root.Custom ->
                                DocumentsContract.deleteDocument(
                                    ctx.contentResolver, uri)
                        }
                    } catch (_: Exception) {
                    }
                }
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "datadir write .nomedia $sub: ${e.message}")
            false
        }
    }

    /// 删自有记录里「name (n)」变体。默认根的 MediaStore 查询只
    /// 返回自有记录（未授权时），所以删的必然是自己的旧副本；
    /// 自定义根不走这里（SAF 查询看得见全部，exists 已可靠）。
    private fun deleteOwnVariants(ctx: Context, root: Root, sub: String, name: String) {
        try {
            val variant = Regex("^" + Regex.escape(name) + " \\(\\d+\\)$")
            for (entry in list(ctx, root, sub)) {
                val n = entry["name"] as? String ?: continue
                if (variant.matches(n)) delete(ctx, root, sub, n)
            }
        } catch (e: Exception) {
            Log.w(TAG, "datadir variant cleanup $sub/$name: ${e.message}")
        }
    }

    /// 打开数据目录内文件的只读 FD（回收站封面读取用）。
    fun openFileDescriptor(
        ctx: Context, root: Root, sub: String, name: String
    ): ParcelFileDescriptor? {
        return try {
            when (root) {
                is Root.Default -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        val q = defaultQuery(ctx, sub, name) ?: return null
                        ctx.contentResolver.openFileDescriptor(q.first, "r")
                    } else {
                        val f = defaultFile(sub, name)
                        if (f.exists()) ParcelFileDescriptor.open(
                            f, ParcelFileDescriptor.MODE_READ_ONLY) else null
                    }
                }
                is Root.Custom -> {
                    val uri = safFindFile(ctx, root.treeUri, sub, name)
                        ?: return null
                    ctx.contentResolver.openFileDescriptor(uri, "r")
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "datadir openFd $sub/$name: ${e.message}")
            null
        }
    }

    /// 原子写文本：先写临时名并验大小，再备份旧文件、改名
    /// 替换、删备份；任一步失败回滚旧文件，绝不先删后写
    /// 把唯一副本暴露在写一半的窗口里。
    fun writeText(ctx: Context, root: Root, sub: String, name: String, content: String): Boolean {
        val bytes = content.toByteArray(Charsets.UTF_8)
        val stamp = System.nanoTime()
        val tmp = ".tmp-$name-$stamp"
        val bak = ".tmp-bak-$name-$stamp"
        return try {
            if (!writeBytes(ctx, root, sub, tmp, bytes)) return false
            if (sizeOf(ctx, root, sub, tmp) != bytes.size.toLong()) {
                delete(ctx, root, sub, tmp)
                deleteOwnVariants(ctx, root, sub, tmp)
                return false
            }
            val hadOld = exists(ctx, root, sub, name)
            if (hadOld && !rename(ctx, root, sub, name, bak)) {
                delete(ctx, root, sub, tmp)
                return false
            }
            if (!rename(ctx, root, sub, tmp, name) ||
                sizeOf(ctx, root, sub, name) != bytes.size.toLong()
            ) {
                delete(ctx, root, sub, name)
                delete(ctx, root, sub, tmp)
                if (hadOld) rename(ctx, root, sub, bak, name)
                return false
            }
            if (hadOld) delete(ctx, root, sub, bak)
            true
        } catch (e: Exception) {
            Log.w(TAG, "datadir writeText atomic $sub/$name: ${e.message}")
            try { delete(ctx, root, sub, tmp) } catch (_: Exception) {}
            // 旧文件已改名备份、正名缺失时尝试回滚
            try {
                if (!exists(ctx, root, sub, name) && exists(ctx, root, sub, bak)) {
                    rename(ctx, root, sub, bak, name)
                }
            } catch (_: Exception) {}
            false
        }
    }

    /// 同目录改名；只有落名与目标名完全一致才算成功，
    /// 被 provider 自动改成变体名视为失败并清理变体。
    private fun rename(
        ctx: Context, root: Root, sub: String, from: String, to: String
    ): Boolean {
        return try {
            when (root) {
                is Root.Default -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                        val src = defaultFile(sub, from)
                        val dst = defaultFile(sub, to)
                        src.exists() && src.renameTo(dst)
                    } else {
                        val q = defaultQuery(ctx, sub, from) ?: return false
                        val v = ContentValues().apply {
                            put(MediaStore.Downloads.DISPLAY_NAME, to)
                        }
                        if (ctx.contentResolver.update(q.first, v, null, null) <= 0) {
                            false
                        } else if (displayNameOf(ctx, q.first) == to) {
                            true
                        } else {
                            // 落成变体名：删掉这份，调用方回滚
                            try {
                                ctx.contentResolver.delete(q.first, null, null)
                            } catch (_: Exception) {}
                            false
                        }
                    }
                }
                is Root.Custom -> {
                    val uri = safFindFile(ctx, root.treeUri, sub, from)
                        ?: return false
                    val renamed = DocumentsContract.renameDocument(
                        ctx.contentResolver, uri, to
                    ) ?: return false
                    if (safDisplayName(ctx, renamed) == to) {
                        true
                    } else {
                        try {
                            DocumentsContract.deleteDocument(
                                ctx.contentResolver, renamed)
                        } catch (_: Exception) {}
                        false
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "datadir rename $sub/$from->$to: ${e.message}")
            false
        }
    }

    fun readText(ctx: Context, root: Root, sub: String, name: String): String? {
        return try {
            // 文本文件（清单/备份元数据）设 32MB 上限流式读：
            // 整文件 readBytes 遇到异常大文件直接 OOM。
            openInput(ctx, root, sub, name)?.use { input ->
                val limit = 32 * 1024 * 1024
                val buf = ByteArray(8192)
                val out = java.io.ByteArrayOutputStream()
                var n: Int
                while (input.read(buf).also { n = it } != -1) {
                    if (out.size() + n > limit) {
                        Log.w(TAG, "datadir readText $sub/$name too large")
                        return null
                    }
                    out.write(buf, 0, n)
                }
                out.toString(Charsets.UTF_8.name())
            }
        } catch (e: Exception) {
            Log.w(TAG, "datadir readText $sub/$name: ${e.message}")
            null
        }
    }

    fun copyIn(ctx: Context, root: Root, sub: String, name: String, srcPath: String): Boolean {
        return try {
            val src = File(srcPath)
            if (!src.exists()) return false
            FileInputStream(src).use { input ->
                openOutput(ctx, root, sub, name)?.use { out ->
                    input.copyTo(out, 64 * 1024)
                    out.flush()
                } ?: return false
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "datadir copyIn $sub/$name: ${e.message}")
            false
        }
    }

    fun copyOut(ctx: Context, root: Root, sub: String, name: String, destPath: String): Boolean {
        return try {
            val dest = File(destPath)
            dest.parentFile?.mkdirs()
            openInput(ctx, root, sub, name)?.use { input ->
                FileOutputStream(dest).use { out ->
                    input.copyTo(out, 64 * 1024)
                    out.flush()
                }
            } ?: return false
            true
        } catch (e: Exception) {
            Log.w(TAG, "datadir copyOut $sub/$name: ${e.message}")
            false
        }
    }

    fun delete(ctx: Context, root: Root, sub: String, name: String): Boolean {
        return try {
            when (root) {
                is Root.Default -> defaultDelete(ctx, sub, name)
                is Root.Custom -> {
                    val uri = safFindFile(ctx, root.treeUri, sub, name) ?: return true
                    DocumentsContract.deleteDocument(ctx.contentResolver, uri)
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "datadir delete $sub/$name: ${e.message}")
            false
        }
    }

    fun exists(ctx: Context, root: Root, sub: String, name: String): Boolean =
        sizeOf(ctx, root, sub, name) != null

    fun sizeOf(ctx: Context, root: Root, sub: String, name: String): Long? {
        return try {
            when (root) {
                is Root.Default -> defaultQuery(ctx, sub, name)?.second
                is Root.Custom -> {
                    val uri = safFindFile(ctx, root.treeUri, sub, name) ?: return null
                    safSize(ctx, uri)
                }
            }
        } catch (e: Exception) {
            null
        }
    }

    /// 列目录：失败向上抛，绝不装作空目录——清扫/搬移
    /// 拿空表会误判无文件而删/漏。临时文件不对外列出。
    fun list(ctx: Context, root: Root, sub: String): List<Map<String, Any>> {
        val entries = when (root) {
            is Root.Default -> defaultList(ctx, sub)
            is Root.Custom -> safList(ctx, root.treeUri, sub)
        }
        return entries.filter {
            !(it["name"] as? String ?: "").startsWith(".tmp-")
        }
    }

    /// 把 from 根三个子目录的文件搬到 to 根：逐个复制、校验大小，
    /// 全部成功才删旧；任一失败返回 false 且旧文件原样保留
    /// （已复制到新位置的副本留着，下次搬移会覆盖，不丢数据）。
    fun moveBetween(ctx: Context, from: Root, to: Root, subs: List<String>): Boolean {
        try {
            ensureStructure(ctx, to, subs)
            val moved = mutableListOf<Pair<String, String>>()
            for (sub in subs) {
                for (entry in list(ctx, from, sub)) {
                    val name = entry["name"] as String
                    if (name == ".nomedia") continue
                    val size = (entry["size"] as Number).toLong()
                    if (sizeOf(ctx, to, sub, name) == size) {
                        moved.add(sub to name)
                        continue
                    }
                    val ok = try {
                        openInput(ctx, from, sub, name)?.use { input ->
                            openOutput(ctx, to, sub, name)?.use { out ->
                                input.copyTo(out, 64 * 1024)
                                out.flush()
                            } ?: return false
                        } ?: return false
                        true
                    } catch (e: Exception) {
                        Log.w(TAG, "datadir move $sub/$name: ${e.message}")
                        false
                    }
                    if (!ok || sizeOf(ctx, to, sub, name) != size) return false
                    moved.add(sub to name)
                }
            }
            // 全部校验通过才删旧
            for ((sub, name) in moved) {
                delete(ctx, from, sub, name)
            }
            return true
        } catch (e: Exception) {
            Log.w(TAG, "datadir moveBetween: ${e.message}")
            return false
        }
    }

    private fun writeBytes(ctx: Context, root: Root, sub: String, name: String, bytes: ByteArray): Boolean {
        return try {
            val opened = openOutputEx(ctx, root, sub, name) ?: return false
            opened.stream.use { out ->
                out.write(bytes)
                out.flush()
            }
            if (opened.actualName != null && opened.actualName != name) {
                // 有看不见的同名文件挡路，数据落在变体名下；不删
                // （宁可漏过不可误删），上层回读校验会判失败重试，
                // 重试前 openOutputEx 会清掉自有变体，不增殖。
                Log.w(TAG, "datadir write $sub/$name landed as ${opened.actualName}")
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "datadir write $sub/$name: ${e.message}")
            false
        }
    }

    private fun openInput(ctx: Context, root: Root, sub: String, name: String): InputStream? {
        return when (root) {
            is Root.Default -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val q = defaultQuery(ctx, sub, name) ?: return null
                    ctx.contentResolver.openInputStream(q.first)
                } else {
                    val f = defaultFile(sub, name)
                    if (f.exists()) FileInputStream(f) else null
                }
            }
            is Root.Custom -> {
                val uri = safFindFile(ctx, root.treeUri, sub, name) ?: return null
                ctx.contentResolver.openInputStream(uri)
            }
        }
    }

    /// 打开输出流的结果：流 + 记录 uri + 实际落名（MediaStore/SAF
    /// 遇同名文件会自动改名成「name (1)」，落名与请求名不一致即
    /// 说明有看不见的同名文件挡路，调用方据此处理）。
    private class Opened(
        val stream: OutputStream,
        val uri: Uri?,
        val actualName: String?
    )

    private fun openOutput(ctx: Context, root: Root, sub: String, name: String): OutputStream? =
        openOutputEx(ctx, root, sub, name)?.stream

    /// 打开输出流（覆盖写）：已存在先删再建，避免 MediaStore 自动改名。
    /// 自有的「name (n)」变体一并删掉，免得重试时变体越积越多。
    private fun openOutputEx(ctx: Context, root: Root, sub: String, name: String): Opened? {
        return when (root) {
            is Root.Default -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    defaultDelete(ctx, sub, name)
                    deleteOwnVariants(ctx, root, sub, name)
                    val values = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, name)
                        put(MediaStore.Downloads.MIME_TYPE, mimeFor(name))
                        put(MediaStore.Downloads.RELATIVE_PATH, "$DEFAULT_REL/$sub")
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = ctx.contentResolver.insert(
                        MediaStore.Downloads.EXTERNAL_CONTENT_URI, values
                    ) ?: return null
                    val out = ctx.contentResolver.openOutputStream(uri)
                    if (out == null) {
                        // 打开失败要删掉刚 insert 的 pending 记录，
                        // 否则留一条永远 pending 的残文件。
                        try { ctx.contentResolver.delete(uri, null, null) }
                        catch (_: Exception) {}
                        return null
                    }
                    // 写完清 IS_PENDING：包一层，close 时更新
                    val stream = PendingOutputStream(out) {
                        try {
                            val v = ContentValues().apply {
                                put(MediaStore.Downloads.IS_PENDING, 0)
                            }
                            ctx.contentResolver.update(uri, v, null, null)
                        } catch (_: Exception) {
                        }
                    }
                    Opened(stream, uri, displayNameOf(ctx, uri) ?: name)
                } else {
                    val f = defaultFile(sub, name)
                    f.parentFile?.mkdirs()
                    Opened(FileOutputStream(f), Uri.fromFile(f), name)
                }
            }
            is Root.Custom -> {
                val subUri = safEnsureSub(ctx, root.treeUri, sub) ?: return null
                val existing = safFindChild(ctx, subUri, name)
                if (existing != null) {
                    // SAF 覆盖写用 "wt" 截断
                    val out = ctx.contentResolver.openOutputStream(existing, "wt")
                        ?: return null
                    return Opened(out, existing, name)
                }
                val created = DocumentsContract.createDocument(
                    ctx.contentResolver, subUri, mimeFor(name), name
                ) ?: return null
                val out = ctx.contentResolver.openOutputStream(created, "wt")
                if (out == null) {
                    try {
                        DocumentsContract.deleteDocument(ctx.contentResolver, created)
                    } catch (_: Exception) {}
                    return null
                }
                Opened(out, created, safDisplayName(ctx, created) ?: name)
            }
        }
    }

    private fun displayNameOf(ctx: Context, uri: Uri): String? {
        return try {
            ctx.contentResolver.query(
                uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null
            )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        } catch (_: Exception) {
            null
        }
    }

    private fun safDisplayName(ctx: Context, uri: Uri): String? {
        return try {
            ctx.contentResolver.query(
                uri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null, null, null
            )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        } catch (_: Exception) {
            null
        }
    }

    private class PendingOutputStream(
        private val inner: OutputStream,
        private val onClose: () -> Unit
    ) : OutputStream() {
        private var closed = false
        override fun write(b: Int) = inner.write(b)
        override fun write(b: ByteArray, off: Int, len: Int) = inner.write(b, off, len)
        override fun flush() = inner.flush()
        override fun close() {
            // 防重复 close：onClose（清 IS_PENDING）只跑一次，
            // 重复清无害但重复关底层流在部分 provider 上抛错。
            if (closed) return
            closed = true
            try {
                inner.close()
            } finally {
                onClose()
            }
        }
    }

    private fun mimeFor(name: String): String = when {
        name.endsWith(".txt") -> "text/plain"
        name.endsWith(".json") -> "application/json"
        // 回收站音频用 octet-stream，避免被媒体库当歌曲索引
        else -> "application/octet-stream"
    }

    // ---------- 默认根：MediaStore Downloads ----------

    private fun defaultFile(sub: String, name: String): File {
        val dl = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        return File(dl, "清聆/$sub/$name")
    }

    /// 返回 (uri, size)，不存在返回 null。
    private fun defaultQuery(ctx: Context, sub: String, name: String): Pair<Uri, Long>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val f = defaultFile(sub, name)
            return if (f.exists()) Uri.fromFile(f) to f.length() else null
        }
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val projection = arrayOf(MediaStore.Downloads._ID, MediaStore.Downloads.SIZE)
        // RELATIVE_PATH 在库里带尾斜杠，两种都匹配
        val selection =
            "${MediaStore.Downloads.RELATIVE_PATH} IN (?, ?) AND ${MediaStore.Downloads.DISPLAY_NAME} = ?"
        val args = arrayOf("$DEFAULT_REL/$sub/", "$DEFAULT_REL/$sub", name)
        ctx.contentResolver.query(collection, projection, selection, args, null)?.use { c ->
            if (c.moveToFirst()) {
                val id = c.getLong(0)
                val size = if (c.isNull(1)) 0L else c.getLong(1)
                return ContentUris.withAppendedId(collection, id) to size
            }
        }
        return null
    }

    private fun defaultDelete(ctx: Context, sub: String, name: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val f = defaultFile(sub, name)
            return if (f.exists()) f.delete() else true
        }
        val q = defaultQuery(ctx, sub, name) ?: return true
        return ctx.contentResolver.delete(q.first, null, null) > 0
    }

    private fun defaultList(ctx: Context, sub: String): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val dir = defaultFile(sub, "").parentFile
            if (dir == null || !dir.exists()) return emptyList()
            val files = dir.listFiles()
                ?: throw IllegalStateException("list $sub failed")
            return files.filter { it.isFile }.map {
                mapOf("name" to it.name, "size" to it.length())
            }
        }
        val out = mutableListOf<Map<String, Any>>()
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val projection = arrayOf(
            MediaStore.Downloads.DISPLAY_NAME, MediaStore.Downloads.SIZE
        )
        val selection = "${MediaStore.Downloads.RELATIVE_PATH} IN (?, ?)"
        val args = arrayOf("$DEFAULT_REL/$sub/", "$DEFAULT_REL/$sub")
        val cursor = ctx.contentResolver.query(
            collection, projection, selection, args, null
        ) ?: throw IllegalStateException("list $sub query failed")
        cursor.use { c ->
            while (c.moveToNext()) {
                val name = c.getString(0) ?: continue
                val size = if (c.isNull(1)) 0L else c.getLong(1)
                out.add(mapOf("name" to name, "size" to size))
            }
        }
        return out
    }

    // ---------- 自定义根：SAF ----------

    private fun safRootDocUri(treeUri: Uri): Uri {
        val docId = DocumentsContract.getTreeDocumentId(treeUri)
        return DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
    }

    /// 在父目录下按名找子项，返回其 document uri。
    private fun safFindChild(ctx: Context, parentDocUri: Uri, name: String): Uri? {
        val parentId = DocumentsContract.getDocumentId(parentDocUri)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            parentDocUri, parentId
        )
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME
        )
        val cursor = ctx.contentResolver.query(childrenUri, projection, null, null, null)
            ?: throw IllegalStateException("saf list children failed")
        cursor.use { c ->
            while (c.moveToNext()) {
                if (c.getString(1) == name) {
                    return DocumentsContract.buildDocumentUriUsingTree(
                        parentDocUri, c.getString(0)
                    )
                }
            }
        }
        return null
    }

    private fun safEnsureSub(ctx: Context, treeUri: Uri, sub: String): Uri? {
        val rootDoc = safRootDocUri(treeUri)
        safFindChild(ctx, rootDoc, sub)?.let { return it }
        return try {
            DocumentsContract.createDocument(
                ctx.contentResolver, rootDoc,
                DocumentsContract.Document.MIME_TYPE_DIR, sub
            )
        } catch (e: Exception) {
            Log.w(TAG, "datadir saf mkdir $sub: ${e.message}")
            null
        }
    }

    private fun safFindFile(ctx: Context, treeUri: Uri, sub: String, name: String): Uri? {
        val rootDoc = safRootDocUri(treeUri)
        val subUri = safFindChild(ctx, rootDoc, sub) ?: return null
        return safFindChild(ctx, subUri, name)
    }

    private fun safSize(ctx: Context, uri: Uri): Long? {
        val projection = arrayOf(DocumentsContract.Document.COLUMN_SIZE)
        ctx.contentResolver.query(uri, projection, null, null, null)?.use { c ->
            if (c.moveToFirst() && !c.isNull(0)) return c.getLong(0)
        }
        return null
    }

    private fun safList(ctx: Context, treeUri: Uri, sub: String): List<Map<String, Any>> {
        val rootDoc = safRootDocUri(treeUri)
        val subUri = safFindChild(ctx, rootDoc, sub) ?: return emptyList()
        val subId = DocumentsContract.getDocumentId(subUri)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(subUri, subId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_MIME_TYPE
        )
        val out = mutableListOf<Map<String, Any>>()
        val cursor = ctx.contentResolver.query(childrenUri, projection, null, null, null)
            ?: throw IllegalStateException("saf list $sub failed")
        cursor.use { c ->
            while (c.moveToNext()) {
                if (c.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) continue
                val name = c.getString(0) ?: continue
                val size = if (c.isNull(1)) 0L else c.getLong(1)
                out.add(mapOf("name" to name, "size" to size))
            }
        }
        return out
    }

    /// SAF tree uri 转展示路径：primary:Documents/清聆 → /storage/emulated/0/Documents/清聆
    fun displayPathForTree(treeUri: Uri): String {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val parts = docId.split(":", limit = 2)
            if (parts.size == 2 && parts[0] == "primary") {
                if (parts[1].isEmpty()) "/storage/emulated/0"
                else "/storage/emulated/0/${parts[1]}"
            } else {
                docId
            }
        } catch (_: Exception) {
            treeUri.toString()
        }
    }
}
