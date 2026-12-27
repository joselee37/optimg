package today.superb.optimg_mobile

import android.Manifest
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.media.ExifInterface
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecInfo.CodecCapabilities
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import android.os.ParcelFileDescriptor
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.security.MessageDigest

class Fixtures {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    val context: Context = instrumentation.targetContext
    private val own = File(context.getExternalFilesDir(null), "fixtures").apply { mkdirs() }

    fun shell(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(instrumentation.uiAutomation.executeShellCommand(command))
            .use { it.readBytes().decodeToString() }

    fun grant(vararg permissions: String) = permissions.forEach {
        instrumentation.uiAutomation.grantRuntimePermission(context.packageName, it)
    }

    fun grantEverything() {
        if (Build.VERSION.SDK_INT >= 33) {
            grant(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
        } else {
            grant(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        grant(Manifest.permission.ACCESS_MEDIA_LOCATION)
    }

    fun put(name: String, bytes: ByteArray) {
        val file = File(own, name).apply { writeBytes(bytes) }
        shell("mkdir -p $FOLDER")
        shell("cp ${file.path} $FOLDER/$name")
        file.delete()
        scan(name)
        waitFor("$name in the library") { isListed(name) }
    }

    fun scan(name: String) {
        shell("content call --uri content://media --method scan_file --arg $FOLDER/$name")
    }

    private fun isListed(name: String) = shell(
        "content query --uri content://media/external/file --projection _display_name " +
            "--where relative_path='$RELATIVE_FOLDER'",
    ).lines().any { it.endsWith("_display_name=$name") }

    fun remove() {
        shell("rm -rf $FOLDER")
        shell("content call --uri content://media --method scan_volume --arg external_primary")
        own.deleteRecursively()
    }

    fun photo(color: Int = Color.BLUE): ByteArray {
        val file = File(own, "made.jpg")
        val bitmap = Bitmap.createBitmap(640, 480, Bitmap.Config.ARGB_8888).apply { eraseColor(color) }
        file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it) }
        ExifInterface(file.path).apply {
            setAttribute(ExifInterface.TAG_GPS_LATITUDE, "37/1,33/1,5940/100")
            setAttribute(ExifInterface.TAG_GPS_LATITUDE_REF, "N")
            setAttribute(ExifInterface.TAG_GPS_LONGITUDE, "126/1,58/1,4080/100")
            setAttribute(ExifInterface.TAG_GPS_LONGITUDE_REF, "E")
            setAttribute(ExifInterface.TAG_DATETIME_ORIGINAL, "2024:03:02 10:20:30")
            setAttribute(ExifInterface.TAG_OFFSET_TIME_ORIGINAL, "+00:00")
            saveAttributes()
        }
        return file.readBytes().also { file.delete() }
    }

    fun video(): ByteArray {
        val file = File(own, "made.mp4")
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 320, 240).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, CodecCapabilities.COLOR_FormatYUV420Flexible)
            setInteger(MediaFormat.KEY_BIT_RATE, 200_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, 10)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
        val muxer = MediaMuxer(file.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        muxer.setLocation(37.5665f, 126.978f)
        val info = MediaCodec.BufferInfo()
        var track = -1
        var sent = 0
        while (true) {
            if (sent <= FRAMES) {
                val input = codec.dequeueInputBuffer(10_000)
                if (input >= 0) {
                    val end = if (sent == FRAMES) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0
                    val size = if (sent == FRAMES) 0 else 320 * 240 * 3 / 2
                    codec.queueInputBuffer(input, 0, size, sent * 100_000L, end)
                    sent++
                }
            }
            val output = codec.dequeueOutputBuffer(info, 10_000)
            if (output == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                track = muxer.addTrack(codec.outputFormat)
                muxer.start()
            } else if (output >= 0) {
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    muxer.writeSampleData(track, codec.getOutputBuffer(output)!!, info)
                }
                codec.releaseOutputBuffer(output, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
            }
        }
        codec.stop()
        codec.release()
        muxer.stop()
        muxer.release()
        return file.readBytes().also { file.delete() }
    }

    companion object {
        const val RELATIVE_FOLDER = "DCIM/optimg-test/"
        const val FOLDER = "/sdcard/DCIM/optimg-test"
        private const val FRAMES = 5

        fun sha256(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

        fun waitFor(what: String, seconds: Int = 30, condition: () -> Boolean) {
            val end = System.nanoTime() + seconds * 1_000_000_000L
            while (!condition()) {
                check(System.nanoTime() < end) { "never happened: $what" }
                Thread.sleep(100)
            }
        }
    }
}
