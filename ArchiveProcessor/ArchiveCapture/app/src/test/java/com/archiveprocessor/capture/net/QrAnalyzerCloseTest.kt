package com.archiveprocessor.capture.net

import android.graphics.Point
import android.graphics.Rect
import android.media.TestYuvImage
import android.os.Looper
import androidx.camera.core.ImageInfo
import androidx.camera.core.ImageProxy
import com.google.android.gms.tasks.TaskCompletionSource
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.barcode.common.internal.BarcodeSource
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.lang.reflect.Proxy
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
class QrAnalyzerCloseTest {

    @Test
    fun inFlightDecodeCompletingAfterCloseDoesNotInvokeOnQr() {
        val decoded = mutableListOf<String>()
        val pending = TaskCompletionSource<List<Barcode>>()
        var scannerClosed = false
        val analyzer = QrAnalyzer(
            decode = { _, _ -> pending.task },
            closeScanner = { scannerClosed = true },
            onQr = { decoded += it },
        )

        var proxyClosed = false
        analyzer.analyze(fakeImageProxy(onClose = { proxyClosed = true }))
        analyzer.close()
        assertTrue("close() should close underlying scanner", scannerClosed)

        pending.setResult(listOf(fakeBarcode("{\"host\":\"192.168.1.5\",\"port\":48627,\"token\":\"TK\"}")))
        shadowOf(Looper.getMainLooper()).idle()

        assertTrue("imageProxy should still be closed when in-flight task finishes", proxyClosed)
        assertEquals("in-flight ML Kit decode must not invoke onQr after close()", emptyList<String>(), decoded)
    }

    @Test
    fun rearmAfterCloseCannotReenableDecodeOrCallback() {
        val decoded = mutableListOf<String>()
        val processCalls = AtomicInteger()
        val pending = TaskCompletionSource<List<Barcode>>()
        val analyzer = QrAnalyzer(
            decode = { _, _ ->
                processCalls.incrementAndGet()
                pending.task
            },
            closeScanner = {},
            onQr = { decoded += it },
        )

        analyzer.analyze(fakeImageProxy {})
        analyzer.close()
        analyzer.rearm()

        var secondProxyClosed = false
        analyzer.analyze(fakeImageProxy(onClose = { secondProxyClosed = true }))
        assertTrue("post-close frame must still close its ImageProxy", secondProxyClosed)
        assertEquals("post-close frame must not call scanner.process", 1, processCalls.get())

        pending.setResult(listOf(fakeBarcode("late-payload")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(emptyList<String>(), decoded)
    }

    @Test
    fun openAnalyzerDeliversFirstDecodeAndAcceptsRetryAfterRearm() {
        val decoded = mutableListOf<String>()
        val tasks = ArrayDeque(listOf(TaskCompletionSource<List<Barcode>>(), TaskCompletionSource<List<Barcode>>()))
        val analyzer = QrAnalyzer(
            decode = { _, _ -> tasks.removeFirst().task },
            closeScanner = {},
            onQr = { decoded += it },
        )

        val first = tasks[0]
        val second = tasks[1]
        analyzer.analyze(fakeImageProxy {})
        first.setResult(listOf(fakeBarcode("first-qr")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("first-qr"), decoded)

        // While latched (done == true), a new frame is dropped without invoking the scanner.
        var skippedClosed = false
        analyzer.analyze(fakeImageProxy(onClose = { skippedClosed = true }))
        assertTrue(skippedClosed)
        assertEquals(1, tasks.size)

        // After rearm(), a subsequent frame decodes normally.
        analyzer.rearm()
        analyzer.analyze(fakeImageProxy {})
        second.setResult(listOf(fakeBarcode("second-qr")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("first-qr", "second-qr"), decoded)
    }

    private fun fakeBarcode(raw: String): Barcode = Barcode(object : BarcodeSource {
        override fun getFormat(): Int = Barcode.FORMAT_QR_CODE
        override fun getValueType(): Int = Barcode.TYPE_TEXT
        override fun getBoundingBox(): Rect? = null
        override fun getCalendarEvent(): Barcode.CalendarEvent? = null
        override fun getContactInfo(): Barcode.ContactInfo? = null
        override fun getDriverLicense(): Barcode.DriverLicense? = null
        override fun getEmail(): Barcode.Email? = null
        override fun getGeoPoint(): Barcode.GeoPoint? = null
        override fun getPhone(): Barcode.Phone? = null
        override fun getSms(): Barcode.Sms? = null
        override fun getUrl(): Barcode.UrlBookmark? = null
        override fun getWifi(): Barcode.WiFi? = null
        override fun getDisplayValue(): String = raw
        override fun getRawValue(): String = raw
        override fun getRawBytes(): ByteArray = raw.toByteArray()
        override fun getCornerPoints(): Array<Point>? = null
    })

    private fun fakeImageProxy(onClose: () -> Unit): ImageProxy {
        val mediaImage = TestYuvImage()
        val info = Proxy.newProxyInstance(
            ImageInfo::class.java.classLoader,
            arrayOf(ImageInfo::class.java),
        ) { _, method, _ ->
            when (method.name) {
                "getRotationDegrees" -> 0
                "getTimestamp" -> 0L
                else -> null
            }
        } as ImageInfo
        return Proxy.newProxyInstance(
            ImageProxy::class.java.classLoader,
            arrayOf(ImageProxy::class.java),
        ) { _, method, _ ->
            when (method.name) {
                "getImage" -> mediaImage
                "getImageInfo" -> info
                "close" -> {
                    onClose()
                    null
                }
                else -> null
            }
        } as ImageProxy
    }
}
