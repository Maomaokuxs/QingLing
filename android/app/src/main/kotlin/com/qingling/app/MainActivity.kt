package com.qingling.app

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/// 主 Activity：只留通道注册与生命周期，各通道实现见
/// ScanChannel / DeleteChannel / UpdateChannel / ShareChannel /
/// SystemChannel，通道名见 NativeChannels。
class MainActivity : FlutterActivity() {
    private val scanChannel = ScanChannel(this)
    private val deleteChannel = DeleteChannel(this)
    private val updateChannel = UpdateChannel(this)
    private val shareChannel = ShareChannel(this)
    private val systemChannel = SystemChannel(this)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ensureAudioPermission()
    }

    /// 申请音频读取运行时权限。没有它，MediaStore content URI 和直接文件
    /// 路径都打不开（appops 授权不够）。用户点一次"允许"即可。
    private fun ensureAudioPermission() {
        val perm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
        if (checkSelfPermission(perm) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(perm), 1002)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        scanChannel.register(messenger)
        deleteChannel.register(messenger)
        updateChannel.register(messenger)
        shareChannel.register(messenger)
        systemChannel.register(messenger)
    }

    override fun onDestroy() {
        systemChannel.unregister()
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (deleteChannel.onActivityResult(requestCode, resultCode)) return
        systemChannel.onActivityResult(requestCode, resultCode, data)
    }
}
