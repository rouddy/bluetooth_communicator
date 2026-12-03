package com.rouddy.bluetooth_communicator.bluetooth_communicator

import com.rouddy.bluetooth_communicator.api.IBleCommunicator
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.AppIdentity
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.PeerId
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.PeerState
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.PeerSummary
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.StoredPeer
import org.json.JSONArray
import org.json.JSONObject

/** An immutable snapshot safe to hand from the engine's main thread to binder threads. */
data class AppPeerSnapshot(
    val peer: StoredPeer,
    val connected: Boolean,
    val apps: List<AppIdentity>?,
    val appStateCurrent: Boolean
) {
    fun stateFor(identities: Set<AppIdentity>): Int = when {
        apps == null -> IBleCommunicator.APP_UNKNOWN
        apps.any { it in identities } -> IBleCommunicator.APP_AVAILABLE
        else -> IBleCommunicator.APP_UNAVAILABLE
    }
}

/** Last advertised app identities, including confirmed empty lists, kept across restarts. */
class PeerAppDirectory(saved: String?, private val save: (String) -> Unit) {
    private val known = LinkedHashMap<PeerId, List<AppIdentity>>()

    init {
        runCatching { JSONArray(saved ?: "[]") }.getOrNull()?.let { peers ->
            for (i in 0 until peers.length()) {
                val json = peers.optJSONObject(i) ?: continue
                val peer = runCatching { PeerId.parse(json.getString("peerId")) }.getOrNull() ?: continue
                val apps = json.optJSONArray("apps") ?: continue
                known[peer] = (0 until apps.length()).mapNotNull { index ->
                    val app = apps.optJSONObject(index) ?: return@mapNotNull null
                    val name = app.optString("package")
                    val cert = app.optString("cert")
                    if (name.isBlank() || cert.isBlank()) null else AppIdentity(name, cert)
                }
            }
        }
    }

    /** Called on the main thread before notifying AIDL listeners. Null CAPS never erase history. */
    fun update(peers: List<PeerSummary>): List<AppPeerSnapshot> {
        // Authentication failures need re-pairing, but aren't an app removal.
        val paired = peers.filter { it.peer.state != PeerState.UNPAIRED_BY_PEER }
        val ids = paired.map { it.peer.peerId }.toSet()
        var changed = known.keys.retainAll(ids)
        paired.forEach { summary ->
            summary.caps?.apps?.toList()?.let { apps ->
                if (known[summary.peer.peerId] != apps) {
                    known[summary.peer.peerId] = apps
                    changed = true
                }
            }
        }
        if (changed) persist()
        return paired.map { summary ->
            AppPeerSnapshot(
                summary.peer, summary.connected, known[summary.peer.peerId],
                appStateCurrent = summary.connected && summary.caps != null
            )
        }
    }

    private fun persist() {
        val peers = JSONArray()
        known.forEach { (peer, apps) ->
            val identities = JSONArray()
            apps.forEach { identities.put(JSONObject().put("package", it.packageName).put("cert", it.certHash)) }
            peers.put(JSONObject().put("peerId", peer.toString()).put("apps", identities))
        }
        save(peers.toString())
    }
}
