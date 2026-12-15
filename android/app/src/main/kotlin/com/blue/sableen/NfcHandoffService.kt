package com.blue.sableen

import android.content.ComponentName
import android.content.Context
import android.nfc.NfcAdapter
import android.nfc.NfcManager
import android.nfc.cardemulation.CardEmulation
import android.nfc.cardemulation.HostApduService
import android.os.Bundle

class NfcHandoffService : HostApduService() {
    private var selectedToken: Any? = null

    override fun onCreate() {
        super.onCreate()
        // Android can retain the registered AID if the previous process died during a share.
        if (activeShare == null) {
            getSystemService(NfcManager::class.java)?.defaultAdapter?.let {
                removeAid(this, it)
            }
        }
    }

    override fun processCommandApdu(commandApdu: ByteArray, extras: Bundle?): ByteArray {
        val share = activeShare
        return when {
            share == null -> {
                selectedToken = null
                NfcHandoffProtocol.unavailable
            }
            NfcHandoffProtocol.isSelect(commandApdu) -> {
                selectedToken = share.token
                NfcHandoffProtocol.success
            }
            commandApdu.contentEquals(NfcHandoffProtocol.read) -> {
                if (selectedToken === share.token) share.payload + NfcHandoffProtocol.success
                else NfcHandoffProtocol.unavailable
            }
            else -> {
                selectedToken = null
                NfcHandoffProtocol.unsupported
            }
        }
    }

    override fun onDeactivated(reason: Int) {
        selectedToken = null
    }

    private class Share(val payload: ByteArray) {
        val token = Any()
    }

    companion object {
        // MethodChannel calls and HCE callbacks both run on the main thread in the same process.
        private var activeShare: Share? = null

        internal fun startSharing(context: Context, adapter: NfcAdapter, payload: ByteArray): Boolean {
            val registered = try {
                CardEmulation.getInstance(adapter).registerAidsForService(
                    ComponentName(context, NfcHandoffService::class.java),
                    CardEmulation.CATEGORY_OTHER,
                    listOf(NfcHandoffProtocol.AID),
                )
            } catch (_: UnsupportedOperationException) {
                false
            } catch (_: SecurityException) {
                false
            }
            if (registered) activeShare = Share(payload)
            return registered
        }

        internal fun stopSharing(context: Context, adapter: NfcAdapter, payload: ByteArray) {
            if (activeShare?.payload !== payload) return
            activeShare = null
            removeAid(context, adapter)
        }

        private fun removeAid(context: Context, adapter: NfcAdapter) {
            try {
                CardEmulation.getInstance(adapter).removeAidsForService(
                    ComponentName(context, NfcHandoffService::class.java),
                    CardEmulation.CATEGORY_OTHER,
                )
            } catch (_: UnsupportedOperationException) {
            } catch (_: SecurityException) {
            }
        }
    }
}
