package com.archiveprocessor.capture.capture

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Looper
import android.provider.MediaStore
import androidx.lifecycle.viewModelScope
import com.archiveprocessor.capture.data.testPrefs
import com.archiveprocessor.capture.net.DriveClient
import com.archiveprocessor.capture.net.DriveRelayTransportTest
import com.archiveprocessor.capture.net.MacEndpoint
import com.archiveprocessor.capture.net.RelayObjectFormat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowContentResolver
import java.io.ByteArrayOutputStream
import java.io.File
import java.time.Duration
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** S-211: exercise the real delete and upload coroutines with scratch storage and an in-process relay. */
@RunWith(RobolectricTestRunner::class)
class CaptureDeleteRaceTest {
    private val app = RuntimeEnvironment.getApplication()
    private val main = shadowOf(Looper.getMainLooper())
    private val token = "TESTTK"
    private val epoch = "EP1"
    private val jpeg = byteArrayOf(1, 2, 3)
    private val galleryCopy = ByteArrayOutputStream()
    private val drive = DriveRelayTransportTest.MockDrive()
    private val copying = CountDownLatch(1)
    private val finishCopy = CountDownLatch(1)
    private lateinit var vm: CaptureViewModel

    @Before fun setUp() {
        drive.injectFolder(token)
        drive.injectFile(RelayObjectFormat.EPOCH_MARKER_NAME, token,
            RelayObjectFormat.canonicalJson(mapOf("kind" to "epoch", "token" to token, "epoch" to epoch)))
        CaptureViewModel.driveClientForTest = DriveClient(drive) { "fake" }
        vm = CaptureViewModel(app, Dispatchers.IO, testPrefs(app))
    }

    @After fun tearDown() {
        finishCopy.countDown()
        vm.viewModelScope.cancel()
        CaptureViewModel.driveClientForTest = null
    }

    @Test fun retryCannotStartAnUploadWhileDeletingAFailedPhoto() {
        pair()
        val page = queuePage(UploadState.FAILED)
        pauseGalleryCopy()
        vm.deleteItem(page.id)
        vm.confirmDelete(retireToGallery = true)
        awaitGalleryCopy()

        vm.retryFailed()

        assertEquals("Retry started a new upload during delete", UploadState.FAILED, vm.items.single().state)
        finishSuccessfulCopy(page)
    }

    @Test fun pairingCannotResumeAPendingUploadWhileDeletingIt() {
        val page = queuePage(UploadState.PENDING)
        pauseGalleryCopy()
        vm.deleteItem(page.id)
        vm.confirmDelete(retireToGallery = true)
        awaitGalleryCopy()

        pair() // Calls resumeUploads on the real ViewModel.

        assertEquals("Pairing resumed an upload during delete", UploadState.PENDING, vm.items.single().state)
        finishSuccessfulCopy(page)
    }

    @Test fun delayedConfirmedRemovalCannotTakeTheSourceOfAGalleryCopy() {
        pair()
        val page = queuePage(UploadState.FAILED, GroupType.BOX)
        acknowledge(page)
        pauseGalleryCopy()
        // The confirmation is already open when the retry completes and schedules removal.
        vm.deleteItem(page.id)
        vm.retryFailed()
        waitFor("upload acknowledgement") { vm.items.single().state == UploadState.UPLOADED }
        vm.confirmDelete(retireToGallery = true)
        awaitGalleryCopy()

        main.idleFor(Duration.ofMillis(650))

        assertTrue("Delayed confirmation removed the JPEG before the gallery could open it", page.file.exists())
        assertEquals(page.id, vm.items.single().id)
        finishSuccessfulCopy(page)
    }

    @Test fun failedGalleryCopyRequeuesTheKeptPhotoImmediately() {
        pair()
        val page = queuePage(UploadState.FAILED)
        acknowledge(page)
        pauseGalleryCopy(fail = true)
        vm.deleteItem(page.id)
        vm.confirmDelete(retireToGallery = true)
        awaitGalleryCopy()

        finishCopy.countDown()

        waitFor("automatic upload after the failed gallery copy") {
            vm.items.single().state == UploadState.UPLOADED
        }
        assertArrayEquals(jpeg, page.file.readBytes())
    }

    /** S-228: the upload lands while the delete is waiting, then the gallery copy fails. The Mac has the page,
     *  so the refused delete retires it as any confirmed page, as iOS `performDelete` does. */
    @Test fun failedGalleryCopyRetiresAPageTheMacConfirmedMeanwhile() {
        pair()
        val page = queuePage(UploadState.FAILED, GroupType.BOX)
        acknowledge(page)
        pauseGalleryCopy(fail = true)
        vm.deleteItem(page.id)
        vm.retryFailed()
        waitFor("upload acknowledgement") { vm.items.single().state == UploadState.UPLOADED }
        vm.confirmDelete(retireToGallery = true)
        awaitGalleryCopy()

        finishCopy.countDown()

        waitFor("the confirmed page to leave the phone") { vm.items.isEmpty() }
        assertFalse("the confirmed page's JPEG stayed on the phone", page.file.exists())
        assertEquals("Couldn't save a copy to your gallery. The Mac already has this photo.", vm.statusMessage)
    }

