package io.hongshu.app

import android.content.Context
import java.io.IOException
import java.net.URI
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONObject

class ApiException(val status: Int, val code: String) : IOException(describeApiError(status, code))

// User-facing text for hub error codes; the raw code stays available on ApiException.
internal fun describeApiError(status: Int, code: String): String =
    when (code) {
        "database_unavailable" -> "中枢数据库暂时不可用，稍后自动重试"
        "upload_disabled" -> "中枢已禁止本机上传，可在网页端设备管理中开启"
        "unauthorized" -> "本机授权已失效，请重新连接中枢"
        "invalid_password" -> "中枢密码不正确"
        "rate_limited" -> "尝试过于频繁，请稍后再试"
        "authentication_busy" -> "中枢正忙于验证密码，请稍后再试"
        "invalid_message" -> "中枢拒绝了格式不符的短信"
        "invalid_batch" -> "上传批次无效，将拆分后重试"
        "invalid_sim" -> "中枢不接受该 SIM 号码格式"
        "epoch_changed" -> "中枢数据已恢复或重置，正在重新同步"
        "cursor_reset" -> "列表已更新，正在重新加载"
        "read_state_changed",
        "analysis_cursor_changed" -> "中枢已读状态有更新，正在重新同步"
        "invalid_cursor",
        "invalid_revision" -> "同步位置已失效，正在重新同步"
        "forbidden",
        "admin_required" -> "没有权限执行此操作"
        "origin_denied",
        "origin_required" -> "中枢拒绝了本机来源，请检查中枢地址"
        "invalid_name" -> "设备名称无效"
        else ->
            when (status) {
                502,
                503,
                504 -> "中枢暂时不可用（$status），稍后自动重试"
                in 300..399 -> "中枢地址发生跳转（$status），请检查是否填写了正确的地址"
                else -> "中枢返回错误 $status（$code）"
            }
    }

// Serialize identity replacement with capture and sync, so a concurrent worker cannot
// send a prior hub's queue or bearer to the newly selected hub.
internal val identityLock = Any()
internal val identityMutex = Mutex()

internal data class LoginIdentity(
    val origin: String,
    val token: String,
    val deviceId: String,
    val name: String,
    val createdAt: Long,
    val notify: Boolean,
)

internal fun validatedLogin(origin: String, response: JSONObject): LoginIdentity {
    val device = response.getJSONObject("device")
    val token = response.get("token") as? String ?: error("中枢返回的凭据无效")
    val id = device.get("id") as? String ?: error("中枢返回的设备身份无效")
    val name = device.get("name") as? String ?: error("中枢返回的设备名称无效")
    val created = device.get("created_at")
    val notify = device.get("notify") as? Boolean ?: error("中枢返回的通知设置无效")
    check(token.isNotEmpty() && token.length <= 4096 && token.all { it.code in 33..126 }) {
        "中枢返回的凭据无效"
    }
    check(id.matches(Regex("[A-Za-z0-9_-]{1,100}"))) { "中枢返回的设备身份无效" }
    check(name.isNotBlank() && name.toByteArray().size <= 100 && !name.contains('\u0000')) {
        "中枢返回的设备名称无效"
    }
    check((created is Int || created is Long) && (created as Number).toLong() > 0) {
        "中枢返回的连接时间无效"
    }
    return LoginIdentity(hubOrigin(origin), token, id, name, (created as Number).toLong(), notify)
}

internal fun hubOrigin(url: String): String {
    val base = URI(url)
    val scheme = base.scheme?.lowercase()
    require(
        (scheme == "http" || scheme == "https") &&
            base.host != null &&
            base.userInfo == null &&
            (base.path.isNullOrEmpty() || base.path == "/") &&
            base.query == null &&
            base.fragment == null
    ) {
        "中枢地址必须使用 HTTP 或 HTTPS，且不能包含路径或凭据"
    }
    val authority = requireNotNull(base.rawAuthority)
    return "$scheme://$authority"
}

internal fun realtimeURL(url: String): String {
    val origin = hubOrigin(url)
    val scheme = if (origin.startsWith("https://")) "wss" else "ws"
    return "$scheme://${URI(origin).rawAuthority}/api/ws"
}

internal suspend fun Call.awaitResponse(): Response = suspendCancellableCoroutine { continuation ->
    continuation.invokeOnCancellation { cancel() }
    object : Callback {
        override fun onFailure(call: Call, e: IOException) {
            if (continuation.isActive) continuation.resumeWithException(e)
        }

        override fun onResponse(call: Call, response: Response) {
            if (continuation.isActive) continuation.resume(response) else response.close()
        }
    }.let { enqueue(it) }
}

/**
 * Unauthenticated reachability check against the hub's /healthz, for the "test connection"
 * button. It only reports whether the address answers; logging in still verifies the password.
 */
internal suspend fun probeHub(url: String, allowCleartext: Boolean = false): String {
    val origin = hubOrigin(url.trim())
    require(origin.startsWith("https://") || allowCleartext) { "请先显式确认此 origin 的 HTTP 明文连接" }
    val request = Request.Builder().url("$origin/healthz").build()
    return try {
        val call = Api.client.newCall(request)
        call.timeout().timeout(15, TimeUnit.SECONDS)
        call.awaitResponse().use { response ->
            when {
                response.isSuccessful -> "中枢可以访问"
                response.code == 503 -> "中枢在线，但数据库暂不可用"
                else -> "地址有响应，但不像鸿枢中枢（HTTP ${response.code}）"
            }
        }
    } catch (e: IOException) {
        "无法连接中枢：${e.message ?: "网络错误"}"
    }
}

