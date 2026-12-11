package com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol

/** A clipboard push is a DATA with ACK_REQ, followed by an ACK from the receiver. */
object ClipboardMessage {
    const val PATH = "/clipboard"
    const val OP_PUSH_TEXT: Byte = 1
    const val MAX_TEXT_BYTES = 60_000

    fun push(bytes: ByteArray): ByteArray = byteArrayOf(OP_PUSH_TEXT) + bytes

    fun decodeText(payload: ByteArray): String? {
        if (payload.size !in 2..(MAX_TEXT_BYTES + 1) || payload[0] != OP_PUSH_TEXT) {
            return null
        }
        return runCatching {
            Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(payload, 1, payload.size - 1)).toString()
        }.getOrNull()
    }
}
