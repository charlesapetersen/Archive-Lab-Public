package com.archiveprocessor.capture.capture

import android.os.Looper
import androidx.lifecycle.viewModelScope
import com.archiveprocessor.capture.data.testPrefs
import com.archiveprocessor.capture.net.AOA_TEST_TOKEN
import com.archiveprocessor.capture.net.AoaBulkIo
import com.archiveprocessor.capture.net.MacClient
import com.archiveprocessor.capture.net.MacEndpoint
import com.archiveprocessor.capture.net.MockAoaMac
import com.archiveprocessor.capture.net.Reachability
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.time.Duration
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

@RunWith(RobolectricTestRunner::class)
class PairingCancellationAndThrottleTest {
    private val app = RuntimeEnvironment.getApplication()
    private val main = shadowOf(Looper.getMainLooper())
    private val models = mutableListOf<CaptureViewModel>()
    private val nextAttachment = AtomicReference<AoaBulkIo>()

    @After
    fun tearDown() {
        models.forEach { vm ->
            vm.setUsbForeground(false)
            vm.viewModelScope.cancel()
        }
        models.clear()
        CaptureViewModel.aoaBulkForTest = null
        nextAttachment.getAndSet(null)?.close()
    }

    private fun newModel(): CaptureViewModel =
        CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also(models::add)

    private fun waitFor(what: String, timeoutSec: Long = 5, until: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(timeoutSec)
        do {
            main.idleFor(Duration.ofMillis(25))
            if (until()) return
            Thread.sleep(10)
        } while (System.nanoTime() < deadline)
        error("Timed out waiting for $what")
    }

