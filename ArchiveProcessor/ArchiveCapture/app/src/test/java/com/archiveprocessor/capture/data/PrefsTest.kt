package com.archiveprocessor.capture.data

import android.content.Context
import com.archiveprocessor.capture.net.MacEndpoint
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.security.UnrecoverableKeyException
import javax.crypto.KeyGenerator

// Robolectric has no AndroidKeyStore provider. Use real AES-GCM with a test-process key.
private val testKey = KeyGenerator.getInstance("AES").generateKey()
internal fun testPrefs(context: Context) = Prefs(context) { _, _ -> testKey }

@RunWith(RobolectricTestRunner::class)
class PrefsTest {
    private val app = RuntimeEnvironment.getApplication()
    private val preferences = app.getSharedPreferences("archivecapture", Context.MODE_PRIVATE)
    private val endpoint = MacEndpoint("192.168.0.8", 48627, "scratch-pairing", "Mac")

    @Test fun pairingIsSealedAndCanBeRestoredWithoutPlaintext() {
        assertTrue(testPrefs(app).saveEndpoint(endpoint))
        val first = preferences.getString("sealedToken", null)
        assertFalse(preferences.all.values.contains(endpoint.token))
        assertEquals(endpoint, testPrefs(app).loadEndpoint())
        assertTrue(testPrefs(app).saveEndpoint(endpoint))
        assertNotEquals(first, preferences.getString("sealedToken", null))
        assertNull(Prefs(app) { _, _ -> null }.loadEndpoint())
        testPrefs(app).clearEndpoint()
        assertNull(testPrefs(app).loadEndpoint())
    }

    @Test fun legacyPlaintextPairingRequiresConfirmationAgain() {
        preferences.edit().putString("token", endpoint.token).putString("host", endpoint.host)
            .putInt("port", endpoint.port).apply()
        assertNull(testPrefs(app).loadEndpoint())
        assertFalse(preferences.contains("token"))
    }

    @Test fun freshPairingCanReplaceAnUnrecoverableKeystoreKey() {
        var replaced = false
        val prefs = Prefs(app) { _, replace ->
            if (replace) replaced = true
            if (!replaced) throw UnrecoverableKeyException()
            testKey
        }
        assertTrue(prefs.saveEndpoint(endpoint))
        assertTrue(replaced)
        assertEquals(endpoint, prefs.loadEndpoint())
    }
}
