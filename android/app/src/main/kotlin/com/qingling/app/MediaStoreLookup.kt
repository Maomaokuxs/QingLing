package com.qingling.app

import android.app.Activity
import android.provider.MediaStore

/// 按路径查 MediaStore 音频行（扫描元数据与 Lyrico 编辑共用）。
internal object MediaStoreLookup {
    fun rowForPath(activity: Activity, path: String): Map<String, Any>? {
        val uri = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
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
        try {
            activity.contentResolver.query(
                uri, projection,
                "${MediaStore.Audio.Media.DATA} = ?",
                arrayOf(path), null
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return null
                val idCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media._ID)
                val displayNameCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.DISPLAY_NAME)
                val titleCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.TITLE)
                val artistCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.ARTIST)
                val albumCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.ALBUM)
                val durationCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.DURATION)
                val sizeCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.SIZE)
                val dataCol = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.DATA)
                val dateModifiedCol = cursor.getColumnIndex(MediaStore.Audio.Media.DATE_MODIFIED)
                val bitrateCol = cursor.getColumnIndex("bitrate")
                val map = hashMapOf<String, Any>()
                map["id"] = cursor.getLong(idCol).toInt()
                map["displayName"] = cursor.getString(displayNameCol) ?: ""
                map["title"] = cursor.getString(titleCol) ?: ""
                map["artist"] = cursor.getString(artistCol) ?: "<unknown>"
                map["album"] = cursor.getString(albumCol) ?: ""
                map["duration"] = cursor.getLong(durationCol).toInt()
                map["size"] = cursor.getLong(sizeCol).toInt()
                map["path"] = cursor.getString(dataCol) ?: ""
                map["dateModified"] = if (dateModifiedCol != -1) cursor.getLong(dateModifiedCol) else 0L
                map["bitrate"] = if (bitrateCol != -1) cursor.getInt(bitrateCol) else 0
                return map
            }
        } catch (_: Exception) {
        }
        return null
    }

    /// ASF/WMA 文件被误标为 .mp3 时从 ASF 头读时长。文件可能先带一段
    /// ID3v2 标签，ASF 头在标签之后。时长在文件属性对象（File Properties
}
