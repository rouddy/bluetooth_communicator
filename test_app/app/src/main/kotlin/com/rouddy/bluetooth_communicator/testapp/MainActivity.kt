package com.rouddy.bluetooth_communicator.testapp

import android.app.Activity
import android.app.AlertDialog
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Bundle
import android.os.Build
import android.os.IBinder
import android.os.RemoteException
import android.util.Log
import android.view.WindowInsets
import android.view.View
import android.window.OnBackInvokedDispatcher
import android.view.inputmethod.EditorInfo
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.ScrollView
import android.widget.ListView
import android.widget.TextView
import com.rouddy.bluetooth_communicator.api.BleApi
import com.rouddy.bluetooth_communicator.api.BleCompatibility
import com.rouddy.bluetooth_communicator.api.BlePeerTracker
import com.rouddy.bluetooth_communicator.api.IBleCommunicator
import com.rouddy.bluetooth_communicator.api.IBleListener
import com.rouddy.bluetooth_communicator.api.IBleSendCallback
import com.rouddy.bluetooth_communicator.api.PeerInfo
import java.util.UUID

/**
 * Sends and receives text through the communicator's AIDL service, to the same app
 * on a paired phone.
 *
 * For scripted tests: `adb shell am start -n <this app>/.MainActivity --es text hi`
 * sends "hi" to the first connected peer once the service is bound (logged under
 * [TAG]).
 */
class MainActivity : Activity() {
    private var service: IBleCommunicator? = null
    private var peers: List<PeerInfo> = emptyList()
    private val peerTracker = BlePeerTracker()
    private var supportsPeerStates = false
    private var pendingPeerId: String? = null
    private var pendingNotice: BlePeerTracker.Notice? = null
    private var noticeDialog: AlertDialog? = null
    private var resumed = false
    private var pendingText: String? = null
    private var bound = false
    private var compatibility = BleCompatibility.COMPATIBLE

    private lateinit var status: TextView
    private lateinit var peerList: ListView
    private lateinit var deviceList: View
    private lateinit var conversation: View
    private lateinit var conversationTitle: TextView
    private lateinit var sendButton: Button
    private lateinit var input: EditText
    private lateinit var log: TextView
    private lateinit var scroll: ScrollView

