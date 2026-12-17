package io.hongshu.app

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Independent latest observations. The hub and the phone have separate clocks.
// Never retain a message, address, identifier or server error in this snapshot.
internal data class DeliverySnapshot(
    val pending: PendingCounts = PendingCounts(),
    val broadcasts: BroadcastStats = BroadcastStats(),
    val processed: Long = 0,
    val attempt: Long = 0,
    val failure: Long = 0,
    val received: Long = 0,
    val committed: Long = 0,
    val ack: Long = 0,
) {
    fun broadcastSummary(): String = with(broadcasts) {
        if (count == 0) "没有待处理广播"
        else "待处理 $count 条，失败 $failed 条，最早 ${formatTimestamp(oldest)}"
    }

    fun timings(): String {
        val format = SimpleDateFormat("MM-dd HH:mm:ss.SSS", Locale.ROOT)
        fun stamp(time: Long) = if (time > 0) format.format(Date(time)) else "暂无"
        return "本机处理 ${stamp(processed)} · 尝试上传 ${stamp(attempt)} · 未恢复失败 ${stamp(failure)}\n" +
            "中枢接收 ${stamp(received)} · 提交 ${stamp(committed)}（中枢时钟）\n" +
            "本机确认送达中枢 ${stamp(ack)} · 网页显示请在浏览器检查"
    }

    fun status(upload: Boolean, allowed: Boolean, receive: Boolean, capture: CaptureFailure): String =
        with(pending) {
            when {
                !upload -> "本机上传已暂停"
                capture == CaptureFailure.STORAGE -> "广播保存失败"
                capture == CaptureFailure.PARSE -> "广播解析失败"
                staged > 0 && !receive -> "广播等待接收权限"
                broadcasts.failed > 0 -> "广播处理失败，等待重试"
                !allowed -> "中枢已禁止本机上传"
                ready > 0 && failure > 0 -> "上传失败，等待重试"
                staged > 0 -> "广播待处理"
                invalid + needsSim + collisions + awaitingHub > 0 -> "有短信需处理"
                ready > 0 -> "等待上传"
                held > 0 -> "等待短信配对"
                ignored > 0 -> "有已忽略短信"
                ack > 0 -> "最近已确认送达中枢"
                else -> ""
            }.let { if (total > 0) "$it · 未交付 $total 条" else it }
        }
}
