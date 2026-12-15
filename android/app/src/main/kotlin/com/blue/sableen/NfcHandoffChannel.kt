package com.blue.sableen

import android.app.Activity
import android.content.pm.PackageManager
import android.nfc.NfcAdapter
import android.nfc.NfcManager
import android.nfc.Tag
import android.nfc.tech.IsoDep
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean

internal class NfcHandoffChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val isForeground: () -> Boolean,
) {
    private val channel = MethodChannel(messenger, "sableen/handoff_nfc")
    private val main = Handler(Looper.getMainLooper())
    private val supportsHce = activity.packageManager
        .hasSystemFeature(PackageManager.FEATURE_NFC_HOST_CARD_EMULATION)
    private var sending: SendSession? = null

    @Volatile
    private var receiving: ReceiveSession? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "capabilities" -> {
                    val enabled = enabledAdapter() != null
                    result.success(mapOf("send" to (enabled && supportsHce), "receive" to enabled))
                }
                "startSending" -> result.success(startSending(call.arguments as? String))
                "stopSending" -> {
                    stopSending()
                    result.success(null)
                }
                "receive" -> startReceiving(result)
                "stopReceiving" -> {
                    stopReceiving()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun stop() {
        stopSending()
        stopReceiving()
    }

    fun close() {
        stop()
        channel.setMethodCallHandler(null)
    }

    private fun enabledAdapter(): NfcAdapter? {
        if (!activity.packageManager.hasSystemFeature(PackageManager.FEATURE_NFC)) return null
        return activity.getSystemService(NfcManager::class.java)?.defaultAdapter
            ?.takeIf { it.isEnabled }
    }

    private fun startSending(uri: String?): Boolean {
        if (!supportsHce || !isForeground()) return false
        val adapter = enabledAdapter() ?: return false
        val payload = uri?.let(NfcHandoffProtocol::encode) ?: return false
        if (!NfcHandoffService.startSharing(activity, adapter, payload)) return false
        sending = SendSession(adapter, payload)
        stopReceiving()
        return true
    }

    private fun stopSending() {
        val session = sending ?: return
        sending = null
        NfcHandoffService.stopSharing(activity, session.adapter, session.payload)
    }

    private fun startReceiving(result: MethodChannel.Result) {
        val adapter = enabledAdapter()
        if (adapter == null || !isForeground()) {
            result.success(null)
            return
        }

        stopReceiving()
        stopSending()
        val session = ReceiveSession(adapter, result)
        receiving = session
        try {
            adapter.enableReaderMode(activity, session, READER_FLAGS, null)
        } catch (_: UnsupportedOperationException) {
            finishReceiving(session, null)
            return
        } catch (_: IllegalStateException) {
            finishReceiving(session, null)
            return
        } catch (_: SecurityException) {
            finishReceiving(session, null)
            return
        }
        main.postDelayed(session.timeout, RECEIVE_TIMEOUT_MS)
    }

    private fun stopReceiving() {
        receiving?.let { finishReceiving(it, null) }
    }

    private fun finishReceiving(session: ReceiveSession, uri: String?) {
        if (receiving !== session) return
        receiving = null
        main.removeCallbacks(session.timeout)
        try {
            session.adapter.disableReaderMode(activity)
        } catch (_: UnsupportedOperationException) {
        } catch (_: IllegalStateException) {
        } catch (_: SecurityException) {
        }
        session.result.success(uri?.takeIf { isForeground() })
    }

    private class SendSession(val adapter: NfcAdapter, val payload: ByteArray)

    private inner class ReceiveSession(
        val adapter: NfcAdapter,
        val result: MethodChannel.Result,
    ) : NfcAdapter.ReaderCallback {
        val timeout = Runnable { finishReceiving(this, null) }
        private val reading = AtomicBoolean(false)

        override fun onTagDiscovered(tag: Tag) {
            if (receiving !== this || !reading.compareAndSet(false, true)) return
            val uri = readTag(tag)
            if (uri == null) {
                reading.set(false)
                return
            }
            main.post { finishReceiving(this, uri) }
        }

        private fun readTag(tag: Tag): String? {
            val isoDep = IsoDep.get(tag) ?: return null
            return try {
                isoDep.use { connection ->
                    if (receiving !== this) return null
                    connection.connect()
                    connection.timeout = APDU_TIMEOUT_MS
                    if (receiving !== this) return null
                    val selected = connection.transceive(NfcHandoffProtocol.select)
                    if (!selected.contentEquals(NfcHandoffProtocol.success) || receiving !== this) return null
                    NfcHandoffProtocol.decode(connection.transceive(NfcHandoffProtocol.read))
                }
            } catch (_: IOException) {
                null
            } catch (_: SecurityException) {
                null
            }
        }
    }

    private companion object {
        const val APDU_TIMEOUT_MS = 1000
        const val RECEIVE_TIMEOUT_MS = 20_000L
        const val READER_FLAGS = NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
            NfcAdapter.FLAG_READER_SKIP_NDEF_CHECK or NfcAdapter.FLAG_READER_NO_PLATFORM_SOUNDS
    }
}
