package io.hongshu.app

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony

internal data class IncomingSms(
    val sender: String,
    val body: String,
    val timestamp: Long,
    val subscription: Int,
    val slot: Int,
    val networkTime: Long? = null,
)

// Replaces an implausible network time with the receive time, keeping the original as the
// redelivery identity.
internal fun IncomingSms.withReceiveTime(receivedAt: Long): IncomingSms {
    val effective = effectiveSmsTime(timestamp, receivedAt)
    return if (effective == timestamp) this else copy(timestamp = effective, networkTime = timestamp)
}

internal fun parseIncomingSms(intent: Intent): IncomingSms? {
    val parts = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return null
    if (parts.isEmpty()) return null
    fun hint(keys: List<String>): Int =
        keys.firstNotNullOfOrNull { key ->
            if (intent.hasExtra(key)) intent.getIntExtra(key, -1).takeIf { it >= 0 } else null
        } ?: -1
    val first = parts.first()
    return IncomingSms(
        first.displayOriginatingAddress ?: first.originatingAddress ?: "未知发件人",
        combineParts(parts.map { it.messageBody ?: "" }),
        first.timestampMillis,
        // Framework extras first (SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX /
        // EXTRA_SLOT_INDEX), then the legacy and vendor spellings.
        hint(
            listOf(
                "android.telephony.extra.SUBSCRIPTION_INDEX",
                "subscription",
                "subscription_id",
                "sub_id",
            )
        ),
        hint(listOf("android.telephony.extra.SLOT_INDEX", "slot", "slot_id", "simSlot")),
    )
}

// A broadcast is not redelivered, so a transient lock must not turn into a lost SMS.
internal fun <T> retryLockedDatabase(attempts: Int = 3, block: () -> T): T {
    var attempt = 0
    while (true) {
        try {
            return block()
        } catch (e: android.database.sqlite.SQLiteDatabaseLockedException) {
            if (++attempt >= attempts) throw e
            Thread.sleep(200L * attempt)
        }
    }
}

// Shared by the receiver and device tests. Never queries the SMS provider or SIM service.
internal fun persistIncomingSms(
    context: Context,
    message: IncomingSms,
    generation: Long,
    receivedAt: Long,
    databaseName: String = "hongshu.db",
): Boolean =
    synchronized(identityLock) {
        val config = Config(context)
        if (
            !config.upload ||
                config.captureGeneration != generation ||
                !hasPermission(context, Manifest.permission.RECEIVE_SMS)
        )
            return@synchronized false
        retryLockedDatabase {
            Store(context, databaseName).use { store ->
                store.queueRealtime(
                    SmsRecord(
                        store.realtimeReceiver(message.subscription),
                        message.sender,
                        message.body,
                        message.timestamp,
                        message.subscription,
                        networkTime = message.networkTime,
                    ),
                    message.slot,
                    receivedAt,
                )
            }
        }
        config.captureFailure = CaptureFailure.NONE
        true
    }

internal suspend fun saveAndScheduleIncomingSms(
    context: Context,
    message: IncomingSms,
    generation: Long,
    receivedAt: Long,
    databaseName: String = "hongshu.db",
    enqueue: suspend () -> Unit = { requestCapture(context).await() },
) {
    fun failure(value: CaptureFailure) =
        synchronized(identityLock) {
            if (Config(context).captureGeneration == generation)
                Config(context).captureFailure = value
        }
    val saved =
        try {
            persistIncomingSms(context, message, generation, receivedAt, databaseName)
        } catch (_: Exception) {
            failure(CaptureFailure.STORAGE)
            return
        }
    if (!saved) return
    try {
        enqueue()
    } catch (_: Exception) {
        // The SMS is already durable. A scheduling failure must not report lost storage.
        failure(CaptureFailure.SCHEDULING)
    }
}

internal data class BroadcastStats(val count: Int = 0, val failed: Int = 0, val oldest: Long = 0)
internal data class BroadcastDrain(val completed: Int = 0, val remaining: BroadcastStats = BroadcastStats()) {
    val more get() = remaining.count > remaining.failed
    val retry get() = remaining.failed > 0
}

// Fence this page across pauses and rebinds. Already accepted records remain
// durable across a pause, like outbox rows. A different hub cannot inherit them.
internal fun drainIncomingSms(context: Context, databaseName: String = "hongshu.db"): BroadcastDrain {
    val config = Config(context)
    val generation = config.captureGeneration
    fun allowed() = config.upload && config.captureGeneration == generation &&
        hasPermission(context, Manifest.permission.RECEIVE_SMS)
    if (!allowed()) return BroadcastDrain()
    Store(context, databaseName).use { store ->
        var completed = 0
        for (id in store.broadcastPage()) {
            synchronized(identityLock) {
                if (!allowed()) return BroadcastDrain(completed)
                try {
                    if (store.consumeBroadcast(id)) completed++
                } catch (_: Exception) {
                    // The transaction rolled back. Rotate this row behind fresh work.
                    store.retryBroadcast(id)
                }
            }
        }
        return BroadcastDrain(completed, store.broadcastStats())
    }
}

class SmsReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        val app = context.applicationContext
        val receivedAt = System.currentTimeMillis()
        Config(app).noteReceivedBroadcast(receivedAt)
        val generation = synchronized(identityLock) {
            val config = Config(app)
            if (!config.upload || !hasPermission(app, Manifest.permission.RECEIVE_SMS)) return
            config.captureGeneration
        }
        val message = try {
            (parseIncomingSms(intent) ?: error("Empty SMS broadcast")).withReceiveTime(receivedAt)
        } catch (_: Exception) {
            synchronized(identityLock) {
                if (Config(app).captureGeneration == generation) Config(app).captureFailure = CaptureFailure.PARSE
            }
            return
        }
        try {
            val accepted = retryLockedDatabase {
                synchronized(identityLock) {
                    val config = Config(app)
                    if (!config.upload || config.captureGeneration != generation ||
                        !hasPermission(app, Manifest.permission.RECEIVE_SMS)) return@synchronized false
                    Store(app).use { it.enqueueBroadcast(message, generation, receivedAt) }
                    config.captureFailure = CaptureFailure.NONE
                    true
                }
            }
            if (!accepted) return
        } catch (_: Exception) {
            Config(app).captureFailure = CaptureFailure.STORAGE
            return
        }
        // The row is durable before return. Hold the receiver only for scheduling.
        val pending = goAsync()
        // A stuck scheduler must not hold the receiver past its execution budget.
        val handler = android.os.Handler(android.os.Looper.getMainLooper())
        val finished = java.util.concurrent.atomic.AtomicBoolean()
        val finish = Runnable { if (finished.compareAndSet(false, true)) pending?.finish() }
        handler.postDelayed(finish, 5_000)
        requestCapture(app).invokeOnCompletion { error ->
            if (error != null && Config(app).captureGeneration == generation)
                Config(app).captureFailure = CaptureFailure.SCHEDULING
            handler.removeCallbacks(finish)
            finish.run()
        }
    }
}
