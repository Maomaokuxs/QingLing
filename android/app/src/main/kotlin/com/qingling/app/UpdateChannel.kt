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

/// 更新通道：原生 HTTP GET、下载 APK（走 HttpURLConnection）、
/// 取消下载与调系统安装器。下载进度经本通道回推 Dart。
internal class UpdateChannel(private val activity: Activity) {
    private var channel: MethodChannel? = null
    @Volatile private var downloadCancelled = false
    private val mainHandler = Handler(Looper.getMainLooper())

    /// 通道回调必须回主线程，后台线程直调 invokeMethod/result 不可靠。
    private fun onMain(block: () -> Unit) = mainHandler.post(block)

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, NativeChannels.UPDATE)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            if (call.method == "downloadFile") {
                val url = call.argument<String>("url")
                val destPath = call.argument<String>("destPath")
                if (url != null && destPath != null) {
                    downloadCancelled = false
                    downloadFile(
                        url, destPath,
                        call.argument<String>("proxyHost"),
                        call.argument<Int>("proxyPort"),
                        result,
                    )
                } else {
                    result.error("ARG_ERROR", "url/destPath null", null)
                }
            } else if (call.method == "cancelDownload") {
                downloadCancelled = true
                result.success(true)
            } else if (call.method == "httpGet") {
                val url = call.argument<String>("url")
                val followRedirects = call.argument<Boolean>("followRedirects") ?: true
                if (url != null) {
                    httpGet(
                        url, followRedirects,
                        call.argument<Int>("timeoutMs") ?: 6000,
                        call.argument<String>("proxyHost"),
                        call.argument<Int>("proxyPort"),
                        result,
                    )
                } else {
                    result.error("ARG_ERROR", "url null", null)
                }
            } else if (call.method == "installApk") {
                val path = call.argument<String>("path")
                if (path != null) {
                    result.success(installApk(path))
                } else {
                    result.error("ARG_ERROR", "path null", null)
                }
            } else {
                result.notImplemented()
            }
        }
    }

    /// 调系统安装器安装指定 APK（更新用）。FileProvider 授临时读权限，
    /// 首次安装系统会让用户确认允许「安装未知应用」。
    private fun installApk(path: String): Boolean {
        return try {
            val file = File(path)
            if (!file.exists()) return false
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
        url: String, proxyHost: String?, proxyPort: Int?,
    ): java.net.HttpURLConnection {
        // 显式代理时不走系统路由/TUN，TUN 假活时这是另一条路。
        return if (proxyHost != null && proxyPort != null) {
            URL(url).openConnection(
                Proxy(Proxy.Type.HTTP, InetSocketAddress(proxyHost, proxyPort)),
            ) as java.net.HttpURLConnection
        } else {
            URL(url).openConnection() as java.net.HttpURLConnection
        }
    }

    private fun httpGet(
        url: String, followRedirects: Boolean, timeoutMs: Int,
        proxyHost: String?, proxyPort: Int?,
        result: MethodChannel.Result,
    ) {
        Thread {
            try {
                val conn = openConn(url, proxyHost, proxyPort)
                conn.instanceFollowRedirects = followRedirects
                conn.connectTimeout = timeoutMs
                conn.readTimeout = timeoutMs
                conn.setRequestProperty("User-Agent", "QingLing")
                conn.setRequestProperty("Accept", "application/vnd.github+json")
                conn.requestMethod = "GET"
                val status = conn.responseCode
                val location = conn.getHeaderField("Location")
                val stream = if (status in 200..299) conn.inputStream else conn.errorStream
                val body = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }
                conn.disconnect()
                val out = HashMap<String, Any?>()
                out["status"] = status
                out["location"] = location
                out["body"] = body
                onMain { result.success(out) }
            } catch (e: Exception) {
                onMain { result.error("HTTP_ERROR", "${e.javaClass.simpleName}: ${e.message}", null) }
            }
        }.start()
    }

    /// 原生下载文件（走 HttpURLConnection，跟随重定向）。
    /// 进度经本通道回推 Dart（downloadProgress：received/total 字节，
    /// total 为 -1 表示未知）；取消由 cancelDownload 置标志位，中断后删残文件。
    /// 成功返回 destPath，失败 result.error。
    private fun downloadFile(
        url: String, destPath: String,
        proxyHost: String?, proxyPort: Int?,
        result: MethodChannel.Result,
    ) {
        Thread {
            try {
                val conn = openConn(url, proxyHost, proxyPort)
                conn.instanceFollowRedirects = true
                conn.connectTimeout = 10000
                conn.readTimeout = 30000
                conn.setRequestProperty("User-Agent", "QingLing")
                conn.requestMethod = "GET"
                val status = conn.responseCode
                if (status != 200) {
                    conn.disconnect()
                    onMain { result.error("HTTP_ERROR", "下载失败：HTTP $status", null) }
                    return@Thread
                }
                val total = conn.contentLengthLong
                val outFile = File(destPath)
                var received = 0L
                var lastProgress = 0L
                conn.inputStream.use { input ->
                    outFile.outputStream().use { output ->
                        val buf = ByteArray(8192)
                        var n: Int
                        while (input.read(buf).also { n = it } != -1) {
                            if (downloadCancelled) {
                                output.close()
                                outFile.delete()
                                conn.disconnect()
                                onMain { result.error("CANCELLED", "已取消", null) }
                                return@Thread
                            }
                            output.write(buf, 0, n)
                            received += n
                            // 进度节流：每 256KB 或下完才回推，避免通道洪泛。
                            if (received - lastProgress >= 262144 ||
                                received == total) {
                                lastProgress = received
                                val r = received
                                onMain {
                                    channel?.invokeMethod(
                                        "downloadProgress",
                                        mapOf("received" to r, "total" to total),
                                    )
                                }
                            }
                        }
                    }
                }
                conn.disconnect()
                onMain { result.success(destPath) }
            } catch (e: Exception) {
                onMain { result.error("HTTP_ERROR", "${e.javaClass.simpleName}: ${e.message}", null) }
            }
        }.start()
    }
}
