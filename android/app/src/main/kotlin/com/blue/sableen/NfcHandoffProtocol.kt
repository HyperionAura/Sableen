package com.blue.sableen

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException

internal object NfcHandoffProtocol {
    const val AID = "F05341424C45454E01"
    private const val URI_PREFIX = "sableen://handoff/v1?"
    private const val MAX_URI_BYTES = 240

    private val aidBytes = AID.hexToByteArray()
    val select = byteArrayOf(0x00, 0xA4.toByte(), 0x04, 0x00, aidBytes.size.toByte()) + aidBytes
    private val selectWithLe = select + 0x00.toByte()
    val read = byteArrayOf(0x80.toByte(), 0xCA.toByte(), 0x00, 0x00, 0x00)
    val success = byteArrayOf(0x90.toByte(), 0x00)
    val unavailable = byteArrayOf(0x6A, 0x82.toByte())
    val unsupported = byteArrayOf(0x6D, 0x00)

    fun isSelect(command: ByteArray): Boolean =
        command.contentEquals(select) || command.contentEquals(selectWithLe)

    fun encode(uri: String): ByteArray? {
        if (uri.length > MAX_URI_BYTES || !uri.startsWith(URI_PREFIX)) return null
        val bytes = uri.toByteArray(Charsets.UTF_8)
        return bytes.takeIf { it.size <= MAX_URI_BYTES && it.toString(Charsets.UTF_8) == uri }
    }

    fun decode(response: ByteArray): String? {
        val payloadSize = response.size - success.size
        if (payloadSize !in URI_PREFIX.length..MAX_URI_BYTES ||
            response[payloadSize] != success[0] || response[payloadSize + 1] != success[1]
        ) return null

        val uri = try {
            Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(response, 0, payloadSize)).toString()
        } catch (_: CharacterCodingException) {
            return null
        }
        return uri.takeIf { it.startsWith(URI_PREFIX) }
    }
}
