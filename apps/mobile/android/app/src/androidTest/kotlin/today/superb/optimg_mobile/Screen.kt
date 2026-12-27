package today.superb.optimg_mobile

import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import java.io.ByteArrayOutputStream
import java.util.regex.Pattern

class Screen {
    val device: UiDevice = UiDevice.getInstance(InstrumentationRegistry.getInstrumentation())

    fun find(text: String): UiObject2? {
        val pattern = Pattern.compile(".*${Pattern.quote(text)}.*", Pattern.DOTALL)
        return device.findObject(By.desc(pattern)) ?: device.findObject(By.text(pattern))
    }

    fun see(text: String): UiObject2 {
        var found: UiObject2? = null
        try {
            Fixtures.waitFor(text, 60) { find(text).also { found = it } != null }
        } catch (error: IllegalStateException) {
            val content = ByteArrayOutputStream().also { device.dumpWindowHierarchy(it) }
            throw IllegalStateException("${error.message}\n$content")
        }
        return found!!
    }

    fun tapDialog(button: String) {
        val id = By.res(Pattern.compile(".*:id/$button"))
        Fixtures.waitFor("the button $button of Android's dialog", 60) { device.hasObject(id) }
        device.findObject(id).click()
        Fixtures.waitFor("the dialog closes") { !device.hasObject(id) }
    }
}
