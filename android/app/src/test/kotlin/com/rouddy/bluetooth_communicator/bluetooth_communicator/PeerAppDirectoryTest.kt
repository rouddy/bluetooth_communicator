package com.rouddy.bluetooth_communicator.bluetooth_communicator

import com.rouddy.bluetooth_communicator.api.IBleCommunicator
import com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol.*
import org.junit.Assert.*
import org.junit.Test

class PeerAppDirectoryTest {
    private val caller = AppIdentity("com.example.app", "ab".repeat(32))
    private val peer = StoredPeer(PeerId(ByteArray(16) { 1 }), "B", "BB", Platform.ANDROID, PeerState.PAIRED)
    private fun summary(connected: Boolean, apps: List<AppIdentity>?) =
        PeerSummary(peer, connected, apps?.let { Capabilities(emptyList(), it) })

    @Test fun `connected app removal changes availability without removing the paired phone`() {
        val directory = PeerAppDirectory(null) {}
        assertEquals(IBleCommunicator.APP_AVAILABLE, directory.update(listOf(summary(true, listOf(caller)))).single().stateFor(setOf(caller)))
        val missing = directory.update(listOf(summary(true, emptyList()))).single()
        assertEquals(peer, missing.peer)
        assertTrue(missing.appStateCurrent)
        assertEquals(IBleCommunicator.APP_UNAVAILABLE, missing.stateFor(setOf(caller)))
    }

    @Test fun `disconnect restart and fresh CAPS distinguish a removed app from a dropped link`() {
        var saved: String? = null
        val directory = PeerAppDirectory(null) { saved = it }
        directory.update(listOf(summary(true, listOf(caller))))
        val restarted = PeerAppDirectory(saved) { saved = it }
        val offline = restarted.update(listOf(summary(false, null))).single()
        assertEquals(IBleCommunicator.APP_AVAILABLE, offline.stateFor(setOf(caller)))
        assertFalse(offline.appStateCurrent)
        val checking = restarted.update(listOf(summary(true, null))).single()
        assertEquals(IBleCommunicator.APP_AVAILABLE, checking.stateFor(setOf(caller)))
        assertFalse(checking.appStateCurrent)
        val missing = restarted.update(listOf(summary(true, emptyList()))).single()
        assertEquals(IBleCommunicator.APP_UNAVAILABLE, missing.stateFor(setOf(caller)))
        assertEquals(IBleCommunicator.APP_UNAVAILABLE,
            PeerAppDirectory(saved) {}.update(listOf(summary(false, null))).single().stateFor(setOf(caller)))
    }

    @Test fun `no CAPS is unknown and each calling app is checked by package and certificate`() {
        val directory = PeerAppDirectory("bad JSON") {}
        assertEquals(IBleCommunicator.APP_UNKNOWN, directory.update(listOf(summary(true, null))).single().stateFor(setOf(caller)))
        val snapshot = directory.update(listOf(summary(true, listOf(caller)))).single()
        assertEquals(IBleCommunicator.APP_UNAVAILABLE, snapshot.stateFor(setOf(caller.copy(certHash = "cd".repeat(32)))))
        assertEquals(IBleCommunicator.APP_UNAVAILABLE, snapshot.stateFor(setOf(caller.copy(packageName = "other.app"))))
    }

    @Test fun `unpairing removes persisted app history`() {
        var saved: String? = null
        val directory = PeerAppDirectory(null) { saved = it }
        directory.update(listOf(summary(true, listOf(caller))))
        assertTrue(directory.update(emptyList()).isEmpty())
        assertEquals(IBleCommunicator.APP_UNKNOWN,
            PeerAppDirectory(saved) {}.update(listOf(summary(false, null))).single().stateFor(setOf(caller)))
    }

    @Test fun `needing repair does not erase the last known app or pretend the phone was deleted`() {
        val directory = PeerAppDirectory(null) {}
        directory.update(listOf(summary(true, listOf(caller))))
        val repair = directory.update(listOf(PeerSummary(peer.copy(state = PeerState.REPAIR_NEEDED), false, null))).single()
        assertEquals(IBleCommunicator.APP_AVAILABLE, repair.stateFor(setOf(caller)))
        assertFalse(repair.connected)
        assertFalse(repair.appStateCurrent)
    }
}
