package com.archiveprocessor.capture.data

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.archiveprocessor.capture.net.MacEndpoint
import com.archiveprocessor.capture.net.PhoneQueueStatus
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.UnrecoverableKeyException
import java.util.Base64
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Lightweight persistence: the paired Mac endpoint + recently used years (for quick date chips). */
class Prefs internal constructor(
    context: Context,
    private val pairingKey: (create: Boolean, replace: Boolean) -> SecretKey?,
) {
    constructor(context: Context) : this(context, ::devicePairingKey)

    private val sp = context.getSharedPreferences("archivecapture", Context.MODE_PRIVATE)

    private companion object {
        val statusWriteLock = Any()
        val keyLock = Any()
        const val pairingKeyAlias = "archivecapture.pairing.v1"
        const val sealedTokenKey = "sealedToken"
        const val ivLength = 12

        fun devicePairingKey(create: Boolean, replace: Boolean): SecretKey? {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (replace) store.deleteEntry(pairingKeyAlias)
            val existing = store.getKey(pairingKeyAlias, null) as? SecretKey
            if (existing != null || !create) return existing
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
                init(KeyGenParameterSpec.Builder(pairingKeyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build())
            }.generateKey()
        }
    }

    // Called by the off-main status writer. A report can create a durable hold on the Mac, so
    // the phone must be able to identify itself and advance its revision after a process death.
    fun nextPhoneStatus(pending: Int): PhoneQueueStatus? = synchronized(statusWriteLock) {
        val sender = sp.getString("statusSender", null) ?: UUID.randomUUID().toString()
        val revision = maxOf(System.currentTimeMillis(), sp.getLong("statusRevision", 0) + 1)
        val saved = sp.edit().putString("statusSender", sender).putLong("statusRevision", revision).commit()
        if (saved) PhoneQueueStatus(sender, revision, pending) else null
    }

    private fun sealToken(token: String, replaceKey: Boolean): String? {
        val key = pairingKey(true, replaceKey) ?: return null
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        check(cipher.iv.size == ivLength)
        return Base64.getEncoder().encodeToString(cipher.iv + cipher.doFinal(token.toByteArray(Charsets.UTF_8)))
    }

    fun saveEndpoint(e: MacEndpoint): Boolean = synchronized(keyLock) {
        val first = runCatching { sealToken(e.token, replaceKey = false) }
        val sealed = when (first.exceptionOrNull()) {
            // An invalid saved key must not require clearing app data, which contains the queued JPEGs.
            is InvalidKeyException, is UnrecoverableKeyException -> runCatching {
                sealToken(e.token, replaceKey = true)
            }.getOrNull()
            else -> first.getOrNull()
        } ?: return@synchronized false
        sp.edit().putString("host", e.host).putInt("port", e.port)
            .remove("token").putString(sealedTokenKey, sealed).putString("name", e.name)
            .putString("mode", e.mode).putString("account", e.account).apply()
        true
    }

    fun loadEndpoint(): MacEndpoint? {
        // Require a fresh pairing for old plaintext records. This leaves the separate photo queue intact.
        if (sp.contains("token")) sp.edit().remove("token").apply()
        val sealed = sp.getString(sealedTokenKey, null) ?: return null
        val token = runCatching {
            val key = synchronized(keyLock) { pairingKey(false, false) } ?: return null
            val bytes = Base64.getDecoder().decode(sealed)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, ivLength))
            cipher.doFinal(bytes, ivLength, bytes.size - ivLength).toString(Charsets.UTF_8)
        }.getOrNull()?.takeIf { it.isNotBlank() } ?: return null
        val name = sp.getString("name", "Mac") ?: "Mac"
        val mode = sp.getString("mode", "lan") ?: "lan"
        if (mode == "aoa") return MacEndpoint("", 0, token, name, "aoa")
        if (mode == "cloud") return MacEndpoint("", 0, token, name, "cloud", sp.getString("account", null))
        val host = sp.getString("host", null) ?: return null
        val port = sp.getInt("port", 0)
        if (mode != "lan" || port !in 1..65535 || MacEndpoint.localAddress(host) == null) return null
        return MacEndpoint(host, port, token, name, "lan")
    }

    fun clearEndpoint() {
        sp.edit().remove("host").remove("port").remove("token").remove(sealedTokenKey).remove("name")
            .remove("mode").remove("account").apply()
    }

    /** Recent years, most-recent first (max 5). Months are intentionally NOT tracked (no recency bias). */
    fun recentYears(): List<Int> =
        (sp.getString("recentYears", "") ?: "").split(",").mapNotNull { it.toIntOrNull() }

    fun noteYear(year: Int) {
        val list = (listOf(year) + recentYears()).distinct().take(5)
        sp.edit().putString("recentYears", list.joinToString(",")).apply()
    }
}
