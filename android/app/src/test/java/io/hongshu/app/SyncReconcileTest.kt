package io.hongshu.app

import android.app.Application
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import java.net.InetAddress
import java.net.ServerSocket
import kotlin.concurrent.thread
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config as RobolectricConfig

@RunWith(RobolectricTestRunner::class)
@RobolectricConfig(sdk = [35], application = Application::class)
class SyncReconcileTest {
    private lateinit var server: ServerSocket
    private val requests = CopyOnWriteArrayList<String>()
    private val bodies = CopyOnWriteArrayList<String>()
    @Volatile private var onRequest: (() -> Unit)? = null
    private val status = AtomicInteger(200)
    private lateinit var config: Config

    // Minimal one-request-per-connection HTTP stub; the Android test classpath has no JDK server.
    @Before
    fun start() {
        server = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        thread(isDaemon = true) {
            while (!server.isClosed) {
                val socket = runCatching { server.accept() }.getOrNull() ?: break
                socket.use {
                    val input = it.getInputStream().bufferedReader()
                    val line = input.readLine() ?: return@use
                    var length = 0
                    while (true) {
                        val header = input.readLine() ?: break
                        if (header.isEmpty()) break
                        if (header.lowercase().startsWith("content-length:"))
                            length = header.substringAfter(':').trim().toInt()
                    }
                    val chars = CharArray(length)
                    var read = 0
                    while (read < length) {
                        val count = input.read(chars, read, length - read)
                        if (count < 0) break
                        read += count
                    }
                    bodies.add(String(chars))
                    val parts = line.split(' ')
                    requests.add("${parts[0]} ${parts[1]}")
                    onRequest?.invoke()
                    val code = status.get()
                    val body = when {
                        code != 200 -> """{"error":"database_unavailable"}"""
                        parts[1] == "/api/metadata" -> """
                            {"revision":7,"epoch":1,"unchanged":false,
                             "devices":[{"id":"viewer","kind":"ios","name":"Tablet","upload":false,"notify":false,"admin":false}],
                             "sims":[],"contacts":{"10086":"Synthetic issuer"}}
                        """.trimIndent()
                        else -> """{"ok":true}"""
                    }
                    val bytes = body.toByteArray()
                    it.getOutputStream().apply {
                        write(
                            "HTTP/1.1 $code X\r\nContent-Type: application/json\r\nContent-Length: ${bytes.size}\r\nConnection: close\r\n\r\n"
                                .toByteArray()
                        )
                        write(bytes)
                        flush()
                    }
                }
            }
        }
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("hongshu", Context.MODE_PRIVATE).edit().clear().commit()
        config = Config(context)
        config.url = "http://127.0.0.1:${server.localPort}"
        config.deviceId = "device-a"
        context.getSharedPreferences("hongshu", Context.MODE_PRIVATE).edit()
            .putString("cleartext_origin", config.url).commit()
    }

    @After fun stop() = server.close()

