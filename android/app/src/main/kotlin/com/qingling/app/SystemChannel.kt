package com.qingling.app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// 系统能力通道：数据目录读写与目录选择、打开链接、Lyrico 外部编辑，
/// 以及调试广播触发扫描的回调（startScan，自动化可用
/// `adb shell am broadcast -a com.qingling.app.DEBUG_SCAN`）。
internal class SystemChannel(private val activity: Activity) {
    // Lyrico 外部编辑的 requestCode 与待回传结果
    private val editRequestCode = 1002
    // 数据目录选择器 requestCode 与待回传结果
    private val pickDirRequestCode = 1003
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingEditResult: MethodChannel.Result? = null
    private var channel: MethodChannel? = null
    private val debugReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                "com.qingling.app.DEBUG_SCAN" -> {
                    Log.d("song_dedup", "DEBUG_SCAN received, channel=${if (channel == null) "null" else "ok"}")
                    channel?.invokeMethod("startScan", null)
                }
            }
        }
    }

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, NativeChannels.SYSTEM)
        channel = ch
        val debugFilter = IntentFilter().apply {
            addAction("com.qingling.app.DEBUG_SCAN")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            activity.registerReceiver(debugReceiver, debugFilter, Context.RECEIVER_EXPORTED) // debug receiver for adb testing; must be exported to receive shell broadcasts
        } else {
            activity.registerReceiver(debugReceiver, debugFilter)
        }
        ch.setMethodCallHandler { call, result ->
            if (call.method == "pickDirectory") {
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                    addFlags(
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                    )
                }
                try {
                    activity.startActivityForResult(intent, pickDirRequestCode)
                    pendingPickResult = result
                } catch (e: Exception) {
                    result.error("PICK_ERROR", e.message, null)
                }
                return@setMethodCallHandler
            }
            if (call.method == "editWithLyrico") {
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                editWithLyrico(id, path, result)
                return@setMethodCallHandler
            }
            if (call.method == "openUrl") {
                val url = call.argument<String>("url")
                if (url != null) {
                    try {
                        activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_URL_ERROR", e.message, null)
                    }
                } else {
                    result.error("ARG_ERROR", "url null", null)
                }
                return@setMethodCallHandler
            }
            // 数据目录文件操作可能拷大文件，全部放后台线程，结果回主线程。
            // 默认根 Download/清聆 走 MediaStore，自定义根走 SAF，见 DataDir.kt。
            Thread {
                val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
                fun reply(value: Any?) = mainHandler.post { result.success(value) }
                try {
                    @Suppress("UNCHECKED_CAST")
                    val root = DataDir.parseRoot(
                        call.argument<Map<String, Any?>>("root")
                    )
                    val sub = call.argument<String>("sub") ?: ""
                    val name = call.argument<String>("name") ?: ""
                    when (call.method) {
                        "ensureStructure" -> {
                            @Suppress("UNCHECKED_CAST")
                            val subs = call.argument<List<String>>("subs") ?: emptyList()
                            reply(DataDir.ensureStructure(activity, root, subs))
                        }
                        "writeText" -> reply(
                            DataDir.writeText(
                                activity, root, sub, name,
                                call.argument<String>("content") ?: ""
                            )
                        )
                        "readText" -> reply(DataDir.readText(activity, root, sub, name))
                        "copyIn" -> reply(
                            DataDir.copyIn(
                                activity, root, sub, name,
                                call.argument<String>("srcPath") ?: ""
                            )
                        )
                        "copyOut" -> reply(
                            DataDir.copyOut(
                                activity, root, sub, name,
                                call.argument<String>("destPath") ?: ""
                            )
                        )
                        "delete" -> reply(DataDir.delete(activity, root, sub, name))
                        "exists" -> reply(DataDir.exists(activity, root, sub, name))
                        "sizeOf" -> reply(DataDir.sizeOf(activity, root, sub, name))
                        "list" -> reply(DataDir.list(activity, root, sub))
                        "moveBetween" -> {
                            @Suppress("UNCHECKED_CAST")
                            val from = DataDir.parseRoot(
                                call.argument<Map<String, Any?>>("from")
                            )
                            @Suppress("UNCHECKED_CAST")
                            val to = DataDir.parseRoot(
                                call.argument<Map<String, Any?>>("to")
                            )
                            @Suppress("UNCHECKED_CAST")
                            val subs = call.argument<List<String>>("subs") ?: emptyList()
                            reply(DataDir.moveBetween(activity, from, to, subs))
                        }
                        else -> mainHandler.post { result.notImplemented() }
                    }
                } catch (e: Exception) {
                    mainHandler.post { result.error("DATADIR_ERROR", e.message, null) }
                }
            }.start()
        }
    }

    fun unregister() {
        try {
            activity.unregisterReceiver(debugReceiver)
        } catch (_: Exception) {}
    }

    /// 目录选择与 Lyrico 编辑结果回传；不是本通道的 requestCode 返回 false。
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == editRequestCode) {
            if (resultCode == Activity.RESULT_OK) {
                val uri = data?.data?.toString() ?: ""
                pendingEditResult?.success(mapOf("saved" to true, "uri" to uri))
            } else {
                pendingEditResult?.success(mapOf("saved" to false))
            }
            pendingEditResult = null
            return true
        }
        if (requestCode == pickDirRequestCode) {
            val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (uri != null) {
                try {
                    activity.contentResolver.takePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    )
                } catch (_: Exception) {
                }
                pendingPickResult?.success(
                    mapOf(
                        "uri" to uri.toString(),
                        "path" to DataDir.displayPathForTree(uri)
                    )
                )
            } else {
                pendingPickResult?.success(null)
            }
            pendingPickResult = null
            return true
        }
        return false
    }

    /// 用 Lyrico 外部编辑打开一首歌（改标签、歌词、封面）。
    /// action com.lonx.lyrico.action.EDIT_TAG，包名先试正式版 com.lonx.lyrico，
    /// 未装再试 debug 版 com.lonx.lyrico.debug，都没有报 NOT_INSTALLED。
    /// URI 用 MediaStore content URI（id>0 直接拼；id<=0 时按路径查 MediaStore）。
    /// 结果经 onActivityResult 回传：保存返回 {saved: true, uri}，未保存 {saved: false}。
    private fun editWithLyrico(id: Long, path: String?, result: MethodChannel.Result) {
        var mediaId = id
        if (mediaId <= 0 && path != null) {
            val row = MediaStoreLookup.rowForPath(activity, path)
            mediaId = (row?.get("id") as? Number)?.toLong() ?: 0L
        }
        if (mediaId <= 0) {
            result.error("NO_URI", "song not in MediaStore", null)
            return
        }
        val uri = Uri.withAppendedPath(
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
            mediaId.toString(),
        )
        // 注意：不要给 MediaStore URI 加 FLAG_GRANT_*_URI_PERMISSION——清聆
        // 靠 READ_MEDIA_AUDIO 读媒体库，没有单个 URI 的可转授权限，加了会在
        // 发 Intent 时被系统以 SecurityException 拦下。Lyrico 自己会走
        // READ_MEDIA_AUDIO（未授就弹系统授权）和 MediaStore.createWriteRequest
        //（保存时弹系统确认）拿读写权，只传 URI 就够了。
        val intent = Intent("com.lonx.lyrico.action.EDIT_TAG").apply {
            setDataAndType(uri, "audio/*")
        }
        for (pkg in listOf("com.lonx.lyrico", "com.lonx.lyrico.debug")) {
            try {
                intent.setPackage(pkg)
                activity.startActivityForResult(intent, editRequestCode)
                pendingEditResult = result
                return
            } catch (_: ActivityNotFoundException) {
                // 换下一个包名再试
            }
        }
        result.error("NOT_INSTALLED", "Lyrico not installed", null)
    }
}