    @Test fun permanentDeleteStillRemovesThePhoto() {
        val page = queuePage(UploadState.PENDING)
        vm.deleteItem(page.id)
        vm.confirmDelete(retireToGallery = false)

        waitFor("permanent delete") { vm.items.isEmpty() }

        assertFalse(page.file.exists())
    }

    @Test fun galleryFailureAfterClearDoesNotClaimTheMacHasThePhoto() = verifyDeleteAfterClear(fail = true)
    @Test fun gallerySuccessAfterClearDoesNotRewriteTheManifest() = verifyDeleteAfterClear(fail = false)

    private fun verifyDeleteAfterClear(fail: Boolean) {
        val executor = Executors.newSingleThreadExecutor()
        executor.asCoroutineDispatcher().use { writer ->
            vm.viewModelScope.cancel()
            vm = CaptureViewModel(app, writer, testPrefs(app))
            try {
                val page = queuePage(UploadState.FAILED)
                // For success, stop at publication after the gallery already has a copy of the bytes.
                pauseGalleryCopy(fail, afterCopy = !fail)
                val scopeJob = requireNotNull(vm.viewModelScope.coroutineContext[Job])
                val earlierJobs = scopeJob.children.toSet()
                vm.deleteItem(page.id)
                vm.confirmDelete(retireToGallery = true)
                awaitGalleryCopy()
                val delete = (scopeJob.children.toSet() - earlierJobs).single()
                val manifest = File(app.filesDir, "session.json")

                vm.clearSession()
                waitFor("Clear to complete before gallery returns") { !vm.isClearing }
                assertFalse(manifest.exists())
                assertFalse(page.file.exists())
                finishCopy.countDown()
                waitFor("the stale delete coroutine to return") { delete.isCompleted }

                // Any manifest write dispatched by the completed delete must run before this fence.
                executor.submit {}.get(10, TimeUnit.SECONDS)
                assertEquals("", vm.statusMessage)
                assertFalse(manifest.exists())
                if (!fail) assertArrayEquals(jpeg, galleryCopy.toByteArray())
            } finally {
                vm.viewModelScope.cancel()
            }
        }
    }

    private fun queuePage(state: UploadState, type: GroupType = GroupType.DOCUMENT): CapturedItem {
        val file = vm.newCaptureFile().apply { writeBytes(jpeg) }
        return CapturedItem(1, file, vm.currentGroupId, 1, type, state = state).also { vm.items.add(it) }
    }

    private fun pair() {
        var paired = false
        vm.connectCloud(MacEndpoint("", 0, token, "Scratch Mac", mode = "cloud")) { paired = it }
        waitFor("pairing") { paired }
    }

    private fun acknowledge(page: CapturedItem) {
        val receipt = RelayObjectFormat.canonicalJson(mapOf(
            "kind" to "receipt", "token" to token, "epoch" to epoch, "group" to page.groupId,
            "seq" to page.seq.toString(), "received" to "true",
            "fp" to RelayObjectFormat.fingerprint(page.type.wire, null, null, null, null)
        ))
        synchronized(drive) { drive.injectFile(RelayObjectFormat.receiptName(page.groupId, page.seq), token, receipt) }
    }

    private fun pauseGalleryCopy(fail: Boolean = false, afterCopy: Boolean = false) {
        // Stop inside the real gallery operation before opening the source or before publishing the copy.
        val galleryUri = Uri.withAppendedPath(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "1")
        shadowOf(app.contentResolver).registerOutputStream(galleryUri, galleryCopy)
        ShadowContentResolver.registerProviderInternal("media", object : ContentProvider() {
            override fun insert(uri: Uri, values: ContentValues?): Uri? {
                if (!afterCopy) awaitRelease()
                return if (fail) null else galleryUri
            }

            override fun onCreate() = true
            override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                               selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
            override fun getType(uri: Uri) = "image/jpeg"
            override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 1
            override fun update(uri: Uri, values: ContentValues?, selection: String?,
                                selectionArgs: Array<out String>?): Int {
                if (afterCopy) awaitRelease()
                return 1
            }
            private fun awaitRelease() {
                copying.countDown()
                check(finishCopy.await(10, TimeUnit.SECONDS)) { "Test did not release the gallery copy" }
            }
        })
    }

    private fun awaitGalleryCopy() {
        waitFor("gallery copy to start") { copying.count == 0L }
    }

    private fun finishSuccessfulCopy(page: CapturedItem) {
        finishCopy.countDown()
        waitFor("gallery delete to finish") { vm.items.isEmpty() }
        assertFalse(page.file.exists())
        assertArrayEquals(jpeg, galleryCopy.toByteArray())
    }

    private fun waitFor(operation: String, done: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        do {
            main.idle()
            if (done()) return
            Thread.sleep(10)
        } while (System.nanoTime() < deadline)
        error("Timed out waiting for $operation")
    }
}
