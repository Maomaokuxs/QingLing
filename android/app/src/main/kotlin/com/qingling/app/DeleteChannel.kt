package com.qingling.app

import android.app.Activity
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// 删除通道：歌曲与 LRC 删除（系统确认结果经 onActivityResult 回传）。
internal class DeleteChannel(private val activity: Activity) {
    private var pendingResult: MethodChannel.Result? = null
    private var pendingDeletePaths: List<String> = emptyList()
    // MediaStore 删除请求被用户取消时，直接删除的部分已删，需如实返回
    private var pendingDirectDeleted: List<String> = emptyList()
    private val deleteRequestCode = 1001

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, NativeChannels.DELETE)
            .setMethodCallHandler { call, result ->
                if (call.method == "deleteSongs") {
                    @Suppress("UNCHECKED_CAST")
                    val ids = (call.argument<List<Int>>("ids") ?: emptyList())
                    val paths = (call.argument<List<String>>("paths") ?: emptyList())
                    handleDelete(ids, paths, result)
                } else if (call.method == "deleteLrcFiles") {
                    val ids = (call.argument<List<Number>>("ids") ?: emptyList()).map { it.toLong() }
                    val paths = (call.argument<List<String>>("paths") ?: emptyList())
                    deleteLrcFiles(ids, paths, result)
                } else {
                    result.notImplemented()
                }
            }
    }

    /// 系统删除确认结果回传；不是本通道的 requestCode 返回 false。
    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        if (requestCode != deleteRequestCode) return false
        if (resultCode == Activity.RESULT_OK) {
            pendingResult?.success(pendingDeletePaths)
        } else {
            // 用户取消：MediaStore 部分没删，但直接删除的已经删了，如实返回
            pendingResult?.success(pendingDirectDeleted)
        }
        pendingResult = null
        pendingDeletePaths = emptyList()
        pendingDirectDeleted = emptyList()
        return true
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
        ).toMutableList()
        val valid = resolved.filter { it.first > 0 }
        if (valid.isEmpty()) {
            result.success(directDeleted)
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val uris = valid.map { (id, _) ->
                    Uri.withAppendedPath(MediaStore.Files.getContentUri("external"), id.toString())
                }
                val pendingIntent = MediaStore.createDeleteRequest(activity.contentResolver, uris)
                pendingResult = result
                pendingDeletePaths = valid.map { it.second } + directDeleted
                pendingDirectDeleted = directDeleted
                activity.startIntentSenderForResult(
                    pendingIntent.intentSender,
                    deleteRequestCode,
                    null, 0, 0, 0, null
                )
            } catch (e: Exception) {
                result.error("DELETE_ERROR", e.message, null)
            }
        } else {
            // Android 10 以下直接删文件
            result.success(directDelete(valid.map { it.second }) + directDeleted)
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
        val directDeleted = directDelete(fsOnlyPaths).toMutableList()
        val valid = paired.filter { it.first > 0 }
        if (valid.isEmpty()) {
            result.success(directDeleted)
            return
        }
        val validIds = valid.map { it.first }
        val validPaths = valid.map { it.second }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val uris = validIds.map { id ->
                    Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString())
                }
                val pendingIntent = MediaStore.createDeleteRequest(activity.contentResolver, uris)
                pendingResult = result
                // MediaStore 删除确认后返回全部已删路径（含直接删除的）
                pendingDeletePaths = validPaths + directDeleted
                pendingDirectDeleted = directDeleted
                activity.startIntentSenderForResult(
                    pendingIntent.intentSender,
                    deleteRequestCode,
                    null, 0, 0, 0, null
                )
            } catch (e: Exception) {
                result.error("DELETE_ERROR", e.message, null)
            }
        } else if (Build.VERSION.SDK_INT == Build.VERSION_CODES.Q) {
            try {
                val uris = validIds.map { id ->
                    Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString())
                }
                val pendingIntent = MediaStore.createDeleteRequest(activity.contentResolver, uris)
                pendingResult = result
                pendingDeletePaths = validPaths + directDeleted
                pendingDirectDeleted = directDeleted
                activity.startIntentSenderForResult(
                    pendingIntent.intentSender,
                    deleteRequestCode,
                    null, 0, 0, 0, null
                )
            } catch (e: Exception) {
                val deleted = directDelete(validPaths)
                result.success(deleted + directDeleted)
            }
        } else {
            val deleted = directDelete(validPaths)
            // 同时尝试通过 ContentResolver 删除 MediaStore 记录
            for (id in validIds) {
                try {
                    activity.contentResolver.delete(
                        Uri.withAppendedPath(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id.toString()),
                        null, null
                    )
                } catch (_: Exception) {}
            }
            result.success(deleted + directDeleted)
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
}
