package com.qingling.app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/// 系统能力通道：数据目录读写与目录选择、打开链接、Lyrico 外部编辑。
/// 调试广播触发扫描只在 debuggable 包注册（自动化可用
/// `adb shell am broadcast -a com.qingling.app.DEBUG_SCAN`），
/// 正式包不注册，外部应用无从触发。
internal class SystemChannel(private val activity: Activity) {
    // Lyrico 外部编辑的 requestCode 与待回传结果
    private val editRequestCode = 1002
    // 数据目录选择器 requestCode 与待回传结果
    private val pickDirRequestCode = 1003
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingEditResult: MethodChannel.Result? = null
    private var channel: MethodChannel? = null
    private var debugReceiverRegistered = false
    private val mainHandler = Handler(Looper.getMainLooper())

    // 数据目录操作可能拷大文件：有界线程池（2 线程 + 队列 32），
    // 队列满直接回错误，不再每请求裸起一个 Thread 无上限堆积。
    private val ioExecutor = ThreadPoolExecutor(
        2, 2, 30, TimeUnit.SECONDS, ArrayBlockingQueue(32),
    ) { r -> Thread(r, "qingling-datadir").apply { isDaemon = true } }

    private val isDebuggable: Boolean
        get() = activity.applicationInfo.flags and
            ApplicationInfo.FLAG_DEBUGGABLE != 0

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
        if (isDebuggable) {
            // 仅调试包：adb shell 以 shell 身份发广播，必须 EXPORTED
            // 才收得到；正式包整段不注册，不留外部触发面。
            val debugFilter = IntentFilter().apply {
                addAction("com.qingling.app.DEBUG_SCAN")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                activity.registerReceiver(
                    debugReceiver, debugFilter, Context.RECEIVER_EXPORTED)
            } else {
                activity.registerReceiver(debugReceiver, debugFilter)
            }
            debugReceiverRegistered = true
        }
        ch.setMethodCallHandler { call, rawResult ->
            // 结果统一回主线程：后台线程直调 result 不可靠。
            val result = MainThreadResult(rawResult, mainHandler)
            if (call.method == "pickDirectory") {
                if (pendingPickResult != null) {
                    // 防覆盖：上一个选择还没回来时拒绝新的，
                    // 否则旧 result 被覆盖永远等不到回传。
                    result.error("BUSY", "directory picker already open", null)
                    return@setMethodCallHandler
                }
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                    addFlags(
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                    )
                }
                try {
                    pendingPickResult = result
                    activity.startActivityForResult(intent, pickDirRequestCode)
                } catch (e: Exception) {
                    pendingPickResult = null
                    result.error("PICK_ERROR", e.message, null)
                }
                return@setMethodCallHandler
            }
            if (call.method == "editWithLyrico") {
                if (pendingEditResult != null) {
                    result.error("BUSY", "external edit already open", null)
                    return@setMethodCallHandler
                }
                val id = call.argument<Number>("id")?.toLong() ?: 0L
                val path = call.argument<String>("path")
                // 按路径查 MediaStore 是磁盘/数据库活，放后台线程，
                // 不堵主线程；启动外部编辑再切回主线程。
                submitIo(result) { editWithLyrico(id, path, result) }
                return@setMethodCallHandler
            }
            if (call.method == "openUrl") {
                val url = call.argument<String>("url")
                if (url == null) {
                    result.error("ARG_ERROR", "url null", null)
                    return@setMethodCallHandler
                }
                // scheme 白名单：只放行 http/https 网页链接。
                // file/content/intent 等一律拒绝，防被拼进任意
                // 组件跳转或本地文件打开。
                val uri = Uri.parse(url)
                val scheme = uri.scheme?.lowercase()
                if (scheme != "https" && scheme != "http") {
                    result.error("OPEN_URL_ERROR", "scheme not allowed: $scheme", null)
                    return@setMethodCallHandler
                }
                try {
                    activity.startActivity(Intent(Intent.ACTION_VIEW, uri))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("OPEN_URL_ERROR", e.message, null)
                }
                return@setMethodCallHandler
            }
            // 数据目录文件操作可能拷大文件，全部放后台线程池。
            // 默认根 Download/清聆 走 MediaStore，自定义根走 SAF，见 DataDir.kt。
            submitIo(result) {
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
                            result.success(DataDir.ensureStructure(activity, root, subs))
                        }
                        "writeText" -> result.success(
                            DataDir.writeText(
                                activity, root, sub, name,
                                call.argument<String>("content") ?: ""
                            )
                        )
                        "readText" -> result.success(DataDir.readText(activity, root, sub, name))
                        "copyIn" -> result.success(
                            DataDir.copyIn(
                                activity, root, sub, name,
                                call.argument<String>("srcPath") ?: ""
                            )
                        )
                        "copyOut" -> result.success(
                            DataDir.copyOut(
                                activity, root, sub, name,
                                call.argument<String>("destPath") ?: ""
                            )
                        )
                        "delete" -> result.success(DataDir.delete(activity, root, sub, name))
                        "exists" -> result.success(DataDir.exists(activity, root, sub, name))
                        "sizeOf" -> result.success(DataDir.sizeOf(activity, root, sub, name))
                        "list" -> result.success(DataDir.list(activity, root, sub))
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
                            result.success(DataDir.moveBetween(activity, from, to, subs))
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("DATADIR_ERROR", e.message, null)
                }
            }
        }
    }

    private fun submitIo(result: MethodChannel.Result, block: () -> Unit) {
        try {
            ioExecutor.execute(block)
        } catch (_: RejectedExecutionException) {
            result.error("BUSY", "too many pending operations", null)
        }
    }

    fun unregister() {
        if (debugReceiverRegistered) {
            try {
                activity.unregisterReceiver(debugReceiver)
            } catch (_: Exception) {}
            debugReceiverRegistered = false
        }
        // 待回传结果在销毁时明确回错误，不让 Dart 侧永远等。
        pendingPickResult?.error("CANCELLED", "activity destroyed", null)
        pendingPickResult = null
        pendingEditResult?.error("CANCELLED", "activity destroyed", null)
        pendingEditResult = null
        ioExecutor.shutdownNow()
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
    /// action com.lonx.lyrico.action.EDIT_TAG，包名试正式版
    /// com.lonx.lyrico；debug 包名 com.lonx.lyrico.debug 只在
    /// 本应用 debuggable 时才回退——正式包里任何应用都能抢注
    /// debug 包名冒充编辑器拿到歌曲 URI，故正式包绝不回退。
    /// URI 用 MediaStore content URI（id>0 直接拼；id<=0 时按路径查 MediaStore）。
    /// 结果经 onActivityResult 回传：保存返回 {saved: true, uri}，未保存 {saved: false}。
    /// 本函数跑在后台线程（查 MediaStore），启动 Activity 切回主线程。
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
        val packages = if (isDebuggable) {
            listOf("com.lonx.lyrico", "com.lonx.lyrico.debug")
        } else {
            listOf("com.lonx.lyrico")
        }
        mainHandler.post {
            // 排队期间可能已有另一个编辑打开（防覆盖双保险）。
            if (pendingEditResult != null) {
                result.error("BUSY", "external edit already open", null)
                return@post
            }
            val intent = Intent("com.lonx.lyrico.action.EDIT_TAG").apply {
                setDataAndType(uri, "audio/*")
            }
            for (pkg in packages) {
                try {
                    intent.setPackage(pkg)
                    pendingEditResult = result
                    activity.startActivityForResult(intent, editRequestCode)
                    return@post
                } catch (_: ActivityNotFoundException) {
                    pendingEditResult = null
                    // 换下一个包名再试
                } catch (e: Exception) {
                    pendingEditResult = null
                    result.error("EDIT_ERROR", e.message, null)
                    return@post
                }
            }
            result.error("NOT_INSTALLED", "Lyrico not installed", null)
        }
    }
}

/// MethodChannel.Result 主线程包装：后台线程可直接调，
/// 实际回传切到主线程，避免通道回调线程不可靠。
internal class MainThreadResult(
    private val delegate: MethodChannel.Result,
    private val handler: Handler,
) : MethodChannel.Result {
    override fun success(result: Any?) {
        if (Looper.myLooper() == Looper.getMainLooper()) delegate.success(result)
        else handler.post { delegate.success(result) }
    }

    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            delegate.error(errorCode, errorMessage, errorDetails)
        } else {
            handler.post { delegate.error(errorCode, errorMessage, errorDetails) }
        }
    }

    override fun notImplemented() {
        if (Looper.myLooper() == Looper.getMainLooper()) delegate.notImplemented()
        else handler.post { delegate.notImplemented() }
    }
}
