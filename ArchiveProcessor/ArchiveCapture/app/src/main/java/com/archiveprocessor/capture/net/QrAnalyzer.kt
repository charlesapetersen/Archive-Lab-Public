package com.archiveprocessor.capture.net

import android.media.Image
import androidx.annotation.OptIn
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import com.google.android.gms.tasks.Task
import com.google.mlkit.vision.barcode.BarcodeScanner
import com.google.mlkit.vision.barcode.BarcodeScannerOptions
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage

/** CameraX analyzer that decodes QR codes with ML Kit and reports the first raw value once.
 *  Closeable: call [close] when the pairing UI goes away so the native ML Kit detector is released. */
class QrAnalyzer internal constructor(
    private val decode: (Image, Int) -> Task<List<Barcode>>,
    private val closeScanner: () -> Unit,
    private val onQr: (String) -> Unit,
) : ImageAnalysis.Analyzer, java.io.Closeable {
    constructor(onQr: (String) -> Unit) : this(
        BarcodeScanning.getClient(
            BarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).build()
        ),
        onQr,
    )

    private constructor(scanner: BarcodeScanner, onQr: (String) -> Unit) : this(
        decode = { media, rotation -> scanner.process(InputImage.fromMediaImage(media, rotation)) },
        closeScanner = { scanner.close() },
        onQr = onQr,
    )

    @Volatile private var done = false
    @Volatile private var closed = false

    /** Re-arm after a decoded QR failed to connect, so pointing at the code again re-fires the callback.
     *  Without this, `done` latches on the first decode and the scanner is a dead end (can't retry). */
    fun rearm() {
        if (!closed) done = false
    }

    override fun close() {
        closed = true
        runCatching { closeScanner() }
    }

    @OptIn(ExperimentalGetImage::class)
    override fun analyze(imageProxy: ImageProxy) {
        val media = imageProxy.image
        // `closed`: frames can still arrive after the pairing UI leaves (the controller is bound to the
        // Activity lifecycle), so no-op once closed — calling scanner.process on a closed ML Kit
        // detector throws on the main thread.
        if (media == null || done || closed) {
            imageProxy.close()
            return
        }
        decode(media, imageProxy.imageInfo.rotationDegrees)
            .addOnSuccessListener { barcodes ->
                barcodes.firstOrNull()?.rawValue?.let {
                    if (!done && !closed) {
                        done = true
                        onQr(it)
                    }
                }
            }
            .addOnCompleteListener { imageProxy.close() }
    }
}
