package today.superb.optimg_mobile

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import java.io.IOException
import java.net.ServerSocket
import java.net.Socket
import kotlin.concurrent.thread

class PcRelay(context: Context, pcId: String, private val host: String, private val port: Int) : AutoCloseable {
    private val server = ServerSocket(0)
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val listener = object : NsdManager.RegistrationListener {
        override fun onServiceRegistered(info: NsdServiceInfo) {}
        override fun onServiceUnregistered(info: NsdServiceInfo) {}
        override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {}
        override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) = error("not announced: $errorCode")
    }

    init {
        thread {
            try {
                while (true) relay(server.accept())
            } catch (_: IOException) {
            }
        }
        val service = NsdServiceInfo().apply {
            serviceName = "optimg test PC"
            serviceType = "_optimg._tcp"
            port = server.localPort
            setAttribute("pcId", pcId)
        }
        nsd.registerService(service, NsdManager.PROTOCOL_DNS_SD, listener)
    }

    private fun relay(phone: Socket) {
        val pc = Socket(host, port)
        pump(phone, pc)
        pump(pc, phone)
    }

    private fun pump(from: Socket, to: Socket) = thread {
        try {
            from.getInputStream().copyTo(to.getOutputStream())
        } catch (_: IOException) {
        } finally {
            from.close()
            to.close()
        }
    }

    override fun close() {
        nsd.unregisterService(listener)
        server.close()
    }
}
