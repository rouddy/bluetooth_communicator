package com.rouddy.bluetooth_communicator.api;

import static org.junit.Assert.*;

import java.util.Arrays;
import java.util.Collections;
import org.junit.Test;

public class BlePeerTrackerTest {
    private static PeerInfo peer(String id, boolean connected, int state, boolean current) {
        PeerInfo peer = new PeerInfo();
        peer.peerId = id;
        peer.name = id;
        peer.connected = connected;
        peer.appState = state;
        peer.appStateCurrent = current;
        return peer;
    }

    @Test public void removingBClosesOnlyBsConversationAndLeavesCSelectable() {
        BlePeerTracker tracker = new BlePeerTracker();
        PeerInfo b = peer("B", true, IBleCommunicator.APP_AVAILABLE, true);
        PeerInfo c = peer("C", true, IBleCommunicator.APP_AVAILABLE, true);
        tracker.update(Arrays.asList(b, c));
        assertTrue(tracker.select("B"));
        BlePeerTracker.Notice notice = tracker.update(Arrays.asList(
                peer("B", true, IBleCommunicator.APP_UNAVAILABLE, true), c));
        assertEquals("B", notice.peerId);
        assertEquals(BlePeerTracker.Reason.APP_UNAVAILABLE, notice.reason);
        assertNull(tracker.getSelectedPeerId());
        assertEquals(Collections.singletonList(c), tracker.getAvailablePeers());
        assertNull(tracker.update(Arrays.asList(peer("B", true, IBleCommunicator.APP_UNAVAILABLE, true), c)));
    }

    @Test public void disconnectAndReconnectionChecksKeepTheConversationUntilAbsenceIsConfirmed() {
        BlePeerTracker tracker = new BlePeerTracker();
        tracker.update(Collections.singletonList(peer("B", true, IBleCommunicator.APP_AVAILABLE, true)));
        tracker.select("B");
        assertNull(tracker.update(Collections.singletonList(peer("B", false, IBleCommunicator.APP_AVAILABLE, false))));
        assertEquals("B", tracker.getSelectedPeerId());
        assertFalse(BlePeerTracker.canSendNow(tracker.getSelectedPeer()));
        assertNull(tracker.update(Collections.singletonList(peer("B", true, IBleCommunicator.APP_AVAILABLE, false))));
        assertFalse(BlePeerTracker.canSendNow(tracker.getSelectedPeer()));
        assertEquals(BlePeerTracker.Reason.APP_UNAVAILABLE, tracker.update(Collections.singletonList(
                peer("B", true, IBleCommunicator.APP_UNAVAILABLE, true))).reason);
    }

    @Test public void removingAnotherPeersAppDoesNotCloseTheSelectedConversation() {
        BlePeerTracker tracker = new BlePeerTracker();
        PeerInfo c = peer("C", true, IBleCommunicator.APP_AVAILABLE, true);
        tracker.update(Arrays.asList(peer("B", true, IBleCommunicator.APP_AVAILABLE, true), c));
        tracker.select("C");
        assertNull(tracker.update(Arrays.asList(peer("B", true, IBleCommunicator.APP_UNAVAILABLE, true), c)));
        assertEquals("C", tracker.getSelectedPeerId());
        assertTrue(BlePeerTracker.canSendNow(tracker.getSelectedPeer()));
    }

    @Test public void restoredUnknownStateIsNotMistakenForRemoval() {
        BlePeerTracker tracker = new BlePeerTracker();
        tracker.restoreSelection("B", "phone B");
        assertNull(tracker.update(Collections.singletonList(peer("B", false, IBleCommunicator.APP_UNKNOWN, false))));
        assertEquals("B", tracker.getSelectedPeerId());
        assertTrue(tracker.getAvailablePeers().isEmpty());
        assertEquals(BlePeerTracker.Reason.PEER_REMOVED, tracker.update(Collections.emptyList()).reason);
    }

    @Test public void unavailablePeersCannotBeSelectedAndReinstallingMakesThemSelectableAgain() {
        BlePeerTracker tracker = new BlePeerTracker();
        tracker.update(Collections.singletonList(peer("B", true, IBleCommunicator.APP_UNAVAILABLE, true)));
        assertFalse(tracker.select("B"));
        tracker.update(Collections.singletonList(peer("B", true, IBleCommunicator.APP_AVAILABLE, true)));
        assertTrue(tracker.select("B"));
        assertTrue(BlePeerTracker.canSendNow(tracker.getSelectedPeer()));
    }
}
