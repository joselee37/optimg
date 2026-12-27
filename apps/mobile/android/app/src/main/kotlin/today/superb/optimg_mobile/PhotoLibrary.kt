package today.superb.optimg_mobile

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.provider.MediaStore.Files.FileColumns
import java.io.File
import java.io.FileNotFoundException
import java.security.MessageDigest
import java.util.UUID

class PhotoUnavailable : Exception()

@Suppress("EnumEntryName")
enum class PhotoFileKind { photo, video }

data class PhonePhoto(val id: String, val modifiedAt: Long, val takenAt: Long, val isVideo: Boolean)

data class PhotoFile(val kind: PhotoFileKind, val name: String)

data class ExportedFile(val path: String, val sha256: String, val size: Long)

class PhotoLibrary(
    private val context: Context,
    private val temporary: File = File(context.cacheDir, "photos"),
) {
    init {
        temporary.deleteRecursively()
    }

    fun hasFullAccess(): Boolean =
        permissions.all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    fun list(): List<PhonePhoto> {
        val versions = MediaStore.getExternalVolumeNames(context).associateWith { MediaStore.getVersion(context, it) }
        val columns = arrayOf(
            FileColumns._ID,
            FileColumns.VOLUME_NAME,
            FileColumns.MEDIA_TYPE,
            FileColumns.GENERATION_MODIFIED,
            FileColumns.DATE_TAKEN,
            FileColumns.DATE_MODIFIED,
        )
        val types = "${FileColumns.MEDIA_TYPE} IN (${FileColumns.MEDIA_TYPE_IMAGE}, ${FileColumns.MEDIA_TYPE_VIDEO})"
        val files = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)
        return context.contentResolver.query(files, columns, types, null, null)!!.use { rows ->
            buildList {
                while (rows.moveToNext()) {
                    val volume = rows.getString(1)
                    val version = versions[volume] ?: continue
                    add(
                        PhonePhoto(
                            id = "$volume/$version/${rows.getLong(0)}",
                            modifiedAt = rows.getLong(3),
                            takenAt = if (rows.isNull(4)) rows.getLong(5) * 1_000_000 else rows.getLong(4) * 1_000,
                            isVideo = rows.getInt(2) == FileColumns.MEDIA_TYPE_VIDEO,
                        ),
                    )
                }
            }
        }
    }

    fun files(id: String): List<PhotoFile> {
        val columns = arrayOf(FileColumns.MEDIA_TYPE, FileColumns.DISPLAY_NAME)
        return context.contentResolver.query(uri(id), columns, null, null, null)!!.use { row ->
            if (!row.moveToFirst()) throw PhotoUnavailable()
            val isVideo = row.getInt(0) == FileColumns.MEDIA_TYPE_VIDEO
            listOf(PhotoFile(if (isVideo) PhotoFileKind.video else PhotoFileKind.photo, row.getString(1)))
        }
    }

    fun export(id: String, kind: PhotoFileKind): ExportedFile {
        val original = MediaStore.setRequireOriginal(uri(id, kind))
        val options = Bundle()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            options.putBoolean(MediaStore.EXTRA_ACCEPT_ORIGINAL_MEDIA_FORMAT, true)
        }
        val source = try {
            context.contentResolver.openTypedAssetFileDescriptor(original, "*/*", options)
        } catch (_: FileNotFoundException) {
            null
        } ?: throw PhotoUnavailable()
        val copy = File(temporary, UUID.randomUUID().toString())
        val hash = MessageDigest.getInstance("SHA-256")
        try {
            source.createInputStream().use { input ->
                temporary.mkdirs()
                copy.outputStream().use { output ->
                    val buffer = ByteArray(1 shl 20)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                        hash.update(buffer, 0, count)
                    }
                }
            }
        } catch (error: Exception) {
            copy.delete()
            throw error
        }
        return ExportedFile(copy.path, hash.digest().joinToString("") { "%02x".format(it) }, copy.length())
    }

    private fun uri(id: String, kind: PhotoFileKind? = null) = id.split('/').let { (volume, version, number) ->
        if (volume !in MediaStore.getExternalVolumeNames(context) || MediaStore.getVersion(context, volume) != version) {
            throw PhotoUnavailable()
        }
        when (kind) {
            PhotoFileKind.photo -> MediaStore.Images.Media.getContentUri(volume, number.toLong())
            PhotoFileKind.video -> MediaStore.Video.Media.getContentUri(volume, number.toLong())
            null -> MediaStore.Files.getContentUri(volume, number.toLong())
        }
    }

    companion object {
        val permissions = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            listOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
        } else {
            listOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        } + Manifest.permission.ACCESS_MEDIA_LOCATION
    }
}
