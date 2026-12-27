package today.superb.optimg_mobile

import android.Manifest
import android.content.Intent
import android.content.IntentFilter
import android.os.PatternMatcher
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Test

class PrivacyPolicyTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val fixtures = Fixtures()

    @Test
    fun itOpensInTheBrowserBeforeAPcIsConnected() {
        fixtures.grant(Manifest.permission.CAMERA)
        val page = IntentFilter(Intent.ACTION_VIEW).apply {
            addDataScheme("https")
            addDataAuthority("github.com", null)
            addDataPath("/joselee37/optimg/blob/main/PRIVACY.md", PatternMatcher.PATTERN_LITERAL)
        }
        val browser = instrumentation.addMonitor(page, null, true)
        fixtures.context.startActivity(
            Intent(fixtures.context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK),
        )
        Screen().see("Privacy policy").click()
        Fixtures.waitFor("the privacy policy") { browser.hits == 1 }
    }
}
