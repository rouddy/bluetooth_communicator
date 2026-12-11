package com.rouddy.bluetooth_communicator.bluetooth_communicator.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ClipboardMessageTest {
    @Test
    fun `a push carries UTF-8 text after its opcode`() {
        val text = "복사한 텍스트"
        val payload = ClipboardMessage.push(text.toByteArray())
        assertArrayEquals(byteArrayOf(1) + text.toByteArray(), payload)
        assertEquals(text, ClipboardMessage.decodeText(payload))
    }

    @Test
    fun `the longest supported text fits in one message`() {
        val text = "가".repeat(20_000)
        val payload = ClipboardMessage.push(text.toByteArray())
        assertEquals(text, ClipboardMessage.decodeText(payload))
        val envelope = Envelope.encode(Envelope.Data(1, Envelope.FLAG_ACK_REQ, ClipboardMessage.PATH, 0, payload))
        assertTrue(envelope.size + ProtocolEngine.SEALED_OVERHEAD <= MAX_MESSAGE_SIZE)
        assertNull(ClipboardMessage.decodeText(ClipboardMessage.push((text + "a").toByteArray())))
    }

    @Test
    fun `empty text invalid UTF-8 and old requests are rejected`() {
        assertNull(ClipboardMessage.decodeText(byteArrayOf(1)))
        assertNull(ClipboardMessage.decodeText(byteArrayOf(1, -1)))
        assertNull(ClipboardMessage.decodeText(byteArrayOf(0)))
    }
}
