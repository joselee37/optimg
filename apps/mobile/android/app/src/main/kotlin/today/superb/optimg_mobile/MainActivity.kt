package today.superb.optimg_mobile

import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private lateinit var photos: PhotoChannel
    private var asked = false
    private var waiting: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        photos = PhotoChannel(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "optimg/photos").setMethodCallHandler { call, result ->
            when (call.method) {
                "requestFullAccess" -> requestFullAccess(result)
                "openSettings" -> {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
                    result.success(null)
                }
                "openPrivacyPolicy" -> {
                    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(PRIVACY_POLICY)))
                    result.success(null)
                }
                "testQr" -> result.success(testQr())
                else -> photos.onMethodCall(call, result)
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        photos.close()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun requestFullAccess(result: MethodChannel.Result) {
        if (asked || photos.hasFullAccess()) return result.success(photos.hasFullAccess())
        asked = true
        waiting = result
        val selection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            listOf(android.Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
        } else {
            emptyList()
        }
        requestPermissions((PhotoLibrary.permissions + selection).toTypedArray(), PHOTO_ACCESS)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != PHOTO_ACCESS) return
        waiting?.success(photos.hasFullAccess())
        waiting = null
    }

    private fun testQr(): String? {
        val isDebuggable = applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
        return if (isDebuggable) intent.getStringExtra("OPTIMG_TEST_QR") else null
    }

    private companion object {
        const val PHOTO_ACCESS = 7101
        const val PRIVACY_POLICY = "https://github.com/joselee37/optimg/blob/main/PRIVACY.md"
    }
}
