package today.superb.optimg_mobile

import android.Manifest
import android.os.Build
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class AccessTest {
    private val fixtures = Fixtures()
    private val library = PhotoLibrary(fixtures.context)

    @After
    fun remove() = fixtures.remove()

    @Test
    fun onlyAllPhotosAndVideosWithTheirLocationsCountAsAccess() {
        assumeTrue(Build.VERSION.SDK_INT >= 34)
        assertFalse("run this test on a fresh install", library.hasFullAccess())
        fixtures.grant(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
        assertFalse(library.hasFullAccess())
        fixtures.grant(Manifest.permission.READ_MEDIA_IMAGES)
        assertFalse(library.hasFullAccess())
        fixtures.grant(Manifest.permission.READ_MEDIA_VIDEO)
        assertFalse(library.hasFullAccess())

        val photo = fixtures.photo()
        val video = fixtures.video()
        fixtures.put("access.jpg", photo)
        fixtures.put("access.mp4", video)
        val items = library.list().associateBy { library.files(it.id).single().name }
        val photoId = items.getValue("access.jpg").id
        val videoId = items.getValue("access.mp4").id
        assertThrows(Exception::class.java) { library.export(photoId, PhotoFileKind.photo) }
        assertThrows(Exception::class.java) { library.export(videoId, PhotoFileKind.video) }

        fixtures.grant(Manifest.permission.ACCESS_MEDIA_LOCATION)
        assertTrue(library.hasFullAccess())
        assertEquals(Fixtures.sha256(photo), library.export(photoId, PhotoFileKind.photo).sha256)
        assertEquals(Fixtures.sha256(video), library.export(videoId, PhotoFileKind.video).sha256)
    }
}
