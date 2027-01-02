package com.archiveprocessor.capture.net

import com.archiveprocessor.capture.data.CaptureLog
import com.archiveprocessor.capture.data.CaptureLogCategory
import okhttp3.Call
import okhttp3.Dispatcher
import okhttp3.Dns
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.MediaType
import okhttp3.RequestBody
import okio.BufferedSink
import java.io.IOException
import java.net.InetAddress
import java.net.Proxy
import java.net.UnknownHostException
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

internal data class CaptureHttpReply(val code: Int, val receipt: String? = null)

internal const val CAPTURE_RECEIPT_HEADER = "X-Capture-Receipt"
internal const val CAPTURE_CHALLENGE_HEADER = "X-Capture-Challenge"

private fun captureMac(token: String): Mac = Mac.getInstance("HmacSHA256").apply {
    init(SecretKeySpec(token.toByteArray(Charsets.UTF_8), "HmacSHA256"))
}

// Canonical receipt shared with CaptureServer.swift. The three text fields cannot contain newlines.
internal fun captureReceipt(token: String, challenge: String, group: String, seq: Int, jpeg: ByteArray): ByteArray {
    val mac = captureMac(token)
    mac.update("archive-capture-photo-v1\n$challenge\n$group\n$seq\n".toByteArray(Charsets.UTF_8))
    return mac.doFinal(MessageDigest.getInstance("SHA-256").digest(jpeg))
}

/** Why a pairing attempt failed — so the UI can name the cause + the fix instead of a bare "couldn't
 *  reach". UNREACHABLE = timeout / no route (the client-isolation case); REFUSED = reached the network
 *  but nothing listening (server not started / wrong port); UNAUTHORIZED = reached the Mac, bad token;
 *  THROTTLED = reached the Mac, rate-limited after repeated failed attempts (HTTP 429). */
enum class Reachability { OK, UNAUTHORIZED, THROTTLED, REFUSED, UNREACHABLE }

/** Protocol v2 client for the Archive Processor Live Capture receiver (raw JPEG body + X-* headers).
 *  The default [SegmentTransport]: direct HTTP to the Mac's `CaptureServer`. */
