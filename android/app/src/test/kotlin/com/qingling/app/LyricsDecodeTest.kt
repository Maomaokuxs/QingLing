package com.qingling.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/// 歌词解码回归：ANU《1376》《FLY》的 .lrc 是 GB18030 编码，
/// 藏文为四字节序列，旧 GBK 回退解不出（整段替换符）。
/// 字节样本取自两首歌的真实 .lrc 行。
class LyricsDecodeTest {

    private fun hex(s: String): ByteArray =
        s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test
    fun gb18030Tibetan1376() {
        val bytes = hex(
            "5b30303a31322e3236335d8132ee398132fa318132f4388132f035" +
                "8132e9358132f2328132ef328132e9358132ef338132f3388132e935" +
                "8132f1308132f2368132f1328132e9358132f0358132f4388132f037" +
                "8132e9358132f2308132ef308132fa328132f4308132f1308132e937"
        )
        val text = decodeLyricsText(bytes)
        assertEquals("[00:12.263]ཁྱོད་རང་ཅི་བསམ་དོན་འགྲུབ།", text)
        assertFalse(text!!.contains('�'))
    }

    @Test
    fun gb18030TibetanFly() {
        val bytes = hex(
            "5b30303a32322e3730315d8132f2308132f0398132f4308132f232" +
                "8132e9358132f2308132f0358132f4388132f0358132e9358132f035" +
                "8132f4308132f2368132e937"
        )
        assertEquals("[00:22.701]འཕུར་འདོད་དུས།", decodeLyricsText(bytes))
    }

    @Test
    fun gbkChineseStillDecodes() {
        // 「你要1376」的 GBK 字节，GB18030 是超集须照常解。
        assertEquals("你要1376", decodeLyricsText(hex("c4e3d2aa31333736")))
    }

    @Test
    fun utf8AndUtf16BomStillDecode() {
        val utf8Bom = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte()) +
            "[00:01.000]夜色".toByteArray(Charsets.UTF_8)
        assertEquals("[00:01.000]夜色", decodeLyricsText(utf8Bom))
        val utf16 = byteArrayOf(0xFF.toByte(), 0xFE.toByte()) +
            "[00:01.000]夜色".toByteArray(Charsets.UTF_16LE)
        assertEquals("[00:01.000]夜色", decodeLyricsText(utf16))
        assertEquals(
            "[00:01.000]夜色",
            decodeLyricsText("[00:01.000]夜色".toByteArray(Charsets.UTF_8)),
        )
    }
}
