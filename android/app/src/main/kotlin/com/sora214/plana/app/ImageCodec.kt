package com.sora214.plana.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors

/**
 * 原生图片编解码：文件路径进出，避免大字节跨 MethodChannel 复制。
 */
object ImageCodec {
    private val pool = Executors.newFixedThreadPool(2)
    private val main = Handler(Looper.getMainLooper())

    /** 解码 [inputPath] → 透明像素原地合白底 → 按 [quality] (1..100) 编 JPG 写入 [outputPath]。 */
    fun encodeJpg(
        inputPath: String,
        outputPath: String,
        quality: Int,
        result: MethodChannel.Result,
    ) {
        pool.execute {
            val outcome = runCatching {
                val opts = BitmapFactory.Options().apply {
                    inMutable = true
                    inPreferredConfig = Bitmap.Config.ARGB_8888
                }
                val bmp = BitmapFactory.decodeFile(inputPath, opts)
                    ?: throw IllegalStateException("图片解码失败")
                try {
                    if (bmp.hasAlpha()) {
                        flattenOnWhiteInPlace(bmp)
                        bmp.setHasAlpha(false)
                    }
                    val outFile = File(outputPath)
                    outFile.parentFile?.mkdirs()
                    BufferedOutputStream(FileOutputStream(outFile), 64 * 1024).use { os ->
                        val ok = bmp.compress(
                            Bitmap.CompressFormat.JPEG,
                            quality.coerceIn(1, 100),
                            os,
                        )
                        if (!ok) throw IllegalStateException("JPG 编码失败")
                    }
                } finally {
                    bmp.recycle()
                }
            }
            main.post {
                outcome.fold(
                    onSuccess = { result.success(null) },
                    onFailure = {
                        result.error(
                            "encode_jpg_failed",
                            it.message ?: it.javaClass.simpleName,
                            null,
                        )
                    },
                )
            }
        }
    }

    /** 按条带就地与纯白底合成（SRC_OVER），不分配第二张整图 Bitmap。 */
    private fun flattenOnWhiteInPlace(bmp: Bitmap) {
        val w = bmp.width
        val h = bmp.height
        val strip = 64
        val buf = IntArray(w * strip.coerceAtMost(h))
        var y = 0
        while (y < h) {
            val rows = strip.coerceAtMost(h - y)
            val count = w * rows
            // Bitmap.getPixels / setPixels 使用非预乘 ARGB 颜色值。
            bmp.getPixels(buf, 0, w, 0, y, w, rows)
            var dirty = false
            for (i in 0 until count) {
                val px = buf[i]
                val a = (px ushr 24) and 0xff
                if (a == 0xff) continue
                dirty = true
                if (a == 0) {
                    buf[i] = 0xffffffff.toInt()
                    continue
                }
                val r = (px ushr 16) and 0xff
                val g = (px ushr 8) and 0xff
                val b = px and 0xff
                val inv = 255 - a
                val nr = (r * a + 255 * inv + 127) / 255
                val ng = (g * a + 255 * inv + 127) / 255
                val nb = (b * a + 255 * inv + 127) / 255
                buf[i] = (0xff shl 24) or (nr shl 16) or (ng shl 8) or nb
            }
            if (dirty) {
                bmp.setPixels(buf, 0, w, 0, y, w, rows)
            }
            y += rows
        }
    }
}