class Api(private val config: Config, private val originOverride: String? = null) {
    companion object {
        val client =
            OkHttpClient.Builder()
                .connectTimeout(15, TimeUnit.SECONDS)
                .readTimeout(30, TimeUnit.SECONDS)
                .callTimeout(45, TimeUnit.SECONDS)
                .followRedirects(false)
                .followSslRedirects(false)
                .build()
    }

    fun request(
        path: String,
        method: String = "GET",
        body: JSONObject? = null,
        authorized: Boolean = true,
        timeoutMillis: Long = 45_000L,
    ): JSONObject = runBlocking {
        requestCancellable(path, method, body, authorized, timeoutMillis)
    }

    suspend fun requestCancellable(
        path: String,
        method: String = "GET",
        body: JSONObject? = null,
        authorized: Boolean = true,
        timeoutMillis: Long = 45_000L,
    ): JSONObject {
        val (origin, token) = synchronized(identityLock) {
            check(!authorized || !config.identityChanging) { "身份切换未完成，请重新连接" }
            config.requireOriginAccess(originOverride ?: config.url) to config.token
        }
        val builder = Request.Builder().url(origin + "/api" + path)
        if (authorized) {
            builder.header("Authorization", "Bearer $token")
            builder.header("Cookie", "hongshu=$token")
        } else {
            builder.header("Origin", origin)
        }
        builder.method(
            method,
            if (method == "GET" || method == "DELETE") null
            else (body ?: JSONObject()).toString().toRequestBody("application/json; charset=utf-8".toMediaType()),
        )
        val call = client.newCall(builder.build())
        call.timeout().timeout(
            if ((config.lowSpeed || loadingNetwork.slow) && timeoutMillis == 45_000L) 60_000L else timeoutMillis,
            TimeUnit.MILLISECONDS,
        )
        val started = System.nanoTime()
        try {
            call.awaitResponse().use { response ->
                val json = try {
                    JSONObject(response.body?.string() ?: "{}")
                } catch (_: Exception) {
                    JSONObject()
                }
                if (!response.isSuccessful) {
                    synchronized(identityLock) {
                        if (response.code == 401 && authorized && config.token == token && config.url == origin) {
                            config.token = ""
                            config.status = "授权已撤销，请重新连接"
                        }
                    }
                    throw ApiException(response.code, json.optString("error", "network_error"))
                }
                return json
            }
        } finally {
            loadingNetwork.observe(TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started))
        }
    }
}

class Repository(val context: Context, databaseName: String = "hongshu.db") {
    val config = Config(context)
    val store = Store(context, databaseName)
    val api = Api(config)

    suspend fun saveConnection(url: String, password: String, name: String, allowCleartext: Boolean = false) {
        identityMutex.withLock {
            withContext(Dispatchers.IO) {
                val origin = config.requireOriginAccess(url.trim(), allowCleartext)
                val savedName = name.trim()
                check(
                    savedName.isNotEmpty() &&
                        savedName.toByteArray().size <= 100 &&
                        !savedName.contains('\u0000')
                ) { "请输入有效设备名称（最多 100 字节）" }
                if (config.token.isNotEmpty() && origin == config.url && password.isEmpty()) {
                    api.requestCancellable(
                        "/devices/${config.deviceId}",
                        "PATCH",
                        JSONObject().put("name", savedName),
                    )
                    config.deviceName = savedName
                } else {
                    check(password.isNotEmpty()) { "首次连接或更换中枢时请填写中枢密码" }
                    loginUnlocked(origin, password, savedName, allowCleartext)
                }
                syncNow(context)
            }
        }
    }

    suspend fun login(url: String, password: String, name: String, allowCleartext: Boolean = false) {
        identityMutex.withLock {
            withContext(Dispatchers.IO) { loginUnlocked(url, password, name, allowCleartext) }
        }
    }

    private suspend fun loginUnlocked(url: String, password: String, name: String, allowCleartext: Boolean) {
        val oldUrl = config.url
        check(oldUrl.isEmpty() || oldUrl == url.trimEnd('/') || (store.pendingCount() == 0 && store.broadcastQueueCount() == 0)) {
            "旧中枢尚有未上传短信，不能更换中枢以免泄露内容；可在“未上传到中枢的短信”中上传或放弃这些记录"
        }
        val newUrl = config.requireOriginAccess(url, allowCleartext)
        val r = Api(config, newUrl).requestCancellable(
            "/login", "POST",
            JSONObject().put("password", password).put("name", name.trim()).put("kind", "android"),
            false,
        )
        val identity = validatedLogin(newUrl, r)
        val encryptedToken = config.encryptToken(identity.token)
        synchronized(identityLock) {
            check(oldUrl.isEmpty() || oldUrl == newUrl || (store.pendingCount() == 0 && store.broadcastQueueCount() == 0)) {
                "连接期间采集了尚未上传的短信，不能更换中枢"
            }
            // Re-authorizing the same hub keeps local capture on. A different hub always starts off.
            val keepUpload = oldUrl == newUrl && config.upload
            config.beginIdentityChange()
            store.resetForNewIdentity(
                connectedAt = identity.createdAt,
                clearCaptures = oldUrl.isNotEmpty() && oldUrl != newUrl,
            )
            config.completeIdentity(identity, encryptedToken, keepUpload)
        }
    }
}
