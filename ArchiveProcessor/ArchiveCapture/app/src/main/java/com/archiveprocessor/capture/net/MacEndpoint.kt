package com.archiveprocessor.capture.net

import org.json.JSONObject
import java.net.InetAddress

/**
 * Connection info for the Mac receiver.
 *
 * - **LAN/USB** (`mode = "lan"`): decoded from the pairing QR `{host, port, token, name}`; the phone talks
 *   HTTP to the selected private network address. `token` is the Bearer pairing code.
 * - **Cloud** (`mode = "cloud"`): the phone chose Cloud. `host`/`port` are unused; the relay token comes
 *   from [relayToken]. The Mac now emits ONE combined LAN QR that ALSO carries the relay token in an
 *   OPTIONAL `relay` key (see below), so cloud is reached from that same scan — a legacy `{mode:"cloud",…}`
 *   QR is still accepted for back-compat. The relay token is the same value the Mac writes as the Drive
 *   folder's `appProperties.relayToken` and into `_epoch.json`, which `DriveRelayTransport` uses to
 *   self-discover the shared folder. `account` is an optional Google-account email hint for sign-in.
 *
 * `relay` is the OPTIONAL combined-QR field: present on a current Mac's QR when it's signed into Drive,
 * absent on an older / LAN-only QR (→ null, LAN pairing unaffected).
 */
data class MacEndpoint(
    val host: String,
    val port: Int,
    val token: String,
    val name: String,
    val mode: String = "lan",
    val account: String? = null,
    val relay: String? = null
) {
    val isAoa: Boolean get() = mode == "aoa"
    val isCloud: Boolean get() = mode == "cloud"
    /** False for a QR from a Mac with no network address (S-037): usable over Wired or Cloud, not Wi-Fi. */
    val hasHost: Boolean get() = host.isNotBlank()

    /** The Drive-relay token to use for the Cloud transport: the explicit combined-QR `relay` field, else
     *  the token itself when this endpoint was already built as a cloud endpoint. Null for a plain LAN QR
     *  with no `relay` field (→ Cloud isn't available from that scan; sign the Mac into Drive first). */
    val relayToken: String? get() = relay ?: token.takeIf { isCloud }

    companion object {
        /** Numeric addresses only. Build the socket address from bytes without consulting DNS. */
        internal fun localAddress(host: String): InetAddress? {
            val octets = host.split('.')
            if (octets.size != 4) return null
            val bytes = octets.map { octet ->
                val value = octet.toIntOrNull() ?: return null
                if (value !in 0..255 || octet != value.toString()) return null
                value
            }
            val (first, second) = bytes
            if (first !in listOf(10, 127) && !(first == 172 && second in 16..31) &&
                !(first == 192 && second == 168) && !(first == 169 && second == 254)) return null
            return InetAddress.getByAddress(bytes.map(Int::toByte).toByteArray())
        }

        fun fromQrPayload(payload: String, useHost: Boolean = true): MacEndpoint? {
            return try {
                val o = JSONObject(payload)
                val token = o.optString("token", "")
                if (token.isBlank()) return null
                val name = o.optString("name", "Mac")
                val relay = o.optString("relay", "").ifBlank { null }   // OPTIONAL; tolerate absence
                when (o.optString("mode", "lan")) {
                    "cloud" -> MacEndpoint("", 0, token, name, "cloud", o.optString("account", "").ifBlank { null }, relay)
                    "lan" -> {
                    // S-037: a Mac with no network address still shows its QR, with `host` empty. That QR is
                    // valid for Wired (which swaps in 127.0.0.1) and Cloud; Wi-Fi refuses it (`hasHost`).
                        val host = if (useHost) o.optString("host", "").trim() else ""
                        val port = o.optString("port").toIntOrNull() ?: return null
                        if (port !in 1..65535 || (host.isNotEmpty() && localAddress(host) == null)) return null
                        MacEndpoint(host, port, token, name, "lan", null, relay)
                    }
                    else -> null
                }
            } catch (e: Exception) {
                null
            }
        }
    }
}
