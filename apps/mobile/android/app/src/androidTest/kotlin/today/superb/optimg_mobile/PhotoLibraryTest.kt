package today.superb.optimg_mobile

import android.content.ContentValues
import android.graphics.Color
import android.media.ExifInterface
import android.net.Uri
import android.provider.MediaStore
import android.system.ErrnoException
import android.system.OsConstants
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.IOException
import java.time.Instant

class PhotoLibraryTest {
    private val fixtures = Fixtures()
    private val temporary = File(fixtures.context.cacheDir, "test-photos")
    private lateinit var library: PhotoLibrary
    private val inserted = mutableListOf<Uri>()

    @Before
    fun setUp() {
        fixtures.grantEverything()
        library = PhotoLibrary(fixtures.context, temporary)
    }

    @After
    fun remove() {
        inserted.forEach { fixtures.context.contentResolver.delete(it, null) }
        fixtures.remove()
        temporary.deleteRecursively()
    }

    private fun find(name: String) = library.list().single { library.files(it.id).single().name == name }

    private fun listed(name: String) = library.list().any { library.files(it.id).single().name == name }

    private fun insertUnfinished(name: String): Uri {
        val resolver = fixtures.context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
            put(MediaStore.MediaColumns.RELATIVE_PATH, Fixtures.RELATIVE_FOLDER)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)!!
        inserted += uri
        resolver.openOutputStream(uri)!!.use { it.write(fixtures.photo()) }
        return uri
    }

    private fun mark(uri: Uri, column: String, value: Int) {
        fixtures.context.contentResolver.update(uri, ContentValues().apply { put(column, value) }, null)
    }

    @Test
    fun aPhotoKeepsItsBytesAndItsPosition() {
        val photo = fixtures.photo()
        fixtures.put("position.jpg", photo)
        val item = find("position.jpg")
        assertFalse(item.isVideo)
        assertEquals(Instant.parse("2024-03-02T10:20:30Z").toEpochMilli() * 1000, item.takenAt)
        assertEquals(listOf(PhotoFile(PhotoFileKind.photo, "position.jpg")), library.files(item.id))

        val exported = library.export(item.id, PhotoFileKind.photo)
        assertArrayEquals(photo, File(exported.path).readBytes())
        assertEquals(Fixtures.sha256(photo), exported.sha256)
        assertEquals(photo.size.toLong(), exported.size)
        assertNotNull(ExifInterface(exported.path).getAttribute(ExifInterface.TAG_GPS_LATITUDE))
    }

    @Test
    fun aVideoKeepsItsBytesAndItsPosition() {
        val video = fixtures.video()
        assertTrue("the test video has a position", video.decodeToString().contains("+37.56"))
        fixtures.put("position.mp4", video)
        val item = find("position.mp4")
        assertTrue(item.isVideo)
        assertEquals(listOf(PhotoFile(PhotoFileKind.video, "position.mp4")), library.files(item.id))
        assertArrayEquals(video, File(library.export(item.id, PhotoFileKind.video).path).readBytes())
    }

    @Test
    fun aMotionPhotoKeepsItsVideo() {
        val motion = fixtures.photo() + fixtures.video()
        fixtures.put("motion.jpg", motion)
        val item = find("motion.jpg")
        assertFalse(item.isVideo)
        assertArrayEquals(motion, File(library.export(item.id, PhotoFileKind.photo).path).readBytes())
    }

    @Test
    fun aVideoLargerThanTheMemoryOfTheAppIsExported() {
        fixtures.put("large.mp4", fixtures.video())
        fixtures.shell("truncate -s 700M ${Fixtures.FOLDER}/large.mp4")
        fixtures.scan("large.mp4")
        assertTrue(Runtime.getRuntime().maxMemory() < 700L shl 20)
        val exported = library.export(find("large.mp4").id, PhotoFileKind.video)
        assertEquals(700L shl 20, exported.size)
        assertEquals(fixtures.shell("sha256sum ${Fixtures.FOLDER}/large.mp4").substringBefore(' '), exported.sha256)
    }

    @Test
    fun anUnchangedPhotoStaysTheSameAndAnEditedOneDoesNot() {
        fixtures.put("edited.jpg", fixtures.photo(Color.RED))
        val before = find("edited.jpg")
        assertEquals(before, find("edited.jpg"))

        val edited = fixtures.photo(Color.GREEN)
        fixtures.put("edited.jpg", edited)
        Fixtures.waitFor("a new generation") { find("edited.jpg").modifiedAt != before.modifiedAt }
        val after = find("edited.jpg")
        assertTrue(after.modifiedAt > before.modifiedAt)
        assertEquals(Fixtures.sha256(edited), library.export(after.id, PhotoFileKind.photo).sha256)
    }

    @Test
    fun anEditThatKeepsTheTimeIsNoticed() {
        fixtures.put("same.jpg", fixtures.photo(Color.RED))
        val before = find("same.jpg")
        val uri = MediaStore.Images.Media.getContentUri("external_primary", before.id.substringAfterLast('/').toLong())
        val seconds = modifiedSeconds(uri)
        fixtures.put("same.jpg", fixtures.photo(Color.GREEN) + ByteArray(1))
        fixtures.shell("touch -d @$seconds ${Fixtures.FOLDER}/same.jpg")
        fixtures.scan("same.jpg")
        assertEquals(seconds, modifiedSeconds(uri))
        assertNotEquals(before.modifiedAt, find("same.jpg").modifiedAt)
    }

    private fun modifiedSeconds(uri: Uri): Long =
        fixtures.context.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATE_MODIFIED), null, null, null)!!
            .use { it.moveToFirst(); it.getLong(0) }

    @Test
    fun theTrashAndUnfinishedFilesAreNotListed() {
        val photo = insertUnfinished("photo.jpg")
        assertFalse(listed("photo.jpg"))
        mark(photo, MediaStore.MediaColumns.IS_PENDING, 0)
        assertTrue(listed("photo.jpg"))
        mark(photo, MediaStore.MediaColumns.IS_TRASHED, 1)
        assertFalse(listed("photo.jpg"))
    }

    @Test
    fun anIdFromBeforeMediaStoreStartedOverIsNotUsed() {
        fixtures.put("version.jpg", fixtures.photo())
        val (volume, _, number) = find("version.jpg").id.split('/')
        val old = "$volume/older version/$number"
        assertThrows(PhotoUnavailable::class.java) { library.files(old) }
        assertThrows(PhotoUnavailable::class.java) { library.export(old, PhotoFileKind.photo) }
    }

    @Test
    fun aDeletedPhotoIsUnavailableAndLeavesNoFile() {
        fixtures.put("deleted.jpg", fixtures.photo())
        val id = find("deleted.jpg").id
        fixtures.shell("rm ${Fixtures.FOLDER}/deleted.jpg")
        assertThrows(PhotoUnavailable::class.java) { library.export(id, PhotoFileKind.photo) }
        assertEquals(emptyList<String>(), temporary.list().orEmpty().toList())
    }

    @Test
    fun exportsGoOnAfterAndroidEmptiedTheCache() {
        fixtures.put("cache.jpg", fixtures.photo())
        val id = find("cache.jpg").id
        library.export(id, PhotoFileKind.photo)
        temporary.deleteRecursively()
        library.export(id, PhotoFileKind.photo)
    }

    @Test
    fun aPhotoIsNotCalledUnavailableIfOnlyItsCopyFails() {
        fixtures.put("copy.jpg", fixtures.photo())
        val id = find("copy.jpg").id
        temporary.deleteRecursively()
        temporary.writeText("in the way")
        val error = assertThrows(IOException::class.java) { library.export(id, PhotoFileKind.photo) }
        assertTrue(error.cause is ErrnoException)
    }

    @Test
    fun filesOfAnEarlierRunAreDeleted() {
        temporary.mkdirs()
        File(temporary, "left").writeText("left")
        PhotoLibrary(fixtures.context, temporary)
        assertEquals(emptyList<String>(), temporary.list().orEmpty().toList())
    }

    @Test
    fun errorsHaveTheCodesTheAppKnows() {
        val full = IOException("write failed", ErrnoException("write", OsConstants.ENOSPC))
        assertEquals("PhotoUnavailable", errorCode(PhotoUnavailable()))
        assertEquals("ENOSPC", errorCode(full))
        assertEquals("IOException", errorCode(IOException("other")))
    }
}
