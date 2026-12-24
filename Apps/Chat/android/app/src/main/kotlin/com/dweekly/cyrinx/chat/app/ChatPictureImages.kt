package com.dweekly.cyrinx.chat.app

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.net.Uri
import androidx.annotation.RequiresApi
import com.dweekly.cyrinx.chat.ChatJpeg
import com.dweekly.cyrinx.chat.ChatPicture
import com.dweekly.cyrinx.chat.ChatPictureId
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import kotlin.math.max
import kotlin.math.roundToInt

/** The platform side of pictures: makes one small enough to send as sound, and decodes a received one.
 * Slow; not for the main thread. */
object ChatPictureImages {
    /** How much sound a picture may cost, by the bytes of it that fit (ENVELOPE.md section 12). */
    enum class Size(val maxLength: Int) {
        /** Half a turn of a phone's sending format: two sound frames. */
        SMALL(5_361),
        MEDIUM(ChatPictures.PART_LENGTH),
        LARGE(3 * ChatPictures.PART_LENGTH),
    }

    /** Longest side in pixels, then JPEG quality; the first that fits is sent. */
    private val SIDES = intArrayOf(640, 512, 384, 288, 192, 128)
    private val QUALITIES = intArrayOf(65, 45, 30)

    /**
     * The picture at [uri], redrawn: upright, sRGB, on white where it is see-through, and with nothing
     * of the original file but its pixels. Null when it cannot be read or not be made small enough.
     */
    @RequiresApi(28)
    fun encode(resolver: ContentResolver, uri: Uri, size: Size): ChatPicture? {
        val original =
            try {
                ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { decoder, info, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
                    val scale = minOf(1.0, SIDES[0].toDouble() / max(info.size.width, info.size.height))
                    decoder.setTargetSize(scaled(info.size.width, scale), scaled(info.size.height, scale))
                }
            } catch (_: java.io.IOException) {
                return null
            } catch (_: SecurityException) {
                return null
            }
        val longest = max(original.width, original.height)
        for (side in SIDES.map { minOf(it, longest) }.distinct()) {
            val drawn = onWhite(original, side.toDouble() / longest)
            for (quality in QUALITIES) {
                val out = ByteArrayOutputStream()
                if (!drawn.compress(Bitmap.CompressFormat.JPEG, quality, out)) return null
                val data = ChatJpeg.stripped(out.toByteArray()) ?: return null
                if (data.size <= size.maxLength) {
                    val id = ByteArray(ChatPicture.ID_LENGTH).also(SecureRandom()::nextBytes)
                    val digest = MessageDigest.getInstance("SHA-256").digest(data)
                    return ChatPicture(ChatPictureId(id), digest, drawn.width, drawn.height, data)
                }
            }
        }
        return null
    }

    /** The picture's pixels, or null when the system's decoder refuses it or finds another size. Only
     * for data that [ChatJpeg.check] accepted. */
    fun decode(picture: ChatPicture): Bitmap? =
        BitmapFactory.decodeByteArray(picture.data, 0, picture.data.size)
            ?.takeIf { it.width == picture.width && it.height == picture.height }

    fun canDecode(picture: ChatPicture): Boolean {
        val bitmap = decode(picture) ?: return false
        bitmap.recycle()
        return true
    }

    private fun scaled(length: Int, scale: Double) = (length * scale).roundToInt().coerceAtLeast(1)

    private fun onWhite(source: Bitmap, scale: Double): Bitmap {
        val sized = Bitmap.createScaledBitmap(source, scaled(source.width, scale), scaled(source.height, scale), true)
        val drawn = Bitmap.createBitmap(sized.width, sized.height, Bitmap.Config.ARGB_8888)
        Canvas(drawn).apply {
            drawColor(Color.WHITE)
            drawBitmap(sized, 0f, 0f, null)
        }
        return drawn
    }
}
