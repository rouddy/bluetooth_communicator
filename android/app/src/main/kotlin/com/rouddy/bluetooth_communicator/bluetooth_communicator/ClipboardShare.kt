package com.rouddy.bluetooth_communicator.bluetooth_communicator

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.text.Html
import android.util.AtomicFile
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.ClipboardMessage
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.DeliveryStatus
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.Envelope
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.PeerId
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.PeerState
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException

/** Clipboard I/O and deferred sends on the engine's main looper. */
@SuppressLint("StaticFieldLeak") // Holds the application context only.
object ClipboardShare {
    private const val PREF_SHARING = "pref_clipboard_sharing"
    private const val RETENTION_MS = 24 * 60 * 60 * 1000L
    private const val SEND_TTL_MS = 60_000L

    private data class Pending(val msgId: Long, val text: String, val expiresAt: Long)
    private val sending = mutableMapOf<PeerId, Long>()
    private val expiryTimers = mutableMapOf<PeerId, Runnable>()
    private val handler = Handler(Looper.getMainLooper())
    private lateinit var context: Context

    fun init(context: Context) {
        this.context = context.applicationContext
    }

    private val clipboard get() = context.getSystemService(ClipboardManager::class.java)
    private val prefs get() = context.getSharedPreferences("ble_service_prefs", Context.MODE_PRIVATE)

    var sharingEnabled: Boolean
        get() = prefs.getBoolean(PREF_SHARING, true)
        set(value) {
            prefs.edit().putBoolean(PREF_SHARING, value).apply()
        }

    fun receive(peerId: PeerId, data: Envelope.Data, done: (Int) -> Unit) {
        if (data.isReply || !data.ackRequested || data.payload.firstOrNull() != ClipboardMessage.OP_PUSH_TEXT) {
            return done(DeliveryStatus.UNSUPPORTED)
        }
        val text = ClipboardMessage.decodeText(data.payload) ?: return done(DeliveryStatus.MALFORMED)
        if (!sharingEnabled) return done(DeliveryStatus.DENIED)

        try {
            clipboard.setPrimaryClip(ClipData.newPlainText("클립보드", text))
        } catch (_: SecurityException) {
            return done(DeliveryStatus.ERROR)
        }
        done(DeliveryStatus.OK)
        emit(peerId, "received")
    }

    fun send(deviceId: String, hasFocus: Boolean) {
        val sessionPeer = BleRuntime.engine.connectedSessions().firstOrNull { it.deviceId == deviceId }?.peerId
        val peer = BleRuntime.store.peers().firstOrNull {
            it.state == PeerState.PAIRED && (it.deviceId == deviceId || it.peerId == sessionPeer)
        } ?: return emitForDevice(deviceId, "unpaired")
        val peerId = peer.peerId
        if (peerId in sending) return

        fun readFailed(result: String) {
            emit(peerId, result)
            replay(peerId)
        }

        if (!hasFocus) return readFailed("readDenied")
        val clip = try {
            clipboard.primaryClip
        } catch (_: SecurityException) {
            return readFailed("readDenied")
        }
        if (clip == null || clip.itemCount == 0) return readFailed("empty")
        val item = clip.getItemAt(0)
        val text = try {
            item.text?.toString()
                ?: item.htmlText?.let { Html.fromHtml(it, Html.FROM_HTML_MODE_LEGACY).toString() }
                ?: if (clip.description.hasMimeType("text/*")) item.coerceToText(context)?.toString() else null
        } catch (_: SecurityException) {
            return readFailed("readDenied")
        }
        if (text == null) return readFailed("notText")
        if (text.isEmpty()) return readFailed("empty")
        if (text.toByteArray(Charsets.UTF_8).size > ClipboardMessage.MAX_TEXT_BYTES) {
            return readFailed("tooLarge")
        }

        val pending = Pending(BleRuntime.store.nextMsgId(), text, System.currentTimeMillis() + RETENTION_MS)
        if (!save(peerId, pending)) return readFailed("storageError")
        replay(peerId)
    }

    fun replay() {
        BleRuntime.store.peers().filter { it.state == PeerState.PAIRED }.forEach { replay(it.peerId) }
    }