    @Test fun metadataWithAnIOSViewerStillUpdatesSharedAliases() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val name = "viewer-metadata-${java.util.UUID.randomUUID()}.db"
        val repo = Repository(context, name)
        val session = org.json.JSONObject(
            """{"metadata_revision":7,"features":["metadata_revision","ios_viewer","read_expected_epoch"],"push_preview_mode":"generic"}"""
        )
        try {
            repo.store.use { store ->
                store.rememberEpoch(1)
                val incoming = org.json.JSONObject().put("id", 1).put("device_id", "source")
                    .put("receiver", "+1234567890").put("sender", "10086")
                    .put("body", "synthetic").put("timestamp", 1)
                store.applySync(org.json.JSONArray().put(incoming), 1, pageEpoch = 1)
                assertTrue(refreshContactSnapshot(repo, session))
                assertEquals(7L, store.contactsRevision())
                assertEquals("Synthetic issuer", store.messages().single().contact)
                assertEquals(listOf("GET /api/metadata"), requests.toList())
            }
        } finally { context.deleteDatabase(name) }
    }

    @Test
    fun hubValueWinsUnlessLocalSwitchIsUnconfirmed() = runBlocking {
        config.upload = true
        config.uploadPatchPending = false // No local pending intent: an administrator's value wins.
        assertFalse(reconcileUploadSwitch(Api(config), config, false))
        assertTrue(requests.isEmpty())

        config.uploadPatchPending = true
        status.set(503)
        assertFalse(reconcileUploadSwitch(Api(config), config, false))
        assertTrue(config.uploadPatchPending)

        status.set(200)
        assertTrue(reconcileUploadSwitch(Api(config), config, false))
        assertFalse(config.uploadPatchPending)
        assertEquals(listOf("PATCH /api/devices/device-a"), requests.distinct())

        config.uploadPatchPending = true
        requests.clear()
        assertTrue(reconcileUploadSwitch(Api(config), config, true))
        assertFalse(config.uploadPatchPending)
        assertTrue(requests.isEmpty())
    }

    @Test
    fun registrationsAreCachedPerDeviceAndRetriedAfterRejection() = runBlocking {
        SimRegistrations(Api(config), config).apply {
            ensure("+8613800000000", "SIM1", 7)
            ensure("+8613800000000", "SIM1", 7)
        }
        assertEquals(1, requests.size)
        val next = SimRegistrations(Api(config), config)
        next.ensure("+8613800000000", "SIM1", 7)
        assertEquals(1, requests.size)
        assertEquals(setOf("+8613800000000"), next.forgetRejected(setOf("+8613800000000", "+1999")))
        next.ensure("+8613800000000", "SIM1", 7)
        assertEquals(2, requests.size)
        // A fresh registration that the hub still rejects is not released again.
        assertTrue(next.forgetRejected(setOf("+8613800000000")).isEmpty())
        config.deviceId = "device-b"
        SimRegistrations(Api(config), config).ensure("+8613800000000", "SIM1", 7)
        assertEquals(3, requests.size)
    }

    @Test fun lateNetworkConfirmationCannotClearRapidToggleIntent() = runBlocking {
        config.upload = true
        val sentVersion = config.uploadVersion
        onRequest = {
            config.upload = false
            config.upload = true
        }
        assertTrue(reconcileUploadSwitch(Api(config), config, false))
        assertTrue(config.uploadVersion > sentVersion)
        assertTrue(config.uploadPatchPending)
        onRequest = null
        assertTrue(reconcileUploadSwitch(Api(config), config, true))
        assertFalse(config.uploadPatchPending)
    }

    @Test
    fun replacementSendsTheWholeSetAndDropsCachedRegistrations() = runBlocking {
        val stale = simRegistrationKey("device-a", "+8613900000000", "SIM2", 8)
        config.registeredSims = setOf(simRegistrationKey("device-a", "+8613800000000", "SIM1", 7), stale)
        SimRegistrations(Api(config), config)
            .replaceAll(listOf(SimMapping(7, 0, "+8613800000000", "SIM1")))
        assertEquals(listOf("PUT /api/sims"), requests.distinct())
        val body = org.json.JSONObject(bodies.single())
        assertEquals(1, body.getJSONArray("sims").length())
        assertEquals("+8613800000000", body.getJSONArray("sims").getJSONObject(0).getString("phone"))
        assertEquals(
            setOf(simRegistrationKey("device-a", "+8613800000000", "SIM1", 7)),
            config.registeredSims,
        )
        // The removed line must not be trusted from the previous cache: the hub deleted it.
        requests.clear()
        SimRegistrations(Api(config), config).ensure("+8613900000000", "SIM2", 8)
        assertEquals(listOf("PUT /api/sims"), requests.distinct())
    }

    @Test
    fun replacementWithNoConfirmedLineClearsTheInventory() = runBlocking {
        SimRegistrations(Api(config), config).replaceAll(emptyList())
        assertEquals(listOf("PUT /api/sims"), requests.distinct())
        assertEquals(0, org.json.JSONObject(bodies.single()).getJSONArray("sims").length())
        assertTrue(config.registeredSims.isEmpty())
    }

    @Test fun onlyConfirmedFullInventorySkipsUntilRecheck() = runBlocking {
        suspend fun refresh() = SimRegistrations(Api(config), config).replaceAll(emptyList())
        status.set(503)
        assertTrue(runCatching { refresh() }.isFailure)
        assertEquals(0L, config.inventoryConfirmedAt)
        status.set(200)
        refresh()
        val afterConfirmation = requests.size
        refresh()
        assertEquals(afterConfirmation, requests.size)
        config.inventoryConfirmedAt -= 7 * 3600_000L
        refresh()
        assertEquals(afterConfirmation + 1, requests.size)
        SimRegistrations(Api(config), config).ensure("+15550101001", "SIM", 7)
        assertEquals(0L, config.inventoryConfirmedAt)
        refresh()
        assertEquals(afterConfirmation + 3, requests.size)
    }

    @Test fun failedReadReceiptIsRetriedWithDisplayedIdAndDoesNotConsumeNewerRead() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val name = "receipt-network-${java.util.UUID.randomUUID()}.db"
        fun message(id: Long) = org.json.JSONObject().put("id", id).put("device_id", "remote")
            .put("receiver", "+1234567890").put("sender", "10086").put("body", "synthetic")
            .put("timestamp", id)
        try {
            Store(context, name).use { s ->
                s.applySync(org.json.JSONArray().put(message(1)).put(message(2)), 2)
                s.markRead("10086", 1)
                status.set(503)
                assertThrows(ApiException::class.java) { runBlocking { uploadReadReceipts(Api(config), s) } }
            }
            Store(context, name).use { s ->
                status.set(200)
                onRequest = { s.markRead("10086", 2) }
                uploadReadReceipts(Api(config), s)
                assertEquals(listOf("10086" to 2L), s.pendingReads())
                onRequest = null
                uploadReadReceipts(Api(config), s)
                assertTrue(s.pendingReads().isEmpty())
                assertEquals(listOf(1L, 1L, 2L), bodies.map { org.json.JSONObject(it).getLong("message_id") })
            }
        } finally { context.deleteDatabase(name) }
    }
}