    @Test
    fun cancelledConnectAbortsPreflightAndDeliversFalseCallbackOnce() {
        val accepted = CountDownLatch(1)
        val release = CountDownLatch(1)
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            val listener = thread(isDaemon = true) {
                try {
                    server.accept().use { _ ->
                        accepted.countDown()
                        release.await(5, TimeUnit.SECONDS)
                    }
                } catch (_: SocketException) {
                }
            }
            try {
                val vm = newModel()
                val results = mutableListOf<Boolean>()
                vm.connect("127.0.0.1", server.localPort, "scratch-token") { results += it }
                assertTrue("probe should reach server", accepted.await(3, TimeUnit.SECONDS))

                // Cancel while the server is still holding the socket open (no release yet).
                vm.cancelPairingAttempt()
                waitFor("cancelled connect onResult(false)", timeoutSec = 2) { results.isNotEmpty() }
                assertEquals(listOf(false), results)
                assertEquals("", vm.statusMessage)
            } finally {
                release.countDown()
                server.close()
                listener.join(2000)
            }
        }
    }

    @Test
    fun secondConnectCancellingFirstDeliversFalseToFirstCallback() {
        val accepted = CountDownLatch(1)
        val release = CountDownLatch(1)
        val closedPort = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            val listener = thread(isDaemon = true) {
                try {
                    server.accept().use { _ ->
                        accepted.countDown()
                        release.await(5, TimeUnit.SECONDS)
                    }
                } catch (_: SocketException) {
                }
            }
            try {
                val vm = newModel()
                val qrResults = mutableListOf<Boolean>()
                val manualResults = mutableListOf<Boolean>()
                vm.connect("127.0.0.1", server.localPort, "scratch-token") { qrResults += it }
                assertTrue("first probe should reach server", accepted.await(3, TimeUnit.SECONDS))

                vm.connect("127.0.0.1", closedPort, "scratch-token") { manualResults += it }

                waitFor("manual connect failure") { manualResults.isNotEmpty() }
                waitFor("superseded QR connect onResult(false)", timeoutSec = 2) { qrResults.isNotEmpty() }
                assertEquals(listOf(false), manualResults)
                assertEquals(listOf(false), qrResults)
            } finally {
                release.countDown()
                server.close()
                listener.join(2000)
            }
        }
    }

    @Test
    fun cancelledConnectUsbDeliversFalseCallbackOnce() {
        val vm = newModel()
        vm.selectUsb(true)
        val qr = JSONObject().put("host", "192.168.1.5").put("port", 48627)
            .put("token", AOA_TEST_TOKEN).put("name", "Scratch Mac").toString()
        val usbResults = mutableListOf<Boolean>()
        vm.connectAccessoryFromQr(qr) { usbResults += it }

        vm.cancelPairingAttempt()
        waitFor("cancelled connectUsb onResult(false)", timeoutSec = 2) { usbResults.isNotEmpty() }
        assertEquals(listOf(false), usbResults)
    }

    @Test
    fun deselectingUsbWhilePairingDeliversFalseCallbackOnce() {
        val vm = newModel()
        vm.selectUsb(true)
        val qr = JSONObject().put("host", "192.168.1.5").put("port", 48627)
            .put("token", AOA_TEST_TOKEN).put("name", "Scratch Mac").toString()
        val usbResults = mutableListOf<Boolean>()
        vm.connectAccessoryFromQr(qr) { usbResults += it }

        vm.selectUsb(false)
        waitFor("deselected connectUsb onResult(false)", timeoutSec = 2) { usbResults.isNotEmpty() }
        assertEquals(listOf(false), usbResults)
    }

    @Test
    fun connectCancelledBeforeMainDispatchStillDeliversFalseOnMainThread() {
        val vm = newModel()
        val results = mutableListOf<Boolean>()
        val onMainThread = AtomicReference<Boolean>()
        val cancelledBeforeDispatch = CountDownLatch(1)

        // Calling from a background thread queues launchPairing on Dispatchers.Main.immediate
        // without running its body while Robolectric's main looper is paused.
        val worker = thread(isDaemon = true) {
            vm.connect("127.0.0.1", 48627, "scratch-token") { ok ->
                onMainThread.set(Looper.myLooper() == Looper.getMainLooper())
                results += ok
            }
            vm.cancelPairingAttempt()
            cancelledBeforeDispatch.countDown()
        }
        assertTrue(cancelledBeforeDispatch.await(2, TimeUnit.SECONDS))
        worker.join(2000)

        waitFor("pre-dispatch cancellation fallback onResult(false)", timeoutSec = 2) { results.isNotEmpty() }
        assertEquals(listOf(false), results)
        assertEquals(true, onMainThread.get())
    }

    @Test
    fun http429MapsToThrottledAndPromptsWaitAndRetry() {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            val listener = thread(isDaemon = true) {
                while (!server.isClosed) {
                    val socket = try {
                        server.accept()
                    } catch (_: SocketException) {
                        break
                    }
                    socket.use { s ->
                        val input = s.getInputStream().buffered()
                        fun line() = buildString {
                            while (true) {
                                val b = input.read()
                                if (b == -1 || b == '\n'.code) break
                                if (b != '\r'.code) append(b.toChar())
                            }
                        }
                        while (line().isNotEmpty()) {
                            // drain request headers
                        }
                        val body = """{"error":"too many failed attempts"}"""
                        val reply = "HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\n" +
                            "Content-Length: ${body.length}\r\nConnection: close\r\n\r\n$body"
                        s.getOutputStream().write(reply.toByteArray())
                    }
                }
            }
            try {
                val ep = MacEndpoint("127.0.0.1", server.localPort, "scratch-token", "Scratch Mac")
                assertEquals(Reachability.THROTTLED, MacClient(ep).reachability())

                val vm = newModel()
                val results = mutableListOf<Boolean>()
                vm.connect("127.0.0.1", server.localPort, "scratch-token") { results += it }
                waitFor("HTTP 429 connect completion") { results.isNotEmpty() }
                assertEquals(listOf(false), results)
                assertFalse(
                    "status should not say nothing is listening: ${vm.statusMessage}",
                    vm.statusMessage.contains("nothing is listening", ignoreCase = true),
                )
                assertTrue(
                    "status should ask user to wait and retry: ${vm.statusMessage}",
                    vm.statusMessage.contains("wait", ignoreCase = true),
                )
            } finally {
                server.close()
                listener.join(2000)
            }
        }
    }

    @Test
    fun aoaHttp429PromptsWaitAndRetry() {
        CaptureViewModel.aoaBulkForTest = { nextAttachment.getAndSet(null) }
        val vm = newModel()
        nextAttachment.set(MockAoaMac(statusFor = { 429 }))
        vm.setUsbForeground(true)
        vm.selectUsb(true)

        val qr = JSONObject().put("host", "192.168.1.5").put("port", 48627)
            .put("token", AOA_TEST_TOKEN).put("name", "Scratch Mac").toString()
        val results = mutableListOf<Boolean>()
        vm.connectAccessoryFromQr(qr) { results += it }
        waitFor("AOA HTTP 429 pairing completion") { results.isNotEmpty() }
        assertEquals(listOf(false), results)
        assertTrue(
            "AOA 429 status should ask user to wait and retry: ${vm.statusMessage}",
            vm.statusMessage.contains("wait", ignoreCase = true),
        )
    }
}
