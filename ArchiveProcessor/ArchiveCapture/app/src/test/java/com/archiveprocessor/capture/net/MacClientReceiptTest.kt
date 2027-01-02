package com.archiveprocessor.capture.net

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import kotlin.concurrent.thread
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

internal fun testReceiptHeader(token: String, headers: Map<String, String>, body: ByteArray): String {
    val challenge = headers[CAPTURE_CHALLENGE_HEADER.lowercase()] ?: return ""
    val receipt = captureReceipt(token, challenge, headers.getValue("x-group"), headers.getValue("x-seq").toInt(), body)
    return "$CAPTURE_RECEIPT_HEADER: ${Base64.getEncoder().encodeToString(receipt)}\r\n"
}

class MacClientReceiptTest {
    private val token = "scratch-mac-test-token"
    private val jpeg = byteArrayOf(-1, -40, 5, -1, -39)

    @Test fun uploadRequiresReceiptForThisChallengeAndTheseBytes() {
        val savedReceipt = AtomicReference<String>()
        val response = AtomicReference("valid")
        withReceiver({ _, headers, photo ->
            val key = headers.getValue("authorization").removePrefix("Bearer ")
            val receipt = when (response.get()) {
                "valid" -> testReceiptHeader(token, headers, photo).also(savedReceipt::set)
                "replayed" -> savedReceipt.get()
                "wrong bytes" -> testReceiptHeader(token, headers, photo + 0.toByte())
                "wrong key" -> testReceiptHeader(key, headers, photo)
                else -> ""
            }
            "200 OK\r\n$receipt"
        }) { client ->
            assertTrue(client.send())
            for (unverified in listOf("missing", "replayed", "wrong bytes", "wrong key")) {
                response.set(unverified)
                assertFalse(unverified, client.send())
            }
        }
    }

    @Test fun pairingAndUploadStayAtTheValidatedDestination() {
        val forwarded = AtomicInteger()
        withReceiver({ path, _, _ ->
            if (path == "/elsewhere") {
                forwarded.incrementAndGet()
                "204 No Content\r\n"
            } else {
                "307 Temporary Redirect\r\nLocation: /elsewhere\r\n"
            }
        }) { client ->
            assertEquals(Reachability.REFUSED, client.reachability())
            assertFalse(client.send())
            assertEquals(0, forwarded.get())
        }
    }

    private fun MacClient.send() = postPhoto(jpeg, "g1", 1, "document", null, null, null, "Scratch", null)

    private fun withReceiver(
        respond: (String, Map<String, String>, ByteArray) -> String,
        test: (MacClient) -> Unit,
    ) {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            val listener = thread(isDaemon = true) {
                while (!server.isClosed) {
                    val connection = try {
                        server.accept()
                    } catch (e: SocketException) {
                        if (server.isClosed) break
                        throw e
                    }
                    connection.use { socket ->
                        val input = socket.getInputStream().buffered()
                        fun line() = buildString {
                            while (true) {
                                val byte = input.read()
                                if (byte == -1 || byte == '\n'.code) break
                                if (byte != '\r'.code) append(byte.toChar())
                            }
                        }
                        val path = line().split(' ')[1]
                        val headers = generateSequence { line() }.takeWhile { it.isNotEmpty() }
                            .associate { it.substringBefore(": ").lowercase() to it.substringAfter(": ") }
                        val body = input.readNBytes(headers["content-length"]?.toInt() ?: 0)
                        val reply = "HTTP/1.1 ${respond(path, headers, body)}Content-Length: 0\r\nConnection: close\r\n\r\n"
                        socket.getOutputStream().write(reply.toByteArray())
                    }
                }
            }
            try {
                test(MacClient(MacEndpoint("127.0.0.1", server.localPort, token, "Scratch")))
            } finally {
                server.close()
                listener.join(5000)
            }
        }
    }
}