class MacClient internal constructor(
    private val endpoint: MacEndpoint,
    private val wiredExchange: ((Request, Long) -> CaptureHttpReply)?,
) : SegmentTransport {
    constructor(endpoint: MacEndpoint) : this(endpoint, null)

    // The manifest allows cleartext for this name alone. Only this client's private DNS can resolve
    // it, directly to the approved literal address. Never forward the connection to a system proxy.
    private val captureHost = "archive-capture-mac.invalid"
    private val controlClient = OkHttpClient.Builder()
        .proxy(Proxy.NO_PROXY)
        .dns(object : Dns {
            override fun lookup(hostname: String): List<InetAddress> {
                val address = MacEndpoint.localAddress(endpoint.host)
                if (hostname != captureHost || address == null) throw UnknownHostException()
                return listOf(address)
            }
        })
        .followRedirects(false)
        .followSslRedirects(false)
        .connectTimeout(5, TimeUnit.SECONDS)
        .callTimeout(30, TimeUnit.SECONDS)
        .build()
    @Volatile private var retired = false

    // Each pairing has its own cancellable dispatcher for queue traffic. Keep the best-effort
    // disconnect notice on the control client so it can reach the old Mac after retirement.
    private val client = controlClient.newBuilder()
        .dispatcher(Dispatcher())
        .addInterceptor { chain ->
            // OkHttp registers the call with its dispatcher before running this interceptor.
            // This also rejects a stale snapshot that starts after cancelAll has run.
            if (retired) throw IOException("Capture pairing retired")
            chain.proceed(chain.request())
        }
        .build()

    internal fun retire() {
        retired = true
        client.dispatcher.cancelAll()
    }

    // Short-timeout client for the pre-pairing reachability probe. Uploads can still take 30s.
    private val preflight = controlClient.newBuilder()
        .connectTimeout(3, TimeUnit.SECONDS)
        .callTimeout(4, TimeUnit.SECONDS)
        .build()

    private val activePreflightCall = AtomicReference<Call?>(null)
    @Volatile private var preflightCancelled = false

    internal fun cancelPreflight() {
        preflightCancelled = true
        activePreflightCall.getAndSet(null)?.cancel()
    }

    private val transportLabel get() = if (wiredExchange != null) "aoa" else "wifi"

    private val baseUrl get() = if (wiredExchange == null) "http://$captureHost:${endpoint.port}" else "http://localhost"
    private fun execute(
        request: Request,
        pairing: Boolean = false,
        httpClient: OkHttpClient = client,
    ): CaptureHttpReply {
        wiredExchange?.let { return it.invoke(request, if (pairing) 4000 else 30_000) }
        if (!pairing) {
            return httpClient.newCall(request).execute().use {
                CaptureHttpReply(it.code, it.headers(CAPTURE_RECEIPT_HEADER).singleOrNull())
            }
        }
        val call = preflight.newCall(request)
        activePreflightCall.set(call)
        if (preflightCancelled) call.cancel()
        return try {
            call.execute().use {
                CaptureHttpReply(it.code, it.headers(CAPTURE_RECEIPT_HEADER).singleOrNull())
            }
        } finally {
            activePreflightCall.compareAndSet(call, null)
        }
    }

    private val bearer by lazy {
        // The HTTP listener must never receive the QR secret that signs the receipt. AOA already
        // protects its inner HTTP requests with an authenticated, encrypted link.
        if (wiredExchange != null) endpoint.token else
            Base64.getEncoder().encodeToString(captureMac(endpoint.token).doFinal("archive-capture-android-bearer-v1".toByteArray()))
    }

    private fun auth() = "Bearer $bearer"

    fun ping(): Boolean = try {
        val req = Request.Builder().url("$baseUrl/ping")
            .header("Authorization", auth()).get().build()
        execute(req).code in 200..299
    } catch (e: Exception) {
        false
    }

    /** Classify reachability of the Mac for a clear pairing diagnostic (short timeout). */
    fun reachability(): Reachability = try {
        val req = Request.Builder().url("$baseUrl/ping")
            .header("Authorization", auth()).get().build()
        val code = execute(req, pairing = true).code
        when (code) {
            in 200..299 -> Reachability.OK
            401 -> {
                CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /ping unauthorized (HTTP 401)")
                Reachability.UNAUTHORIZED
            }
            429 -> {
                CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /ping throttled (HTTP 429)")
                Reachability.THROTTLED
            }
            else -> {
                CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /ping refused (HTTP $code)")
                Reachability.REFUSED
            }
        }
    } catch (e: java.net.SocketTimeoutException) {
        if (!preflightCancelled) {
            CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /ping timeout")
        }
        Reachability.UNREACHABLE               // black-holed SYN — the AP-isolation signature
    } catch (e: java.net.ConnectException) {
        if (!preflightCancelled) {
            CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /ping connection refused")
        }
        Reachability.REFUSED                   // RST — reachable host, nothing listening
    } catch (e: Exception) {
        if (!preflightCancelled) {
            CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /ping error (${e.javaClass.simpleName})")
        }
        Reachability.UNREACHABLE               // no route / unknown host → treat as unreachable
    }

    /** POST one JPEG. Only a matching durable Mac receipt authorizes retirement of the phone copy.
     *  (Default for `replaces` lives on the [SegmentTransport] interface — an override can't restate it.) */
    override fun postPhoto(
        jpeg: ByteArray, group: String, seq: Int, type: String,
        quality: String?, year: Int?, month: Int?, device: String,
        replaces: String?
    ): Boolean = try {
        val body = CaptureBody(jpeg, "image/jpeg".toMediaType())
        val challenge = UUID.randomUUID().toString()
        val b = Request.Builder().url("$baseUrl/photo")
            .header("Authorization", auth())
            .header(CAPTURE_CHALLENGE_HEADER, challenge)
            .header("X-Group", group)
            .header("X-Seq", seq.toString())
            .header("X-Type", type)
            .header("X-Device", device)
        if (!quality.isNullOrBlank()) b.header("X-Quality", quality)
        if (year != null) b.header("X-Year", year.toString())
        if (month != null) b.header("X-Month", month.toString())
        // The old group this photo replaces (reclassify) — the Mac drops the orphaned old copy.
        if (!replaces.isNullOrBlank()) b.header("X-Replaces", replaces)
        val reply = execute(b.post(body).build())
        val confirmed = reply.code == 200 && reply.receipt?.let { receipt ->
            receipt.length == 44 && MessageDigest.isEqual(
                captureReceipt(endpoint.token, challenge, group, seq, jpeg), Base64.getDecoder().decode(receipt)
            )
        } == true
        if (confirmed) true
        else {
            CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /photo unconfirmed group=$group seq=$seq (HTTP ${reply.code})")
            false
        }
    } catch (e: Exception) {
        CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /photo error group=$group seq=$seq (${e.javaClass.simpleName})")
        false
    }

    override fun sessionComplete(): Boolean = try {
        val req = Request.Builder().url("$baseUrl/session/complete")
            .header("Authorization", auth())
            .post(CaptureBody(ByteArray(0), null)).build()
        execute(req).code in 200..299
    } catch (e: Exception) {
        false
    }

    /** End of a document segment: pages already streamed in via postPhoto; this tells the Mac the group
     *  is complete (so its tag card can appear) and carries the segment's tags. No image bytes. */
    override fun segmentComplete(group: String, quality: String?, year: Int?, month: Int?, seqs: String?): Boolean = try {
        val b = Request.Builder().url("$baseUrl/segment/complete")
            .header("Authorization", auth())
            .header("X-Group", group)
        if (!quality.isNullOrBlank()) b.header("X-Quality", quality)
        if (year != null) b.header("X-Year", year.toString())
        if (month != null) b.header("X-Month", month.toString())
        if (!seqs.isNullOrEmpty()) b.header("X-Seqs", seqs)
        val code = execute(b.post(CaptureBody(ByteArray(0), null)).build()).code
        if (code in 200..299) true
        else {
            CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /segment/complete failed group=$group (HTTP $code)")
            false
        }
    } catch (e: Exception) {
        CaptureLog.warn(CaptureLogCategory.TRANSPORT, "$transportLabel /segment/complete error group=$group (${e.javaClass.simpleName})")
        false
    }

    /** Heartbeat: how many photos are still un-sent on the phone, so the Mac can surface "phone still has
     *  N photos to send" (and hold Finish until they arrive). No body; best-effort. */
    override fun reportStatus(status: PhoneQueueStatus): Boolean = try {
        val req = Request.Builder().url("$baseUrl/phone/status")
            .header("Authorization", auth())
            .header("X-Pending", status.pending.toString())
            .header("X-Phone-Sender", status.sender)
            .header("X-Phone-Status-Revision", status.revision.toString())
            .post(CaptureBody(ByteArray(0), null)).build()
        execute(req).code in 200..299
    } catch (e: Exception) {
        false
    }

    /** Best-effort notice that the phone is re-pairing, so the Mac re-shows the pairing QR instead of
     *  sitting on a stale "paired" state. Fire-and-forget (may not reach the Mac if the link is already down). */
    override fun sessionDisconnect(): Boolean = try {
        val req = Request.Builder().url("$baseUrl/session/disconnect")
            .header("Authorization", auth())
            .post(CaptureBody(ByteArray(0), null)).build()
        execute(req, httpClient = controlClient).code in 200..299
    } catch (e: Exception) {
        false
    }
}

internal class CaptureBody(val bytes: ByteArray, private val type: MediaType?) : RequestBody() {
    override fun contentLength(): Long = bytes.size.toLong()
    override fun contentType(): MediaType? = type
    override fun writeTo(sink: BufferedSink) { sink.write(bytes) }
}
