package com.qingling.app

import android.app.Activity
import android.app.RecoverableSecurityException
import android.content.IntentSender
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.ArrayDeque
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/// 删除通道：歌曲与 LRC 删除（系统确认结果经 onActivityResult 回传）。
///
/// 待回传结果排队串行：系统确认框一次只能弹一个，后来的删除请求
/// 入队等前一个回来再发，不再单槽覆盖把旧 result 弄丢。
/// 查 MediaStore / 直接删文件跑后台线程池，不堵主线程；
/// 弹系统确认切回主线程。
internal class DeleteChannel(private val activity: Activity) {
    private val deleteRequestCode = 1001
    private val mainHandler = Handler(Looper.getMainLooper())

    private val ioExecutor = ThreadPoolExecutor(
        1, 1, 30, TimeUnit.SECONDS, ArrayBlockingQueue(16),
    ) { r -> Thread(r, "qingling-delete").apply { isDaemon = true } }

    /// 一个待系统确认的删除任务。
    private class PendingJob(
        val uris: List<Uri>,
        val deletePaths: List<String>,
        val directDeleted: List<String>,
        val result: MethodChannel.Result,
    )

    private val shutdownFlag = AtomicBoolean(false)

    /// 结果只回一次：shutdown 与系统确认、异常与成功竞态时
    /// 后到者静默丢弃，避免 MethodChannel 双回崩溃。
    private class OnceResult(private val inner: MethodChannel.Result) :
        MethodChannel.Result {
        private val done = AtomicBoolean(false)
        override fun success(result: Any?) {
            if (done.compareAndSet(false, true)) inner.success(result)
        }
        override fun error(c: String, m: String?, d: Any?) {
            if (done.compareAndSet(false, true)) inner.error(c, m, d)
        }
        override fun notImplemented() {
            if (done.compareAndSet(false, true)) inner.notImplemented()
        }
    }

