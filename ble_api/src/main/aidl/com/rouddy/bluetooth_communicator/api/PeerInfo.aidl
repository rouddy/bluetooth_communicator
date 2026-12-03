package com.rouddy.bluetooth_communicator.api;

parcelable PeerInfo {
    /** The peer install's id (a UUID); stable until its app is reinstalled. */
    String peerId;
    String name;
    boolean connected;
    /** API v3: IBleCommunicator.APP_UNKNOWN / APP_AVAILABLE / APP_UNAVAILABLE. */
    int appState;
    /** API v3: confirmed by CAPS on the current connection, rather than cached. */
    boolean appStateCurrent;
}