    private val path: String
        get() = "$packageName/chat"

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) {
            val communicator = IBleCommunicator.Stub.asInterface(binder)
            service = communicator
            try {
                supportsPeerStates = communicator.apiVersion >= 3
                communicator.registerListener(listener)
                showStatus("서비스 연결됨 (API v${communicator.apiVersion})")
            } catch (e: RemoteException) {
                showStatus("서비스 오류: ${e.message}")
            }
            refreshPeers()
            sendPendingText()
        }

        // The communicator's process died; Android binds again once it's back.
        override fun onServiceDisconnected(name: ComponentName) {
            service = null
            renderScreen()
            showStatus("서비스 연결 끊김 · 다시 연결하는 중…")
        }

        // The communicator was updated or reinstalled: this binding is over for good.
        override fun onBindingDied(name: ComponentName) {
            service = null
            supportsPeerStates = false
            renderScreen()
            bound = false
            unbindService(this)
            showStatus("서비스가 다시 시작됨 · 다시 연결하는 중…")
            status.postDelayed({ if (!isDestroyed) bind() }, REBIND_DELAY_MS)
        }
    }

    // Binder calls arrive on binder threads.
    private val listener = object : IBleListener.Stub() {
        override fun onMessage(peerId: String, path: String, data: ByteArray, msgId: Long, replyTo: Long) {
            val text = data.toString(Charsets.UTF_8)
            if (MessageLog.received(this@MainActivity, peerId, text, msgId, via = "listener")) {
                Log.i(TAG, "Received from $peerId #$msgId: $text")
            }
        }

        override fun onPeersChanged() {
            runOnUiThread { if (!isDestroyed) refreshPeers() }
        }
    }

    private val logChanged: () -> Unit = { runOnUiThread { renderLog() } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        status = findViewById(R.id.status)
        peerList = findViewById(R.id.peers)
        peerList.emptyView = findViewById(R.id.empty_peers)
        deviceList = findViewById(R.id.device_list)
        conversation = findViewById(R.id.conversation)
        conversationTitle = findViewById(R.id.conversation_title)
        sendButton = findViewById(R.id.send)
        input = findViewById(R.id.input)
        log = findViewById(R.id.log)
        scroll = findViewById(R.id.scroll)
        peerTracker.restoreSelection(savedInstanceState?.getString("selectedPeerId"), savedInstanceState?.getString("selectedName"))
        // Edge to edge (targetSdk 35+): keep the content clear of the bars and keyboard.
        findViewById<android.view.View>(R.id.root).setOnApplyWindowInsetsListener { view, insets ->
            val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
            view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            WindowInsets.CONSUMED
        }
        sendButton.setOnClickListener { sendInput() }
        findViewById<Button>(R.id.refresh).setOnClickListener { refreshPeers() }
        findViewById<Button>(R.id.back_to_peers).setOnClickListener { backToPeers() }
        peerList.setOnItemClickListener { _, _, position, _ ->
            peers.getOrNull(position)?.let { peer ->
                if (peerTracker.select(peer.peerId)) {
                    input.text.clear()
                    renderScreen()
                }
            }
        }
        if (Build.VERSION.SDK_INT >= 33) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT) {
                if (!backToPeers()) finish()
            }
        }
        input.setOnEditorActionListener { _, actionId, _ ->
            (actionId == EditorInfo.IME_ACTION_SEND).also { if (it) sendInput() }
        }
        MessageLog.addListener(logChanged)
        renderScreen()
        pendingText = intent.getStringExtra(EXTRA_TEXT)
        pendingPeerId = intent.getStringExtra(EXTRA_PEER_ID)
        bind()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        refreshPeers()
        showPendingNotice()
    }

    override fun onPause() {
        resumed = false
        super.onPause()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("selectedPeerId", peerTracker.selectedPeerId)
        outState.putString("selectedName", peerTracker.selectedName)
        super.onSaveInstanceState(outState)
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() {
        if (!backToPeers()) super.onBackPressed()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.getStringExtra(EXTRA_TEXT)?.let {
            pendingText = it
            pendingPeerId = intent.getStringExtra(EXTRA_PEER_ID)
            sendPendingText()
        }
    }

    override fun onDestroy() {
        MessageLog.removeListener(logChanged)
        noticeDialog?.dismiss()
        try {
            service?.unregisterListener(listener)
        } catch (e: RemoteException) {
            // The service is gone already.
        }
        if (bound) {
            unbindService(connection)
        }
        super.onDestroy()
    }

    // Checked before every bind: onBindingDied means the communicator was updated.
    // An incompatible one is still bound (this is a test app); a real app might stop
    // and ask for the update.
    private fun bind() {
        compatibility = BleApi.checkCommunicator(this)
        Log.i(TAG, "Communicator: $compatibility (our ble-api: v${BleApi.VERSION})")
        if (compatibility == BleCompatibility.NOT_INSTALLED) {
            showStatus("BLE Communicator 앱이 설치되어 있지 않습니다")
            return
        }
        val intent = Intent(IBleCommunicator.ACTION_BIND).setPackage(IBleCommunicator.SERVICE_PACKAGE)
        bound = bindService(intent, connection, Context.BIND_AUTO_CREATE)
        if (!bound) {
            showStatus("BLE Communicator 서비스에 연결하지 못했습니다")
        }
    }

    /** [text], with what to update under it while the communicator isn't compatible. */
    private fun showStatus(text: String) {
        val warning = when (compatibility) {
            BleCompatibility.COMPATIBLE, BleCompatibility.NOT_INSTALLED -> null
            BleCompatibility.COMMUNICATOR_UPDATE_REQUIRED -> "BLE Communicator를 업데이트해야 합니다"
            BleCompatibility.LIBRARY_UPDATE_REQUIRED -> "이 앱의 ble-api가 오래되었습니다 · 앱을 업데이트해야 합니다"
            BleCompatibility.AIDL_MISMATCH -> "AIDL이 BLE Communicator와 다릅니다 (같은 API 버전)"
        }
        status.text = if (warning == null) text else "$text\n⚠ $warning"
    }

    private fun refreshPeers() {
        val communicator = service ?: return
        if (!supportsPeerStates) {
            showStatus("기기별 앱 상태를 확인하려면 BLE Communicator API v3 이상으로 업데이트하세요")
            renderScreen()
            return
        }
        val snapshot = try {
            communicator.peerStates
        } catch (e: RemoteException) {
            showStatus("기기 목록을 확인하지 못했습니다: ${e.message}")
            service = null
            renderScreen()
            return
        }
        peerTracker.update(snapshot)?.let { pendingNotice = it }
        peers = peerTracker.availablePeers
        snapshot.forEach { MessageLog.rememberName(this, it.peerId, it.name) }
        peerList.adapter = ArrayAdapter(
            this,
            android.R.layout.simple_list_item_1,
            peers.map { "${it.name} · ${connectionLabel(it)}" }
        )
        if (peers.isEmpty() && snapshot.any { it.appState == IBleCommunicator.APP_UNKNOWN || (it.connected && !it.appStateCurrent) }) {
            showStatus("서비스 연결됨 · 상대 앱을 확인하는 중…")
        } else if (peers.isEmpty()) {
            showStatus("이 앱이 설치된 페어링 기기가 없습니다")
        } else {
            showStatus("서비스 연결됨 · 기기 ${peers.size}대")
        }
        Log.i(TAG, "Peers: ${peers.map { "${it.name}(${it.peerId}, connected=${it.connected})" }}")
        renderScreen()
        showPendingNotice()
        sendPendingText()
    }

    private fun connectionLabel(peer: PeerInfo?): String = when {
        service == null -> "서비스 재연결 중…"
        peer == null || peer.appState == IBleCommunicator.APP_UNKNOWN -> "상대 앱 확인 중…"
        !peer.connected -> "연결 끊김 · 재연결 대기 중"
        !peer.appStateCurrent -> "상대 앱 확인 중…"
        else -> "연결됨"
    }

    private fun renderScreen() {
        if (pendingNotice != null || noticeDialog != null) {
            sendButton.isEnabled = false
            input.isEnabled = false
            return
        }
        val chatting = peerTracker.selectedPeerId != null
        deviceList.visibility = if (chatting) View.GONE else View.VISIBLE
        conversation.visibility = if (chatting) View.VISIBLE else View.GONE
        val peer = peerTracker.selectedPeer
        conversationTitle.text = "${peerTracker.selectedName ?: "기기"} · ${connectionLabel(peer)}"
        val ready = service != null && supportsPeerStates && BlePeerTracker.canSendNow(peer)
        sendButton.isEnabled = ready
        input.isEnabled = ready
        renderLog()
    }

    private fun backToPeers(): Boolean {
        if (peerTracker.selectedPeerId == null) return false
        peerTracker.clearSelection()
        input.text.clear()
        renderScreen()
        return true
    }

    private fun showPendingNotice() {
        if (!resumed || isFinishing || isDestroyed || noticeDialog != null) return
        val notice = pendingNotice ?: return
        pendingNotice = null
        val message = when (notice.reason) {
            BlePeerTracker.Reason.APP_UNAVAILABLE -> "${notice.name}의 상대 앱이 삭제되었거나 수신할 수 없습니다. 기기 목록으로 이동합니다."
            BlePeerTracker.Reason.PEER_REMOVED -> "${notice.name}의 페어링 또는 연결 기록이 해제되었습니다. 기기 목록으로 이동합니다."
        }
        Log.i(TAG, "Peer unavailable: ${notice.peerId}, ${notice.reason}")
        noticeDialog = AlertDialog.Builder(this)
            .setTitle("통신할 수 없는 기기")
            .setMessage(message)
            .setPositiveButton("확인") { _, _ -> renderScreen() }
            .setOnDismissListener {
                noticeDialog = null
                renderScreen()
                showPendingNotice()
            }
            .show()
    }

    private fun sendInput() {
        val text = input.text.toString().trim()
        if (text.isEmpty()) {
            return
        }
        val peer = peerTracker.selectedPeer ?: return
        if (send(peer, text)) {
            input.text.clear()
        }
    }

    private fun sendPendingText() {
        val text = pendingText ?: return
        val peer = peers.firstOrNull { (pendingPeerId == null || it.peerId == pendingPeerId) && BlePeerTracker.canSendNow(it) } ?: return
        if (peerTracker.select(peer.peerId)) {
            renderScreen()
            if (send(peer, text)) pendingText = null
        }
    }

    private fun send(peer: PeerInfo, text: String): Boolean {
        val communicator = service
        if (communicator == null || !supportsPeerStates || !BlePeerTracker.canSendNow(peer)) {
            Log.w(TAG, "Not bound to the communicator; not sending")
            return false
        }
        val localId = UUID.randomUUID().toString()
        MessageLog.sent(this, localId, peer.peerId, peer.name, text)
        val callback = object : IBleSendCallback.Stub() {
            override fun onResult(requestId: Long, status: Int) {
                Log.i(TAG, "Request $requestId to ${peer.peerId}: ${statusName(status)} ($status)")
                MessageLog.result(this@MainActivity, localId, statusName(status))
            }
        }
        return try {
            val requestId = communicator.send(peer.peerId, path, text.toByteArray(Charsets.UTF_8), 0, 0, callback)
            Log.i(TAG, "Sending request $requestId to ${peer.name}: $text")
            true
        } catch (e: RemoteException) {
            MessageLog.result(this, localId, "오류: ${e.message}")
            false
        }
    }

    private fun renderLog() {
        log.text = peerTracker.selectedPeerId?.let { MessageLog.lines(this, it).joinToString("\n") }.orEmpty()
        scroll.post { scroll.fullScroll(ScrollView.FOCUS_DOWN) }
    }

    companion object {
        const val TAG = "TestApp"
        const val EXTRA_TEXT = "text"
        const val EXTRA_PEER_ID = "peerId"
        private const val REBIND_DELAY_MS = 1_000L

        fun statusName(status: Int) = when (status) {
            IBleCommunicator.STATUS_OK -> "전달됨"
            IBleCommunicator.STATUS_NO_RECEIVER -> "받을 앱 없음"
            IBleCommunicator.STATUS_UNSUPPORTED -> "지원하지 않음"
            IBleCommunicator.STATUS_TOO_LARGE -> "너무 김"
            IBleCommunicator.STATUS_BUSY -> "대기열이 가득 참"
            IBleCommunicator.STATUS_DENIED -> "거부됨"
            IBleCommunicator.STATUS_MALFORMED -> "형식 오류"
            IBleCommunicator.STATUS_EXPIRED_NOT_SENT -> "보내지 못함(시간 초과)"
            IBleCommunicator.STATUS_EXPIRED_UNCONFIRMED -> "확인 못 함(시간 초과)"
            else -> "오류 $status"
        }
    }
}