    private fun replay(peerId: PeerId) {
        if (peerId in sending) {
            emit(peerId, "sending")
        } else {
            trySend(peerId, announceQueued = true)
        }
    }

    fun connected(peerId: PeerId) {
        trySend(peerId)
    }

    fun peerRemoved(peerId: PeerId) {
        val hadSend = load(peerId) != null || peerId in sending
        clear(peerId)
        if (hadSend) emit(peerId, "unpaired")
    }

    private fun trySend(peerId: PeerId, announceQueued: Boolean = false) {
        if (peerId in sending) return
        val pending = load(peerId) ?: return
        val remaining = pending.expiresAt - System.currentTimeMillis()
        if (remaining <= 0L) {
            clear(peerId)
            emit(peerId, "expired")
            return
        }
        scheduleExpiry(peerId, remaining)
        if (!isConnected(peerId)) {
            if (announceQueued) emit(peerId, "queued")
            return
        }

        sending[peerId] = pending.msgId
        emit(peerId, "sending")
        val payload = ClipboardMessage.push(pending.text.toByteArray(Charsets.UTF_8))
        BleRuntime.engine.send(peerId, ClipboardMessage.PATH, payload, 0, minOf(SEND_TTL_MS, remaining), null,
            msgId = pending.msgId) { status ->
            if (sending[peerId] != pending.msgId) return@send
            sending.remove(peerId)
            if (status == DeliveryStatus.EXPIRED_NOT_SENT && !isConnected(peerId) &&
                pending.expiresAt > System.currentTimeMillis()
            ) {
                emit(peerId, "queued")
                return@send
            }
            clear(peerId)
            emit(peerId, "finished", status)
        }
    }

    private fun isConnected(peerId: PeerId) = BleRuntime.engine.connectedSessions().any { it.peerId == peerId }

    private fun scheduleExpiry(peerId: PeerId, remaining: Long) {
        expiryTimers.remove(peerId)?.let(handler::removeCallbacks)
        val expire = Runnable {
            if (peerId !in sending) trySend(peerId)
        }
        expiryTimers[peerId] = expire
        handler.postDelayed(expire, remaining)
    }

    private fun file(peerId: PeerId) = AtomicFile(File(context.noBackupFilesDir, "clipboard-$peerId.json"))

    private fun save(peerId: PeerId, pending: Pending): Boolean = runCatching {
        val bytes = JSONObject().put("msgId", pending.msgId).put("text", pending.text)
            .put("expiresAt", pending.expiresAt).toString().toByteArray(Charsets.UTF_8)
        val file = file(peerId)
        val stream = file.startWrite()
        try {
            stream.write(bytes)
            file.finishWrite(stream)
        } catch (error: Exception) {
            file.failWrite(stream)
            throw error
        }
    }.isSuccess

    private fun load(peerId: PeerId): Pending? = try {
        val json = JSONObject(file(peerId).readFully().toString(Charsets.UTF_8))
        Pending(json.getLong("msgId"), json.getString("text"), json.getLong("expiresAt"))
    } catch (_: FileNotFoundException) {
        null
    } catch (_: org.json.JSONException) {
        file(peerId).delete()
        null
    } catch (_: java.io.IOException) {
        null
    }

    private fun clear(peerId: PeerId) {
        sending.remove(peerId)
        expiryTimers.remove(peerId)?.let(handler::removeCallbacks)
        file(peerId).delete()
    }

    private fun emit(peerId: PeerId, result: String, status: Int? = null) {
        val deviceId = BleRuntime.engine.connectedSessions().firstOrNull { it.peerId == peerId }?.deviceId
            ?: BleRuntime.store.peers().firstOrNull { it.peerId == peerId }?.deviceId
            ?: return
        emitForDevice(deviceId, result, status, peerId)
    }

    private fun emitForDevice(deviceId: String, result: String, status: Int? = null, peerId: PeerId? = null) {
        BleEventBus.emit(
            mapOf("type" to "clipboard", "deviceId" to deviceId, "peerId" to peerId?.toString(),
                "result" to result, "status" to status)
        )
    }
}
