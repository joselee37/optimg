package today.superb.optimg_mobile

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.system.ErrnoException
import android.system.OsConstants
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

fun errorCode(error: Exception): String {
    val cause = error.cause
    return if (cause is ErrnoException && cause.errno == OsConstants.ENOSPC) "ENOSPC" else error.javaClass.simpleName
}

class PhotoChannel(private val context: Context) : MethodChannel.MethodCallHandler {
    private val library = PhotoLibrary(context)
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun hasFullAccess() = library.hasFullAccess()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) = worker.execute {
        try {
            val answer = answer(call)
            main.post { if (answer === notImplemented) result.notImplemented() else result.success(answer) }
        } catch (error: Exception) {
            main.post { result.error(errorCode(error), error.message, null) }
        }
    }

    private fun answer(call: MethodCall): Any? = when (call.method) {
        "list" -> library.list().map {
            mapOf("id" to it.id, "modifiedAt" to it.modifiedAt, "takenAt" to it.takenAt, "isVideo" to it.isVideo)
        }
        "files" -> library.files(call.arguments()!!).map { mapOf("kind" to it.kind.name, "name" to it.name) }
        "export" -> library.export(call.argument("id")!!, PhotoFileKind.valueOf(call.argument("kind")!!)).let {
            mapOf("path" to it.path, "sha256" to it.sha256, "size" to it.size)
        }
        "lastAdded" -> emptyMap<String, String>()
        "appFolder" -> context.noBackupFilesDir.path
        else -> notImplemented
    }

    fun close() = worker.shutdown()

    private companion object {
        val notImplemented = Any()
    }
}
