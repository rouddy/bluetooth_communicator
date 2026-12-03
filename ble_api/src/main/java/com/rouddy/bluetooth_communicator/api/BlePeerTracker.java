package com.rouddy.bluetooth_communicator.api;

import java.util.ArrayList;
import java.util.List;
import java.util.Objects;

/**
 * A client app's peer list and selected conversation. Feed getPeerStates() into
 * update() after every onPeersChanged(), on the UI thread. Losing a Bluetooth
 * connection or waiting for fresh CAPS keeps the selection; confirmed app absence
 * or unpairing clears it and returns a Notice for the app to present.
 */
public final class BlePeerTracker {
    public enum Reason { APP_UNAVAILABLE, PEER_REMOVED }

    public static final class Notice {
        public final String peerId;
        public final String name;
        public final Reason reason;

        private Notice(String peerId, String name, Reason reason) {
            this.peerId = peerId;
            this.name = name;
            this.reason = reason;
        }
    }

    private List<PeerInfo> peers = new ArrayList<>();
    private String selectedId;
    private String selectedName;

    /** Supply only a successfully obtained complete snapshot, never an empty list on an RPC error. */
    public Notice update(List<PeerInfo> snapshot) {
        peers = new ArrayList<>(snapshot);
        if (selectedId == null) return null;
        PeerInfo selected = getSelectedPeer();
        Reason reason = selected == null ? Reason.PEER_REMOVED
                : selected.appState == IBleCommunicator.APP_UNAVAILABLE ? Reason.APP_UNAVAILABLE : null;
        if (reason != null) {
            Notice notice = new Notice(selectedId, selectedName, reason);
            clearSelection();
            return notice;
        }
        selectedName = displayName(selected.peerId, selected.name);
        return null;
    }

    /** Known available peers, including disconnected ones whose last app state is remembered. */
    public List<PeerInfo> getAvailablePeers() {
        List<PeerInfo> available = new ArrayList<>();
        for (PeerInfo peer : peers) {
            if (peer.appState == IBleCommunicator.APP_AVAILABLE) available.add(peer);
        }
        return available;
    }

    public boolean select(String peerId) {
        for (PeerInfo peer : getAvailablePeers()) {
            if (Objects.equals(peer.peerId, peerId)) {
                selectedId = peer.peerId;
                selectedName = displayName(peer.peerId, peer.name);
                return true;
            }
        }
        return false;
    }

    /** Restore a saved screen; the next complete snapshot verifies whether it can remain open. */
    public void restoreSelection(String peerId, String name) {
        selectedId = peerId;
        selectedName = displayName(peerId, name);
    }

    public void clearSelection() {
        selectedId = null;
        selectedName = null;
    }

    public String getSelectedPeerId() { return selectedId; }

    public String getSelectedName() { return selectedName; }

    private static String displayName(String peerId, String name) {
        return name == null || name.isEmpty() ? peerId : name;
    }

    public PeerInfo getSelectedPeer() {
        for (PeerInfo peer : peers) {
            if (Objects.equals(peer.peerId, selectedId)) return peer;
        }
        return null;
    }

    /** A fresh session must confirm the remote app before a UI starts a new operation. */
    public static boolean canSendNow(PeerInfo peer) {
        return peer != null && peer.connected && peer.appStateCurrent
                && peer.appState == IBleCommunicator.APP_AVAILABLE;
    }
}