    // 以下三项只在主线程读写。
    private var activeJob: PendingJob? = null
    private val queuedJobs = ArrayDeque<PendingJob>()

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, NativeChannels.DELETE)
            .setMethodCallHandler { call, rawResult ->
                val result = OnceResult(MainThreadResult(rawResult, mainHandler))
                when (call.method) {
                    "deleteSongs" -> {
                        @Suppress("UNCHECKED_CAST")
                        val ids = (call.argument<List<Int>>("ids") ?: emptyList())
                        val paths = (call.argument<List<String>>("paths") ?: emptyList())
                        submit(result) { handleDelete(ids, paths, result) }
                    }
                    "deleteLrcFiles" -> {
                        val ids = (call.argument<List<Number>>("ids") ?: emptyList())
                            .map { it.toLong() }
                        val paths = (call.argument<List<String>>("paths") ?: emptyList())
                        submit(result) { deleteLrcFiles(ids, paths, result) }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun submit(result: MethodChannel.Result, block: () -> Unit) {
        if (shutdownFlag.get()) {
            result.error("CANCELLED", "activity destroyed", null)
            return
        }
        try {
            ioExecutor.execute {
                try {
                    block()
                } catch (e: Exception) {
                    result.error("DELETE_ERROR", e.message, null)
                }
            }
        } catch (_: RejectedExecutionException) {
            result.error("BUSY", "too many pending delete operations", null)
        }
    }

    fun shutdown() {
        if (!shutdownFlag.compareAndSet(false, true)) return
        ioExecutor.shutdownNow()
        mainHandler.post {
            activeJob?.result?.error("CANCELLED", "activity destroyed", null)
            activeJob = null
            while (true) {
                val job = queuedJobs.poll() ?: break
                job.result.error("CANCELLED", "activity destroyed", null)
            }
        }
    }

    /// 系统删除确认结果回传；不是本通道的 requestCode 返回 false。
    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        if (requestCode != deleteRequestCode) return false
        val job = activeJob
        activeJob = null
        if (job != null) {
            if (resultCode == Activity.RESULT_OK) {
                job.result.success(job.deletePaths)
            } else {
                // 用户取消：MediaStore 部分没删，但直接删除的已经删了，如实返回
                job.result.success(job.directDeleted)
            }
        }
        launchNext()
        return true
    }

    /// 主线程：把任务入队；没有正在弹的确认框就立刻发下一个。
    private fun enqueue(job: PendingJob) {
        mainHandler.post {
            if (shutdownFlag.get()) {
                job.result.error("CANCELLED", "activity destroyed", null)
                return@post
            }
            queuedJobs.add(job)
            launchNext()
        }
    }

    /// 主线程：发队首任务的系统删除确认。
    private fun launchNext() {
        // API 29 没有 createDeleteRequest，确认任务由
        // launchNextApi29 轮询发射，这里绝不能碰新 API。
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        if (activeJob != null) return
        val job = queuedJobs.poll() ?: return
        // MediaStore.createDeleteRequest 是 Android 11（API 30）才有的，
        // 调用方已按版本分流，走到这里必然 >= R。
        try {
            val pendingIntent =
                MediaStore.createDeleteRequest(activity.contentResolver, job.uris)
            activeJob = job
            activity.startIntentSenderForResult(
                pendingIntent.intentSender,
                deleteRequestCode,
                null, 0, 0, 0, null
            )
        } catch (e: Exception) {
            job.result.error("DELETE_ERROR", e.message, null)
            launchNext()
        }
    }

    /// 按路径查 .lrc 的 MediaStore.Files id，查不到返回 0。
    private fun lrcIdForPath(path: String): Long {
        if (path.isEmpty()) return 0
        return try {
            activity.contentResolver.query(
                MediaStore.Files.getContentUri("external"),
                arrayOf(MediaStore.Files.FileColumns._ID),
                "${MediaStore.Files.FileColumns.DATA}=?",
                arrayOf(path), null
            )?.use { c -> if (c.moveToFirst()) c.getLong(0) else 0L } ?: 0L
        } catch (_: Exception) {
            0L
        }
    }

    /// Android 10（API 29）没有 createDeleteRequest（API 30 才有，
    /// 旧代码在 Q 分支调它必崩 NoSuchMethodError）：回退逐个
    /// ContentResolver.delete；删不动（无属主权限）时系统抛
    /// RecoverableSecurityException，拿它的 IntentSender 弹
    /// 用户确认，确认后重试该条。返回实际删掉的路径。
    /// 跑在后台线程，弹确认需切主线程并等结果，故用闩等待；
    /// 同一时刻只处理一个删除任务（ioExecutor 单线程），不并发弹框。
    private fun deleteViaResolverApi29(
        uris: List<Uri>,
        paths: List<String>,
    ): List<String> {
        val deleted = mutableListOf<String>()
        for ((uri, path) in uris.zip(paths)) {
            try {
                if (activity.contentResolver.delete(uri, null, null) > 0) {
                    deleted.add(path)
                } else if (directDelete(listOf(path)).isNotEmpty()) {
                    deleted.add(path)
                }
            } catch (e: RecoverableSecurityException) {
                if (confirmAndRetryApi29(e.userAction.actionIntent.intentSender, uri, path)) {
                    deleted.add(path)
                }
            } catch (_: Exception) {
                if (directDelete(listOf(path)).isNotEmpty()) deleted.add(path)
            }
        }
        return deleted
    }

    /// API 29 单条确认：把确认框排进同一队列机制等用户决定，
    /// 确认后重试删除。等待上限 5 分钟，超时按未删处理，
    /// 不让后台线程永久挂住。
    private fun confirmAndRetryApi29(
        sender: IntentSender,
        uri: Uri,
        path: String,
    ): Boolean {
        val latch = java.util.concurrent.CountDownLatch(1)
        var confirmed = false
        // 复用 PendingJob 队列：deletePaths/directDeleted 借作
        // 确认/取消两路回传值，result 换成本地闩。
        val job = PendingJob(
            uris = listOf(uri),
            deletePaths = listOf(path),
            directDeleted = emptyList(),
            result = object : MethodChannel.Result {
                override fun success(result: Any?) {
                    confirmed = (result as? List<*>)?.isNotEmpty() == true
                    latch.countDown()
                }
                override fun error(c: String, m: String?, d: Any?) {
                    latch.countDown()
                }
                override fun notImplemented() {
                    latch.countDown()
                }
            },
        )
        // 不能走 launchNext 的 createDeleteRequest（API 29 没有），
        // 直接用异常给的 IntentSender 弹框，仍占 activeJob 槽位
        // 与其它删除任务互斥。
        mainHandler.post {
            if (shutdownFlag.get()) {
                job.result.error("CANCELLED", "activity destroyed", null)
                return@post
            }
            queuedJobs.add(job)
            launchNextApi29(sender, job)
        }
        latch.await(5, TimeUnit.MINUTES)
        if (!confirmed) return false
        return try {
            activity.contentResolver.delete(uri, null, null) > 0 ||
                directDelete(listOf(path)).isNotEmpty()
        } catch (_: Exception) {
            directDelete(listOf(path)).isNotEmpty()
        }
    }

    /// 主线程：API 29 专用发射——队首若是刚入队的确认任务且
    /// 没有正在弹的框，用异常的 IntentSender 弹；否则等
    /// onActivityResult 后由 launchNextApi29Pending 继续。
    /// 简化：API 29 删除任务由单线程 ioExecutor 串行产生，
    /// 队列里至多一个确认任务，activeJob 为空即可发。
    private fun launchNextApi29(sender: IntentSender, job: PendingJob) {
        if (activeJob != null) {
            // 有别的确认框在弹：等它回来后 onActivityResult 会
            // 调 launchNext，而 launchNext 在 API 29 不能用。
            // 这里轮询重试直到槽位空出来（间隔 300ms，上限随
            // confirmAndRetryApi29 的 5 分钟闩超时）。
            mainHandler.postDelayed({ launchNextApi29(sender, job) }, 300)
            return
        }
        if (!queuedJobs.remove(job)) return // 已被 shutdown 清掉
        try {
            activeJob = job
            activity.startIntentSenderForResult(
                sender, deleteRequestCode, null, 0, 0, 0, null)
        } catch (e: Exception) {
            activeJob = null
            job.result.error("DELETE_ERROR", e.message, null)
        }
    }

    /// 删除 LRC 文件（MediaStore.Files 集合，需系统确认）
    private fun deleteLrcFiles(ids: List<Long>, paths: List<String>, result: MethodChannel.Result) {
        // 返回实际删掉的路径：调用方先备份进回收站，
        // 没删掉的要回滚记录，不能谎报全删。
        val paired = paths.mapIndexed { i, path -> (ids.getOrNull(i) ?: 0L) to path }
        // 直扫独有的文件 id=0，删除前按路径补查 MediaStore id；
        // 补查不到的直接删文件（与歌曲删除同口径）。
        val resolved = paired.map { (id, path) ->
            (if (id > 0) id else lrcIdForPath(path)) to path
        }
        val directDeleted = directDelete(
            resolved.filter { it.first <= 0 }.map { it.second }
        )
        val valid = resolved.filter { it.first > 0 }
        if (valid.isEmpty()) {
            result.success(directDeleted)
            return
        }
        val uris = valid.map { (id, _) ->
            Uri.withAppendedPath(MediaStore.Files.getContentUri("external"), id.toString())
        }
        val validPaths = valid.map { it.second }
        when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
                enqueue(PendingJob(uris, validPaths + directDeleted, directDeleted, result))
            Build.VERSION.SDK_INT == Build.VERSION_CODES.Q ->
                result.success(deleteViaResolverApi29(uris, validPaths) + directDeleted)
            else ->
                result.success(directDelete(validPaths) + directDeleted)
        }
    }

    private fun handleDelete(ids: List<Int>, paths: List<String>, result: MethodChannel.Result) {
        if (ids.isEmpty() || paths.isEmpty()) {
            result.success(emptyList<String>())
            return
        }

        // 文件系统直扫的文件可能不在 MediaStore 里（id=0），MediaStore 删除请求
        // 对它们无效。id<=0 的直接删文件，id>0 的走 MediaStore 删除请求。
        val paired = ids.zip(paths)
        val fsOnlyPaths = paired.filter { it.first <= 0 }.map { it.second }
        val directDeleted = directDelete(fsOnlyPaths)
        val valid = paired.filter { it.first > 0 }
        if (valid.isEmpty()) {
            result.success(directDeleted)
            return
        }
        val validIds = valid.map { it.first }
        val validPaths = valid.map { it.second }
        val uris = validIds.map { id ->
            Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString())
        }

        when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
                enqueue(PendingJob(uris, validPaths + directDeleted, directDeleted, result))
            Build.VERSION.SDK_INT == Build.VERSION_CODES.Q ->
                // API 29 无 createDeleteRequest：逐个 resolver 删除 +
                // RecoverableSecurityException 确认重试，绝不调新 API。
                result.success(deleteViaResolverApi29(uris, validPaths) + directDeleted)
            else -> {
                val deleted = directDelete(validPaths)
                // 同时尝试通过 ContentResolver 删除 MediaStore 记录
                for (uri in uris) {
                    try {
                        activity.contentResolver.delete(uri, null, null)
                    } catch (_: Exception) {}
                }
                result.success(deleted + directDeleted)
            }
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
        return deleted
    }
}
