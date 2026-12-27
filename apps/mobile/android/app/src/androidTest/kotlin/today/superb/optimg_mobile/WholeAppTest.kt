package today.superb.optimg_mobile

import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.util.Base64
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import java.io.File
import java.util.regex.Pattern

class WholeAppTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val device = UiDevice.getInstance(instrumentation)
    private val fixtures = Fixtures()
    private val library = PhotoLibrary(fixtures.context, File(fixtures.context.cacheDir, "test-photos"))
    private lateinit var qr: String
    private lateinit var relay: PcRelay

    @Before
    fun setUp() {
        val encoded = checkNotNull(InstrumentationRegistry.getArguments().getString("qr")) { "run mise run test-android" }
        qr = Base64.decode(encoded, Base64.URL_SAFE).decodeToString()
        val pc = Uri.parse(qr)
        relay = PcRelay(
            fixtures.context,
            pc.getQueryParameter("pcId")!!,
            pc.getQueryParameter("host")!!,
            pc.getQueryParameter("port")!!.toInt(),
        )
        assertFalse("run this test on a fresh install", library.hasFullAccess())
    }

    @After
    fun tearDown() {
        relay.close()
        fixtures.remove()
    }

    private fun find(text: String): UiObject2? {
        val pattern = Pattern.compile(".*${Pattern.quote(text)}.*", Pattern.DOTALL)
        return device.findObject(By.desc(pattern)) ?: device.findObject(By.text(pattern))
    }

    private fun see(text: String): UiObject2 {
        var found: UiObject2? = null
        try {
            Fixtures.waitFor(text, 60) { find(text).also { found = it } != null }
        } catch (error: IllegalStateException) {
            val screen = java.io.ByteArrayOutputStream().also { device.dumpWindowHierarchy(it) }
            throw IllegalStateException("${error.message}\n$screen")
        }
        return found!!
    }

    private fun launch() {
        val intent = Intent(fixtures.context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            .putExtra("OPTIMG_TEST_QR", qr)
        fixtures.context.startActivity(intent)
    }

    private fun tapDialog(button: String) {
        val id = By.res(Pattern.compile(".*:id/$button"))
        Fixtures.waitFor("the button $button of Android's dialog", 60) { device.hasObject(id) }
        device.findObject(id).click()
        Fixtures.waitFor("the dialog closes") { !device.hasObject(id) }
    }

    private fun backUp(result: String) {
        Fixtures.waitFor("[backup] can be used", 60) { device.findObject(By.desc("backup"))?.isEnabled == true }
        device.findObject(By.desc("backup")).click()
        see(result)
    }

    @Test
    fun connectBackUpEditAndBackUpAgain() {
        val photo = fixtures.photo(Color.RED)
        val video = fixtures.video()
        val motion = fixtures.photo(Color.BLUE) + video
        val edited = fixtures.photo(Color.GREEN)
        fixtures.put("photo.jpg", photo)
        fixtures.put("video.mp4", video)
        fixtures.put("motion.jpg", motion)

        launch()
        see("Test QR code").click()
        tapDialog("permission_deny_button")
        see("optimg needs access to all your photos and videos.")
        Thread.sleep(3000)
        see("optimg needs access to all your photos and videos.")
        see("Open Settings")

        launch()
        see("PC: optimg test PC")
        tapDialog("permission_allow_all_button")
        assertNull(find("Live Photo"))
        val count = library.list().size
        assertEquals("only the photos of this test are on the emulator", 3, count)

        backUp("Saved 3 items to the PC.")
        backUp("Nothing new to back up.")

        fixtures.put("photo.jpg", edited)
        backUp("Saved 1 item to the PC.")
        backUp("Nothing new to back up.")

        val expected = listOf(photo, video, motion, edited).map(Fixtures::sha256).sorted()
        File(fixtures.context.getExternalFilesDir(null), "expected.txt").writeText(expected.joinToString("\n", postfix = "\n"))
    }
}
