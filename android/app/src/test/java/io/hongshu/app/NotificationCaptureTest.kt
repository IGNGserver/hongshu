package io.hongshu.app

import android.app.Application
import android.content.Context
import android.provider.Settings
import androidx.test.core.app.ApplicationProvider
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config as RobolectricConfig
import org.robolectric.annotation.SQLiteMode

// Synthetic notifications only. Proves parsing, consent boundary and cross-source dedup;
// it cannot prove what a given ROM's Messages app puts into its notifications.
@RunWith(RobolectricTestRunner::class)
@RobolectricConfig(sdk = [35], application = Application::class)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NotificationCaptureTest {
    private val packages = setOf("com.android.mms")
    private val t = 1_700_000_000_000

    private fun snapshot(
        packageName: String = "com.android.mms",
        title: String? = "10086",
        text: String? = "合成验证码 123456",
        lines: List<NotificationLine> = emptyList(),
        summary: Boolean = false,
        whenTime: Long = t,
    ) =
        NotificationSnapshot(
            packageName,
            summary,
            false,
            title,
            text,
            null,
            null,
            lines,
            t + 500,
            whenTime,
            "synthetic-conversation",
        )

    @Test
    fun onlySmsAppNotificationsAfterConsentAreParsed() {
        val parsed = parseSmsNotification(snapshot(), packages, t).single()
        assertEquals("10086", parsed.sender)
        assertEquals("合成验证码 123456", parsed.body)
        assertEquals(t, parsed.timestamp)
        assertTrue(parsed.identity.isNotEmpty())
        assertTrue(parsed.uncertain)
        assertTrue(
            parseSmsNotification(snapshot(packageName = "com.tencent.mm"), packages, 0).isEmpty()
        )
        assertTrue(parseSmsNotification(snapshot(), packages, t + 1).isEmpty())
        assertTrue(parseSmsNotification(snapshot(summary = true), packages, 0).isEmpty())
        assertTrue(parseSmsNotification(snapshot(text = "3条新信息"), packages, 0).isEmpty())
        assertTrue(parseSmsNotification(snapshot(text = "2 new messages"), packages, 0).isEmpty())
        assertTrue(parseSmsNotification(snapshot(title = " "), packages, 0).isEmpty())
    }

    @Test fun futureClockCannotExtendHoldOrChangeReplayIdentity() {
        val future = t + 86_400_000
        val plain = snapshot(text = "ordinary letter", whenTime = future)
        val lines = plain.copy(lines = listOf(NotificationLine("synthetic", "ordinary letter", future)))
        for (input in listOf(plain, lines)) {
            val first = parseSmsNotification(input, packages, t).single()
            assertEquals(input.postTime, first.timestamp)
            val repeat = parseSmsNotification(input.copy(postTime = t + 4000), packages, t).single()
            assertEquals(first.identity, repeat.identity)
        }
        assertTrue(parseSmsNotification(plain.copy(whenTime = t - 1), packages, t).isEmpty())
    }

    @Test
    fun messagingStyleSkipsOwnRepliesAndOldLines() {
        val parsed =
            parseSmsNotification(
                snapshot(
                    lines =
                        listOf(
                            NotificationLine("95588", "旧消息", t - 1),
                            NotificationLine(null, "我的回复", t + 1),
                            NotificationLine("95588", "合成新消息", t + 2),
                        )
                ),
                packages,
                t,
            )
        assertEquals(1, parsed.size)
        assertEquals("95588", parsed.single().sender)
        assertEquals("合成新消息", parsed.single().body)
        assertEquals(t + 2, parsed.single().timestamp)
        assertFalse(parsed.single().uncertain)
    }

    @Test
    fun numericTitlesAreNormalizedWithoutContactsPermission() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        assertEquals("+8610086", notificationSender(context, "+86 100-86"))
        assertEquals("张三", notificationSender(context, "张三"))
    }

    @Test
    fun listenerSettingsFallBackToAppDetails() {
        val intents = notificationListenerIntents(ApplicationProvider.getApplicationContext())
        assertEquals(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS, intents.first().action)
        assertEquals(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, intents.last().action)
    }

    private fun store(test: (Context, String) -> Unit) {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val name = "notification-${UUID.randomUUID()}.db"
        try {
            test(context, name)
        } finally {
            context.deleteDatabase(name)
        }
    }

    @Test
    fun laterBroadcastUpgradesTheQueuedNotificationRow() = store { context, name ->
        Store(context, name).use { s ->
            assertTrue(s.queueNotification(SmsRecord("", "10086", "合成正文", t, -1)))
            assertFalse(s.queue(SmsRecord("+8613800000000", "10086", "合成正文", t + 30_000, 7), 0))
            assertEquals(1, s.pendingCount())
            val row = s.localPending().single()
            assertEquals("10086", row.sender)
            assertEquals(7, row.subscriptionId)
            assertEquals("+8613800000000", row.receiver)
            // The provider row for the same message attaches too, still without a second upload.
            assertFalse(
                s.captureProvider(41, SmsRecord("+8613800000000", "10086", "合成正文", t + 31_000, 7))
            )
            assertEquals(1, s.pendingCount())
        }
    }

    @Test
    fun identicalBodiesFromDifferentSendersOrKnownSimsAreIndependent() = store { context, name ->
        Store(context, name).use { s ->
            val message = SmsRecord("+1234567890", "10086", "synthetic identical", t, 7)
            assertTrue(s.queueNotification(message))
            assertTrue(s.queueNotification(message.copy(sender = "95588")))
            assertTrue(
                s.queueNotification(message.copy(receiver = "+9876543210", subscriptionId = 8))
            )
            assertTrue(s.queue(message.copy(sender = "张三")))
            assertTrue(s.queue(message.copy(receiver = "+1111111111", subscriptionId = 9)))
            assertEquals(5, s.pendingCount())
        }
    }

    @Test
    fun contactTitleWithoutSenderEvidenceDoesNotConsumeABroadcast() = store { context, name ->
        Store(context, name).use { s ->
            val message = SmsRecord("", "张三", "synthetic identical", t, -1)
            assertTrue(s.queueNotification(message))
            assertTrue(
                s.queue(
                    message.copy(receiver = "+1234567890", sender = "10086", subscriptionId = 7)
                )
            )
            assertEquals(2, s.pendingCount())
        }
    }

    @Test
    fun ambiguousCrossSourceCandidatesAreNotGuessedInEitherArrivalOrder() = store { context, name ->
        Store(context, name).use { s ->
            val message = SmsRecord("+1234567890", "10086", "synthetic ambiguous", t, 7)
            s.queueNotification(message)
            s.queueNotification(message.copy(receiver = "+9876543210", subscriptionId = 8))
            assertTrue(s.queue(message.copy(receiver = "", subscriptionId = -1)))
            val other = message.copy(body = "synthetic reverse")
            s.queue(other)
            s.queue(other.copy(receiver = "+9876543210", subscriptionId = 8))
            assertTrue(s.queueNotification(other.copy(receiver = "", subscriptionId = -1)))
            assertEquals(6, s.pendingCount())
        }
    }

    @Test
    fun lateUnknownProviderCannotEraseKnownSimFromNotification() = store { context, name ->
        Store(context, name).use { s ->
            val message = SmsRecord("+1234567890", "10086", "synthetic identity", t, 7)
            s.queueNotification(message)
            assertFalse(s.captureProvider(42, message.copy(receiver = "", subscriptionId = -1)))
            assertEquals(7, s.localPending().single().subscriptionId)
            assertEquals(message.receiver, s.localPending().single().receiver)
        }
    }

    @Test
    fun notificationNeverDuplicatesCapturedOrRepostedMessages() = store { context, name ->
        Store(context, name).use { s ->
            assertTrue(s.queue(SmsRecord("+8613800000000", "10086", "合成正文", t, 7), 0))
            assertFalse(s.queueNotification(SmsRecord("", "10086", "合成正文", t + 2_000, -1)))
            assertTrue(s.queueNotification(SmsRecord("", "95588", "另一条", t, -1)))
            assertFalse(s.queueNotification(SmsRecord("", "95588", "另一条", t, -1)))
            // Distinct message times inside the match window must not collapse.
            assertTrue(s.queueNotification(SmsRecord("", "95588", "另一条", t + 5_000, -1)))
            // Same text far apart is a genuinely new message.
            assertTrue(s.queueNotification(SmsRecord("", "95588", "另一条", t + 10 * 60_000, -1)))
            assertEquals(4, s.pendingCount())
        }
    }

    @Test
    fun brandNotificationPairsWithNumericSmsWhenBodyNamesTheBrand() = store { context, name ->
        Store(context, name).use { s ->
            val body = "Google 验证码为 123456"
            assertTrue(s.queueNotification(SmsRecord("", "Google", body, t, -1)))
            assertFalse(
                s.queue(
                    SmsRecord(
                        "+8613800000000",
                        "106812345678",
                        body,
                        t + 30_000,
                        7,
                    )
                )
            )
            assertEquals(1, s.pendingCount())
            assertEquals("106812345678", s.localPending().single().sender)
            assertEquals("+8613800000000", s.localPending().single().receiver)
        }
    }

    @Test
    fun brandNotificationDoesNotGuessBetweenTwoCompatibleCandidates() = store { context, name ->
        Store(context, name).use { s ->
            val body = "Google 验证码为 654321"
            assertTrue(s.queue(SmsRecord("+8613800000000", "106812345678", body, t, 7)))
            assertTrue(s.queue(SmsRecord("+8613900000000", "106812345678", body, t, 8)))
            assertTrue(s.queueNotification(SmsRecord("", "Google", body, t, -1)))
            assertEquals(3, s.pendingCount())
            assertEquals(0, s.reconcileNotificationCaptures())
        }
    }

    @Test
    fun differentBrandTitlesWithTheSameBodyRemainIndependent() = store { context, name ->
        Store(context, name).use { s ->
            val body = "Google 验证码为 789012"
            assertTrue(s.queueNotification(SmsRecord("", "Google", body, t, -1)))
            assertTrue(s.queueNotification(SmsRecord("", "Amazon", body, t + 5_000, -1)))
            assertEquals(2, s.pendingCount())
        }
    }

    @Test
    fun persistenceHonorsSwitchesAndCaptureGeneration() = store { context, name ->
        val config = Config(context)
        val message = listOf(SmsNotification("10086", "合成正文", System.currentTimeMillis() + 1000))
        config.upload = false
        assertEquals(0, persistNotificationSms(context, message, config.captureGeneration, name, config.notificationGeneration))
        config.upload = true
        assertEquals(0, persistNotificationSms(context, message, config.captureGeneration, name, config.notificationGeneration))
        config.notificationCapture = true
        assertTrue(config.notificationSince > 0)
        assertEquals(
            0,
            persistNotificationSms(context, message, config.captureGeneration - 1, name, config.notificationGeneration),
        )
        assertEquals(1, persistNotificationSms(context, message, config.captureGeneration, name, config.notificationGeneration))
        config.notificationCapture = false
        assertEquals(0L, config.notificationSince)
    }

    @Test
    fun inboxChangesOnlyScanWhenAProviderPathIsEnabled() {
        assertFalse(inboxChangeTriggersScan(upload = false, recovery = true, history = true))
        assertFalse(inboxChangeTriggersScan(upload = true, recovery = false, history = false))
        assertTrue(inboxChangeTriggersScan(upload = true, recovery = true, history = false))
        assertTrue(inboxChangeTriggersScan(upload = true, recovery = false, history = true))
    }

    @Test
    fun delayedNotificationCannotCrossDisableAndReenableBoundary() = store { context, name ->
        val config = Config(context)
        config.upload = true
        config.notificationCapture = true
        val captureGeneration = config.captureGeneration
        val oldGeneration = config.notificationGeneration
        // Even a timestamp after the new consent boundary must not bypass the generation check.
        val delayed = listOf(SmsNotification("10086", "delayed synthetic", System.currentTimeMillis() + 1000))
        config.notificationCapture = false
        config.notificationCapture = true
        assertEquals(0, persistNotificationSms(context, delayed, captureGeneration, name, oldGeneration))
        assertEquals(0, persistNotificationSms(context,
            listOf(SmsNotification("10086", "old synthetic", config.notificationSince - 1)),
            captureGeneration, name, config.notificationGeneration))
        assertEquals(1, persistNotificationSms(context, delayed, captureGeneration, name, config.notificationGeneration))
    }

    // Real-device samples (2026-10-18, HyperOS Messages): the system placeholder for the
    // Messages foreground service, and a per-sender summary of three different SMS.
    @Test
    fun serviceAndSystemNotificationsFromSmsAppsAreIgnored() {
        val placeholder = snapshot(title = "短信正在运行", text = "点按即可了解详情或停止应用")
        assertEquals(NotificationClass.IGNORED, classifySmsNotification(placeholder, packages))
        assertTrue(parseSmsNotification(placeholder, packages, 0).isEmpty())
        assertEquals(NotificationClass.IGNORED,
            classifySmsNotification(snapshot().copy(foregroundService = true), packages))
        assertEquals(NotificationClass.IGNORED,
            classifySmsNotification(snapshot().copy(category = "service"), packages))
        assertEquals(NotificationClass.IGNORED,
            classifySmsNotification(snapshot(title = "Messages is running", text = "Tap for more information or to stop the app"), packages))
        assertEquals(NotificationClass.MESSAGES,
            classifySmsNotification(snapshot().copy(category = "msg"), packages))
    }

    @Test
    fun perSenderSummariesAreAggregatesNotMessages() {
        val folded = snapshot(title = "106900000000", text = "[3条]【天中驿城，驻马店欢迎您】合成正文")
        assertEquals(NotificationClass.AGGREGATE, classifySmsNotification(folded, packages))
        assertTrue(parseSmsNotification(folded, packages, 0).isEmpty())
        for (title in listOf("106900000000 (3条)", "银行（2条新信息）", "Bank (3 messages)"))
            assertEquals(title, NotificationClass.AGGREGATE,
                classifySmsNotification(snapshot(title = title, text = "合成正文"), packages))
        assertEquals(NotificationClass.AGGREGATE, classifySmsNotification(snapshot(summary = true), packages))
        // A brand signature in 【】 or a number inside the text is an ordinary message.
        for (text in listOf("【天中驿城，驻马店欢迎您】合成正文", "您有(3)个包裹待取", "验证码 123456，3条规则"))
            assertEquals(text, NotificationClass.MESSAGES,
                classifySmsNotification(snapshot(text = text), packages))
    }

    @Test
    fun upgradePurgesOnlyUnpairedNotificationNoise() = store { context, name ->
        Store(context, name).use { s ->
            assertTrue(s.queueNotification(SmsRecord("", "短信正在运行", "点按即可了解详情或停止应用", t, -1)))
            assertTrue(s.queueNotification(SmsRecord("", "106900000000", "[3条]【天中驿城】合成正文", t + 1, -1)))
            assertTrue(s.queueNotification(SmsRecord("", "10086", "合成正文", t + 2, -1)))
            // Paired with a real SMS: the broadcast proves it is a message, keep it.
            assertTrue(s.queueNotification(SmsRecord("", "10010", "[2条]合成正文", t + 3, -1)))
            assertFalse(s.queue(SmsRecord("+8613800000000", "10010", "[2条]合成正文", t + 4, 7), 0))
            assertEquals(4, s.pendingCount())
            assertEquals(2, s.purgeNotificationNoise(s.writableDatabase))
            assertEquals(listOf("10010", "10086"), s.localPending().map { it.sender }.sorted())
            assertEquals(0, s.purgeNotificationNoise(s.writableDatabase))
        }
    }

    @Test
    fun notificationFallbackLinksRecoveryOncePerConsent() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        val config = Config(context)
        config.upload = true
        config.notificationCapture = true
        // The inbox read needs READ_SMS; without it nothing is linked or recorded.
        assertFalse(linkRecoveryToNotificationCapture(context))
        assertFalse(config.recoveryEnabled)
        org.robolectric.Shadows.shadowOf(context).grantPermissions(android.Manifest.permission.READ_SMS)
        assertTrue(linkRecoveryToNotificationCapture(context))
        assertTrue(config.recoveryEnabled)
        // A later explicit "off" by the user stands.
        config.recoveryEnabled = false
        assertFalse(linkRecoveryToNotificationCapture(context))
        assertFalse(config.recoveryEnabled)
        // A new consent links again.
        config.notificationCapture = false
        config.notificationCapture = true
        assertTrue(linkRecoveryToNotificationCapture(context))
        assertTrue(config.recoveryEnabled)
    }
}
