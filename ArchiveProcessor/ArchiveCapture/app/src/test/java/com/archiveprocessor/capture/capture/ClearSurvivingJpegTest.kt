package com.archiveprocessor.capture.capture

import android.os.Looper
import androidx.lifecycle.viewModelScope
import com.archiveprocessor.capture.data.SessionStore
import com.archiveprocessor.capture.data.testPrefs
import com.archiveprocessor.capture.net.MacEndpoint
import com.archiveprocessor.capture.net.testReceiptHeader
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.time.Duration
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** S-266 / S-535 / S-536: scratch filesystem and loopback tests for capture cleanup, relaunch and
 *  the queue counts sent to the Mac while a shutter callback is pending. */
@RunWith(RobolectricTestRunner::class)
class ClearSurvivingJpegTest {
    private val app = RuntimeEnvironment.getApplication()
    private val token = "TESTTK"
    private val jpeg = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0x2A, 0xFF.toByte(), 0xD9.toByte())
    private val models = mutableListOf<CaptureViewModel>()
    private val photoDir: File get() = File(app.filesDir, "capture")
    private val manifestFile: File get() = File(app.filesDir, "session.json")

    @Volatile private var rejectPhotos = false
    @Volatile private var serverRunning = false
    private val uploadedPhotos = CopyOnWriteArrayList<String>()
    private val heartbeats = CopyOnWriteArrayList<Int>()
    private lateinit var server: ServerSocket
    @Volatile private var holdUpload = false
    private val uploadStarted = CountDownLatch(1)
    private val releaseUpload = CountDownLatch(1)

    @Before fun setUp() {
        app.filesDir.setWritable(true)
        photoDir.setWritable(true)
        rejectPhotos = false
        uploadedPhotos.clear()
        heartbeats.clear()
        server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        serverRunning = true
        thread(isDaemon = true, name = "s266-loopback-http") {
            while (serverRunning) {
                val sock = try { server.accept() } catch (_: Exception) { break }
                thread(isDaemon = true) { handleClient(sock) }
            }
        }
    }

    private fun handleClient(sock: Socket) {
        sock.use { s ->
            val input = BufferedInputStream(s.getInputStream())
            val headerBytes = ByteArrayOutputStream()
            var prev3 = 0; var prev2 = 0; var prev1 = 0
            while (true) {
                val b = input.read()
                if (b == -1) return
                headerBytes.write(b)
                if (prev3 == '\r'.code && prev2 == '\n'.code && prev1 == '\r'.code && b == '\n'.code) break
                prev3 = prev2; prev2 = prev1; prev1 = b
            }
            val lines = headerBytes.toString(Charsets.ISO_8859_1).split("\r\n")
            val requestLine = lines.firstOrNull() ?: return
            val path = requestLine.split(" ").getOrNull(1)?.substringBefore("?") ?: return
            val headers = lines.drop(1).mapNotNull { line ->
                val idx = line.indexOf(':')
                if (idx > 0) line.substring(0, idx).trim().lowercase() to line.substring(idx + 1).trim() else null
            }.toMap()
            val contentLength = headers["content-length"]?.toIntOrNull() ?: 0
            val body = ByteArray(contentLength)
            var read = 0
            while (read < contentLength) {
                val n = input.read(body, read, contentLength - read)
                if (n <= 0) break
                read += n
            }

            val code = when (path) {
                "/ping", "/segment/complete", "/session/disconnect" -> 200
                "/phone/status" -> {
                    headers["x-pending"]?.toIntOrNull()?.let { heartbeats.add(it) }
                    200
                }
                "/photo" -> {
                    if (holdUpload) {
                        uploadStarted.countDown()
                        check(releaseUpload.await(10, TimeUnit.SECONDS)) { "Test did not release the upload" }
                    }
                    if (rejectPhotos) 500 else {
                        uploadedPhotos.add("${headers["x-group"].orEmpty()}#${headers["x-seq"].orEmpty()}")
                        200
                    }
                }
                else -> 404
            }
            val statusText = if (code == 200) "OK" else "Error"
            val receipt = if (path == "/photo" && code == 200) testReceiptHeader(token, headers, body) else ""
            val resp = "HTTP/1.1 $code $statusText\r\nContent-Length: 0\r\n${receipt}Connection: close\r\n\r\n"
            s.getOutputStream().write(resp.toByteArray(Charsets.ISO_8859_1))
            s.getOutputStream().flush()
        }
    }

    @After fun tearDown() {
        releaseUpload.countDown()
        serverRunning = false
        runCatching { server.close() }
        photoDir.setWritable(true)
        app.filesDir.setWritable(true)
        models.forEach { it.viewModelScope.cancel() }
    }

    private fun waitUntil(what: String, seconds: Long = 10, cond: () -> Boolean) {
        val deadline = System.nanoTime() + seconds * 1_000_000_000L
        do {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
            if (cond()) return
            Thread.sleep(10)
        } while (System.nanoTime() < deadline)
        error("Timed out waiting for $what (heartbeats=$heartbeats, uploaded=$uploadedPhotos)")
    }

    private fun idleFor(millis: Long) {
        val end = System.nanoTime() + millis * 1_000_000L
        while (System.nanoTime() < end) {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
            Thread.sleep(10)
        }
    }

    private fun pair(vm: CaptureViewModel) {
        var paired = false
        vm.connect("127.0.0.1", server.localPort, token, "Scratch Mac") { paired = it }
        waitUntil("loopback pairing") { paired }
    }

    @Test fun clearedPhotoWhoseJpegCannotBeRemovedIsNotAutomaticallyResentAfterRestart() {
        rejectPhotos = true
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)

        val shot = vm.newCaptureFile().apply { writeBytes(jpeg) }
        vm.addDocumentPhoto(shot)
        waitUntil("initial save and failed upload attempt") {
            manifestFile.exists() && !vm.sessionNotSaved && vm.items.singleOrNull()?.state == UploadState.FAILED
        }
        assertTrue(uploadedPhotos.isEmpty())

        // Refuse JPEG removal in the photo subdirectory while keeping the manifest directory writable.
        assertTrue(photoDir.setWritable(false))
        vm.clearSession()
        waitUntil("Clear to finish and report zero pending") {
            !vm.isClearing && vm.items.isEmpty() && heartbeats.lastOrNull() == 0
        }
        assertTrue("the JPEG survived because its directory refused removal", shot.exists())
        assertTrue("Clear must not pretend disk cleanup succeeded while a cleared JPEG remains", vm.sessionNotSaved)

        // Restore normal access without touching the surviving JPEG, enable uploads, and restart.
        assertTrue(photoDir.setWritable(true))
        vm.viewModelScope.cancel()
        rejectPhotos = false

        val restarted = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        idleFor(800)

        assertTrue(
            "cleared photo must NOT be sent automatically after restart, got $uploadedPhotos",
            uploadedPhotos.isEmpty()
        )
        assertTrue("cleared photo should not reappear as an active item", restarted.items.isEmpty())
        assertFalse("restoring access and restarting should finish removing the cleared JPEG", shot.exists())
    }

    @Test fun startupPruneDoesNotReadoptAnUploadedMarkerWhoseJpegSurvives() {
        val prefs = testPrefs(app)
        prefs.saveEndpoint(MacEndpoint("127.0.0.1", server.localPort, token, "Scratch Mac"))
        val file = File(photoDir.apply { mkdirs() }, "img_marker.jpg").apply { writeBytes(jpeg) }
        val marker = CapturedItem(1, file, "gMarker", 1, GroupType.BOX, state = UploadState.UPLOADED)
        assertTrue(SessionStore(app).save(listOf(marker), 1, 2, "gDoc", null, emptyList()))
        assertTrue(photoDir.setWritable(false))

        val vm = CaptureViewModel(app, Dispatchers.IO, prefs).also { models.add(it) }

        assertTrue("startup re-adopted an acknowledged marker", vm.items.isEmpty())
        assertCleanedOnRestart(vm, file)
    }

    @Test fun confirmedMarkerWithSurvivingJpegIsNeverReadopted() {
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)
        val shot = requireNotNull(vm.beginCapture(GroupType.FOLDER))
        shot.file.writeBytes(jpeg)
        assertTrue(photoDir.setWritable(false))
        vm.completeCapture(shot)
        waitUntil("confirmed marker to leave the queue") { vm.sentCount == 1 && vm.items.isEmpty() }

        assertCleanedOnRestart(vm, shot.file)
        assertEquals(1, uploadedPhotos.size)
    }

    @Test fun permanentlyDeletedPhotoWithSurvivingJpegIsNeverReadopted() {
        rejectPhotos = true
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)
        val file = vm.newCaptureFile().apply { writeBytes(jpeg) }
        vm.addDocumentPhoto(file)
        waitUntil("failed upload to settle") { vm.items.single().state == UploadState.FAILED }
        assertTrue(photoDir.setWritable(false))

        vm.deleteItem(vm.items.single().id)
        vm.confirmDelete(retireToGallery = false)
        waitUntil("explicit delete to leave the queue") { vm.items.isEmpty() }

        assertCleanedOnRestart(vm, file)
        assertTrue(uploadedPhotos.isEmpty())
    }

    @Test fun partialJpegFromFailedCaptureIsNeverReadopted() {
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)
        val shot = requireNotNull(vm.beginCapture(GroupType.DOCUMENT))
        shot.file.writeBytes(jpeg)
        assertTrue(photoDir.setWritable(false))

        vm.completeCapture(shot, error = "Camera write failed")

        assertCleanedOnRestart(vm, shot.file)
        assertTrue(uploadedPhotos.isEmpty())
    }

    @Test fun jpegWrittenByCameraAfterClearIsNeverReadopted() {
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)
        val shot = requireNotNull(vm.beginCapture(GroupType.DOCUMENT))
        vm.clearSession()
        waitUntil("Clear to complete") { !vm.isClearing }
        shot.file.writeBytes(jpeg)
        assertTrue(photoDir.setWritable(false))

        vm.completeCapture(shot)

        assertCleanedOnRestart(vm, shot.file)
        assertTrue(uploadedPhotos.isEmpty())
    }

    @Test fun jpegDiscardedDuringClearIsStillRecordedAfterTheClearBarrier() {
        Executors.newSingleThreadExecutor().asCoroutineDispatcher().use { writer ->
            val vm = CaptureViewModel(app, writer, testPrefs(app)).also { models.add(it) }
            val writerPaused = CountDownLatch(1)
            val writerResume = CountDownLatch(1)
            try {
                writer.executor.execute {
                    writerPaused.countDown()
                    check(writerResume.await(10, TimeUnit.SECONDS)) { "Test did not resume the session writer" }
                }
                assertTrue(writerPaused.await(10, TimeUnit.SECONDS))
                val shot = requireNotNull(vm.beginCapture(GroupType.BOX))
                vm.clearSession()
                assertTrue(vm.isClearing)
                shot.file.writeBytes(jpeg)
                assertTrue(photoDir.setWritable(false))
                vm.completeCapture(shot)
                writerResume.countDown()
                waitUntil("Clear to complete") { !vm.isClearing }

                assertCleanedOnRestart(vm, shot.file)
            } finally {
                vm.viewModelScope.cancel()
                writerResume.countDown()
            }
        }
    }

    @Test fun settlingUploadKeepsFinishWaitingForDocumentShutter() = verifyCaptureHeartbeat(GroupType.DOCUMENT)
    @Test fun settlingUploadKeepsFinishWaitingForBoxShutter() = verifyCaptureHeartbeat(GroupType.BOX)
    @Test fun settlingUploadKeepsFinishWaitingForFolderShutter() = verifyCaptureHeartbeat(GroupType.FOLDER)

    private fun verifyCaptureHeartbeat(type: GroupType) {
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)
        waitUntil("empty startup heartbeat") { heartbeats.lastOrNull() == 0 }
        holdUpload = true
        vm.addDocumentPhoto(vm.newCaptureFile().apply { writeBytes(jpeg) })
        waitUntil("first upload and its heartbeat") { uploadStarted.count == 0L && heartbeats.lastOrNull() == 1 }
        val reportStart = heartbeats.size

        val shot = requireNotNull(vm.beginCapture(type))
        assertEquals(type != GroupType.DOCUMENT, vm.canEndDocumentSegment)
        waitUntil("shutter to report both outstanding photos") { heartbeats.lastOrNull() == 2 }
        releaseUpload.countDown()
        waitUntil("first upload to settle and send a heartbeat") { vm.sentCount == 1 && heartbeats.lastOrNull() == 1 }

        assertTrue("Finish saw a drained queue while $type was still taking a photo: $heartbeats",
            heartbeats.drop(reportStart).all { it > 0 })
        vm.completeCapture(shot, error = "Camera cancelled")
        waitUntil("queue to report drained after camera cancellation") { heartbeats.lastOrNull() == 0 }
        assertTrue(vm.canEndDocumentSegment)
    }

    private fun assertCleanedOnRestart(vm: CaptureViewModel, file: File) {
        assertTrue("the read-only capture directory must keep the JPEG on disk", file.exists())
        waitUntil("tombstone for ${file.name} to reach disk", seconds = 2) {
            SessionStore(app).load()?.clearedFiles?.contains(file.path) == true
        }
        assertTrue(vm.sessionNotSaved)
        val sent = uploadedPhotos.size
        assertTrue(photoDir.setWritable(true))
        vm.viewModelScope.cancel()
        rejectPhotos = false

        val restarted = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        assertTrue(restarted.items.isEmpty())
        assertFalse("restart should complete JPEG cleanup", file.exists())
        assertEquals(sent, uploadedPhotos.size)
    }

    @Test fun cleanClearRemovesJpegAndManifestAndRestartIsEmpty() {
        rejectPhotos = true
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)

        val shot = vm.newCaptureFile().apply { writeBytes(jpeg) }
        vm.addDocumentPhoto(shot)
        waitUntil("initial save and failed upload") {
            manifestFile.exists() && !vm.sessionNotSaved && vm.items.singleOrNull()?.state == UploadState.FAILED
        }

        vm.clearSession()
        waitUntil("clean Clear to finish") {
            !vm.isClearing && vm.items.isEmpty() && heartbeats.lastOrNull() == 0
        }
        assertFalse(shot.exists())
        assertFalse(manifestFile.exists())
        assertFalse(vm.sessionNotSaved)

        vm.viewModelScope.cancel()
        rejectPhotos = false

        val restarted = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        idleFor(500)
        assertTrue(restarted.items.isEmpty())
        assertTrue(uploadedPhotos.isEmpty())
    }

    @Test fun failedManifestRemovalControlStillKeepsWarningUntilWritable() {
        rejectPhotos = true
        val vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app)).also { models.add(it) }
        pair(vm)

        val shot = vm.newCaptureFile().apply { writeBytes(jpeg) }
        vm.addDocumentPhoto(shot)
        waitUntil("initial save and failed upload") {
            manifestFile.exists() && !vm.sessionNotSaved && vm.items.singleOrNull()?.state == UploadState.FAILED
        }

        // S-224 control: manifest dir read-only while photo dir remains writable.
        assertTrue(app.filesDir.setWritable(false))
        vm.clearSession()
        waitUntil("Clear to finish with failed manifest removal") {
            !vm.isClearing && vm.items.isEmpty() && heartbeats.lastOrNull() == 0
        }
        assertFalse("JPEG was removed because photo dir was writable", shot.exists())
        assertTrue("manifest stayed because parent dir was read-only", manifestFile.exists())
        assertTrue("S-224 warning must remain active", vm.sessionNotSaved)

        assertTrue(app.filesDir.setWritable(true))
        waitUntil("auto-retry to save cleared session", seconds = 20) { !vm.sessionNotSaved }
        assertEquals(0, JSONObject(manifestFile.readText()).getJSONArray("items").length())
    }
}
