package io.hongshu.app

import android.Manifest
import android.app.Application
import androidx.test.core.app.ApplicationProvider
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.SQLiteMode
import org.robolectric.annotation.Config as RobolectricConfig

@RunWith(RobolectricTestRunner::class)
@RobolectricConfig(sdk = [28, 35], application = Application::class)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class BroadcastDeliveryTest {
    private val app = ApplicationProvider.getApplicationContext<Application>()
    private val name = "delivery-${UUID.randomUUID()}.db"
    private val store = Store(app, name)
    private val config = Config(app)
    private val at = System.currentTimeMillis()

    @Before fun setup() {
        app.getSharedPreferences("hongshu", 0).edit().clear().commit()
        shadowOf(app).grantPermissions(Manifest.permission.RECEIVE_SMS)
        config.upload = true
        config.automaticSim = false
        store.saveSim(SimMapping(7, 0, "+15550101001", "SIM"))
    }

    @After fun close() {
        store.close()
        app.deleteDatabase(name)
    }

    private fun stage(n: Int) = store.enqueueBroadcast(
        IncomingSms("synthetic", "ordinary parcel $n", at + n, 7, 0),
        config.captureGeneration, at + n,
    )

    @Test fun failedDeleteRollsBackCaptureAndOtherPagesAdvance() {
        val bad = stage(0)
        repeat(52) { stage(it + 1) }
        val db = store.writableDatabase
        db.execSQL("""CREATE TRIGGER broken BEFORE DELETE ON broadcast_inbox WHEN OLD.id=$bad
            BEGIN SELECT RAISE(ABORT,'fixture'); END""")
        val first = drainIncomingSms(app, name)
        assertTrue(first.more)
        assertEquals(49, first.completed)
        assertEquals(49, store.pendingCount())
        assertTrue(store.pending().any { it.second.timestamp == at + 52 })
        val second = drainIncomingSms(app, name)
        assertFalse(second.more)
        assertTrue(second.retry)
        assertEquals(52, store.pendingCount())
        val snapshot = store.deliverySnapshot()
        assertEquals(53, snapshot.pending.total)
        assertEquals(1, snapshot.broadcasts.failed)
        assertTrue(snapshot.status(true, true, true, CaptureFailure.NONE).contains("处理失败"))
        db.execSQL("DROP TRIGGER broken")
        assertEquals(1, drainIncomingSms(app, name).completed)
        assertEquals(0, store.broadcastQueueCount())
        assertEquals(53, store.pendingCount())
    }

    @Test fun pauseAndPermissionLossKeepStagedDataAndConcurrentConsumersDeduplicate() {
        stage(1)
        stage(1)
        config.upload = false
        assertEquals(0, drainIncomingSms(app, name).completed)
        config.upload = true
        shadowOf(app).denyPermissions(Manifest.permission.RECEIVE_SMS)
        assertEquals(0, drainIncomingSms(app, name).completed)
        assertEquals(2, store.deliverySnapshot().pending.staged)
        shadowOf(app).grantPermissions(Manifest.permission.RECEIVE_SMS)
        val start = CountDownLatch(1)
        val tasks = List(2) { FutureTask { start.await(); drainIncomingSms(app, name).completed } }
        tasks.forEach { Thread(it).start() }
        start.countDown()
        assertEquals(2, tasks.sumOf { it.get() })
        assertEquals(0, store.broadcastQueueCount())
        assertEquals(1, store.pendingCount())
    }

    @Test fun onlyValidAckCanReplaceFailureWithHubConfirmation() = runBlocking {
        stage(1)
        drainIncomingSms(app, name)
        val api = Api(config)
        val pending = store.pending()
        assertTrue(runCatching { uploadPending(api, store, pending) { JSONObject() } }.isFailure)
        val failed = store.deliverySnapshot()
        assertTrue(failed.status(true, true, true, CaptureFailure.NONE).contains("上传失败"))
        assertEquals(0L, failed.ack)
        uploadPending(api, store, pending) {
            JSONObject().put("acks", JSONArray().put(JSONObject().put("id", 1).put("duplicate", true)))
                .put("received_at", 1500).put("committed_at", 1700)
        }
        val done = store.deliverySnapshot()
        assertTrue(done.ack > 0 && done.attempt > 0 && done.processed > 0)
        assertEquals(0L, done.failure)
        assertEquals(200L, done.committed - done.received)
        assertTrue(done.status(true, true, true, CaptureFailure.NONE).contains("送达中枢"))
        assertFalse(done.timings().contains("ordinary"))
        assertFalse(done.toString().contains("synthetic"))
    }
}
