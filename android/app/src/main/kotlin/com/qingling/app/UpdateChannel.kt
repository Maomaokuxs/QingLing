package com.qingling.app

import android.app.Activity
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URL
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/// 更新通道：原生 HTTP GET、下载 APK（走 HttpURLConnection）、
/// 取消下载与调系统安装器。下载进度经本通道回推 Dart。
///
/// 安全口径：更新相关请求只允许 https（回环地址 http 例外，
/// 供本地测试夹具）；下载有大小上限，失败/取消/超限一律删
/// 残文件；取消标志按下载任务隔离，取消旧任务不误杀新任务，
/// 新任务启动也不复活已被取消的旧任务。
internal class UpdateChannel(private val activity: Activity) {
    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    // 有界线程池：下载与检查更新共用（2 线程 + 队列 16）。
    private val ioExecutor = ThreadPoolExecutor(
        2, 2, 30, TimeUnit.SECONDS, ArrayBlockingQueue(16),
    ) { r -> Thread(r, "qingling-update").apply { isDaemon = true } }

    /// 当前下载任务的取消标志（每任务一个，互不干扰）。
    @Volatile private var activeDownload: AtomicBoolean? = null

    companion object {
        /// APK 下载大小上限：远大于当前包体，防异常响应把
        /// 存储写满。超限立即中断并删残文件。
        private const val MAX_DOWNLOAD_BYTES = 512L * 1024 * 1024
        /// 检查更新响应体上限（JSON 元数据远小于此）。
        private const val MAX_HTTP_BODY_BYTES = 4 * 1024 * 1024
    }

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, NativeChannels.UPDATE)
        channel = ch
        ch.setMethodCallHandler { call, rawResult ->
            val result = MainThreadResult(rawResult, mainHandler)
            when (call.method) {
                "downloadFile" -> {
                    val url = call.argument<String>("url")
                    val destPath = call.argument<String>("destPath")
                    if (url == null || destPath == null) {
                        result.error("ARG_ERROR", "url/destPath null", null)
                    } else if (activeDownload != null &&
                        activeDownload?.get() != true
                    ) {
                        // 已有下载在跑且未取消：拒绝新的，不覆盖
                        // 取消标志把旧任务变成不可取消。
                        result.error("BUSY", "download already in progress", null)
                    } else {
                        val token = AtomicBoolean(false)
                        activeDownload = token
                        downloadFile(
                            url, destPath,
                            call.argument<String>("proxyHost"),
                            call.argument<Int>("proxyPort"),
                            token, result,
                        )
                    }
                }
                "cancelDownload" -> {
                    activeDownload?.set(true)
                    result.success(true)
                }
                "httpGet" -> {
                    val url = call.argument<String>("url")
                    val followRedirects =
                        call.argument<Boolean>("followRedirects") ?: true
                    if (url != null) {
                        httpGet(
                            url, followRedirects,
                            (call.argument<Int>("timeoutMs") ?: 6000)
                                .coerceIn(1000, 60000),
                            call.argument<String>("proxyHost"),
                            call.argument<Int>("proxyPort"),
                            result,
                        )
                    } else {
                        result.error("ARG_ERROR", "url null", null)
                    }
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        result.success(installApk(path))
                    } else {
                        result.error("ARG_ERROR", "path null", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun shutdown() {
        activeDownload?.set(true)
        ioExecutor.shutdownNow()
    }

    /// 更新请求 URL 校验：只允许 https；http 仅回环地址
    /// （localhost/127.0.0.1/::1，本地测试夹具用）。
    /// 明文下载安装包等于把安装内容交给中间人，绝不放行。
    private fun validateUpdateUrl(url: String): URL {
        val parsed = URL(url)
        val host = parsed.host?.lowercase() ?: ""
        val loopback = host == "localhost" || host == "127.0.0.1" ||
            host == "::1" || host == "[::1]"
        require(parsed.protocol == "https" ||
            (parsed.protocol == "http" && loopback)) {
            "only https update URLs are allowed"
        }
        return parsed
    }

    /// 调系统安装器安装指定 APK（更新用）。FileProvider 授临时读权限，
    /// 首次安装系统会让用户确认允许「安装未知应用」。
    private fun installApk(path: String): Boolean {
        return try {
            val file = File(path)
            if (!file.exists() || !file.isFile) return false
            val uri = FileProvider.getUriForFile(
                activity, "${activity.applicationContext.packageName}.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(intent)
            true
        } catch (e: Exception) {
            Log.w("song_dedup", "installApk failed: ${e.message}")
            false
        }
    }

    /// 原生 HTTP GET（走 HttpURLConnection，用 Android 系统解析，能感知 VPN/Clash。
    /// Dart 的 HttpClient 走 Bionic getaddrinfo，手机系统 DNS 为空时解析不到
    /// github 域名，检查更新会报 Failed host lookup；原生这条路不受影响）。
    /// [followRedirects] 为 false 时不跟随重定向，返回 Location 供上层取 tag。
    /// 返回 map：status（Int）、location（String?）、body（String?）。
    /// 网络异常时 result.error("HTTP_ERROR", "异常类名: 信息", null)。
    private fun openConn(
        url: URL, proxyHost: String?, proxyPort: Int?,
    ): java.net.HttpURLConnection {
        // 显式代理时不走系统路由/TUN，TUN 假活时这是另一条路。
        return if (proxyHost != null && proxyPort != null &&
            proxyPort in 1..65535
        ) {
            url.openConnection(
                Proxy(Proxy.Type.HTTP, InetSocketAddress(proxyHost, proxyPort)),
            ) as java.net.HttpURLConnection
        } else {
            url.openConnection() as java.net.HttpURLConnection
        }
    }

    private fun httpGet(
        url: String, followRedirects: Boolean, timeoutMs: Int,
        proxyHost: String?, proxyPort: Int?,
        result: MethodChannel.Result,
    ) {
        submit(result) {
            var conn: java.net.HttpURLConnection? = null
            try {
                conn = openConn(validateUpdateUrl(url), proxyHost, proxyPort)
                // HttpURLConnection 不跟随跨协议重定向（https→http
                // 会停在 3xx 把 Location 回给上层），上层再请求时
                // 仍过 validateUpdateUrl，明文降级走不通。
                conn.instanceFollowRedirects = followRedirects
                conn.connectTimeout = timeoutMs
                conn.readTimeout = timeoutMs
                conn.setRequestProperty("User-Agent", "QingLing")
                conn.setRequestProperty("Accept", "application/vnd.github+json")
                conn.requestMethod = "GET"
                val status = conn.responseCode
                val location = conn.getHeaderField("Location")
                val stream = if (status in 200..299) conn.inputStream else conn.errorStream
                val body = stream?.use { input ->
                    // 响应体上限：超限截断报错，不整包读进内存。
                    val buf = ByteArray(8192)
                    val out = java.io.ByteArrayOutputStream()
                    var n: Int
                    while (input.read(buf).also { n = it } != -1) {
                        if (out.size() + n > MAX_HTTP_BODY_BYTES) {
                            throw IllegalStateException("response body too large")
                        }
                        out.write(buf, 0, n)
                    }
                    out.toString(Charsets.UTF_8.name())
                }
                val out = HashMap<String, Any?>()
                out["status"] = status
                out["location"] = location
                out["body"] = body
                result.success(out)
            } catch (e: Exception) {
                result.error("HTTP_ERROR", "${e.javaClass.simpleName}: ${e.message}", null)
            } finally {
                try { conn?.disconnect() } catch (_: Exception) {}
            }
        }
    }

    /// 原生下载文件（走 HttpURLConnection，跟随重定向）。
    /// 进度经本通道回推 Dart（downloadProgress：received/total 字节，
    /// total 为 -1 表示未知）；取消由 cancelDownload 置本任务标志位，
    /// 中断后删残文件。成功返回 destPath，失败 result.error 且
    /// 不留残文件（半截包被误当完整包安装/校验是隐患）。
    private fun downloadFile(
        url: String, destPath: String,
        proxyHost: String?, proxyPort: Int?,
        cancelled: AtomicBoolean,
        result: MethodChannel.Result,
    ) {
        submit(result, onRejected = {
            if (activeDownload === cancelled) activeDownload = null
        }) {
            val outFile = File(destPath)
            var conn: java.net.HttpURLConnection? = null
            var completed = false
            try {
                conn = openConn(validateUpdateUrl(url), proxyHost, proxyPort)
                conn.instanceFollowRedirects = true
                conn.connectTimeout = 10000
                conn.readTimeout = 30000
                conn.setRequestProperty("User-Agent", "QingLing")
                conn.requestMethod = "GET"
                val status = conn.responseCode
                if (status != 200) {
                    result.error("HTTP_ERROR", "下载失败：HTTP $status", null)
                    return@submit
                }
                val total = conn.contentLengthLong
                if (total > MAX_DOWNLOAD_BYTES) {
                    result.error("HTTP_ERROR", "下载文件过大：$total 字节", null)
                    return@submit
                }
                outFile.parentFile?.mkdirs()
                var received = 0L
                var lastProgress = 0L
                conn.inputStream.use { input ->
                    outFile.outputStream().use { output ->
                        val buf = ByteArray(8192)
                        var n: Int
                        while (input.read(buf).also { n = it } != -1) {
                            if (cancelled.get()) {
                                result.error("CANCELLED", "已取消", null)
                                return@submit
                            }
                            received += n
                            if (received > MAX_DOWNLOAD_BYTES) {
                                result.error(
                                    "HTTP_ERROR",
                                    "下载文件超过上限 $MAX_DOWNLOAD_BYTES 字节",
                                    null,
                                )
                                return@submit
                            }
                            output.write(buf, 0, n)
                            // 进度节流：每 256KB 或下完才回推，避免通道洪泛。
                            if (received - lastProgress >= 262144 ||
                                received == total) {
                                lastProgress = received
                                val r = received
                                mainHandler.post {
                                    channel?.invokeMethod(
                                        "downloadProgress",
                                        mapOf("received" to r, "total" to total),
                                    )
                                }
                            }
                        }
                    }
                }
                if (cancelled.get()) {
                    result.error("CANCELLED", "已取消", null)
                    return@submit
                }
                // 声明了长度却没下满（连接中途断开未抛异常时）：
                // 按失败处理并删残文件，不把半截包当成功。
                if (total > 0 && received != total) {
                    result.error(
                        "HTTP_ERROR",
                        "下载不完整：$received/$total 字节",
                        null,
                    )
                    return@submit
                }
                completed = true
                result.success(destPath)
            } catch (e: Exception) {
                if (cancelled.get()) {
                    result.error("CANCELLED", "已取消", null)
                } else {
                    result.error(
                        "HTTP_ERROR",
                        "${e.javaClass.simpleName}: ${e.message}",
                        null,
                    )
                }
            } finally {
                try { conn?.disconnect() } catch (_: Exception) {}
                if (!completed) {
                    // 失败/取消/超限：删残文件（含本次写了一半的）。
                    try { if (outFile.exists()) outFile.delete() } catch (_: Exception) {}
                }
                if (activeDownload === cancelled) activeDownload = null
            }
        }
    }

    private fun submit(
        result: MethodChannel.Result,
        onRejected: () -> Unit = {},
        block: () -> Unit,
    ) {
        try {
            ioExecutor.execute(block)
        } catch (_: RejectedExecutionException) {
            onRejected()
            result.error("BUSY", "too many pending network operations", null)
        }
    }
}
