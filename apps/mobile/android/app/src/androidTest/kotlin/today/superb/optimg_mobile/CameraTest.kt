package today.superb.optimg_mobile

import android.Manifest
import android.content.Intent
import org.junit.Test

class CameraTest {
    private val fixtures = Fixtures()
    private val screen = Screen()

    @Test
    fun theCameraWorksAfterItIsAllowedInTheSettings() {
        fixtures.context.startActivity(
            Intent(fixtures.context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK),
        )
        screen.tapDialog("permission_deny_button")
        screen.see("optimg can't use the camera. Allow it in Settings.")
        Thread.sleep(2000)
        screen.see("Open Settings").click()
        Fixtures.waitFor("the settings") { screen.find("optimg can't use the camera") == null }
        fixtures.grant(Manifest.permission.CAMERA)
        screen.device.pressBack()
        screen.see("scan its QR code")
        Fixtures.waitFor("the camera") { screen.find("optimg can't use the camera") == null }
        Thread.sleep(2000)
        check(screen.find("optimg can't use the camera") == null)
    }
}
