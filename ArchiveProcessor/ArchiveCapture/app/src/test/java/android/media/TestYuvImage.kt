package android.media

import android.graphics.ImageFormat
import java.nio.ByteBuffer

/** Minimal YUV_420_888 [Image] for JVM/Robolectric tests of [InputImage.fromMediaImage]. */
class TestYuvImage : Image() {
    private val yPlane = TestPlane(ByteBuffer.allocateDirect(16), pixelStride = 1, rowStride = 4)
    private val uPlane = TestPlane(ByteBuffer.allocateDirect(4), pixelStride = 1, rowStride = 2)
    private val vPlane = TestPlane(ByteBuffer.allocateDirect(4), pixelStride = 1, rowStride = 2)

    override fun getFormat(): Int = ImageFormat.YUV_420_888
    override fun getWidth(): Int = 4
    override fun getHeight(): Int = 4
    override fun getTimestamp(): Long = 0L
    override fun getPlanes(): Array<Plane> = arrayOf(yPlane, uPlane, vPlane)
    override fun close() {}

    private class TestPlane(
        private val buf: ByteBuffer,
        private val pixelStride: Int,
        private val rowStride: Int,
    ) : Plane() {
        override fun getRowStride(): Int = rowStride
        override fun getPixelStride(): Int = pixelStride
        override fun getBuffer(): ByteBuffer = buf
    }
}
