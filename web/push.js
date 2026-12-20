const notificationText = (value, fallback, max) =>
  typeof value === "string" && value.trim() && value.length <= max ? value : fallback;
const notificationPath = value =>
  typeof value === "string" && value.startsWith("/") && !value.startsWith("//") ? value : "/";
const decodeKey = key =>
  Uint8Array.from(atob(key.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
self.addEventListener("push", (e) => {
  let payload = {};
  try { payload = e.data?.json() ?? {}; } catch { /* generic notification below */ }
  // Old workers can render the new minimal payload. New workers require
  // explicit opt-in before using even one field from a rich/legacy message.
  const isTest = payload.tag === "hongshu-test";
  const detailed = !isTest && payload.push_preview_mode === "detailed";
  let title = "鸿枢";
  const options = {
    body: isTest ? "测试通知已送达" : "有新短信",
    tag: isTest ? "hongshu-test" : "hongshu-new",
    icon: "/icon-192.png",
    data: { url: "/" },
  };
  if (detailed) {
    title = notificationText(payload.title, title, 100);
    options.body = notificationText(payload.body, "有新短信，打开应用查看", 200);
    options.tag = notificationText(payload.tag, options.tag, 100);
    options.renotify = Boolean(payload.renotify);
    options.badge = "/icon-192.png";
    const otp = notificationText(payload.otp, "", 32);
    options.data = {
      push_preview_mode: "detailed",
      url: notificationPath(payload.url),
      sender: notificationText(payload.sender, "", 120),
      otp,
      messageId: Number.isInteger(payload.message_id) && payload.message_id > 0 ? payload.message_id : 0,
      body: options.body,
    };
    if (otp) options.actions = [{ action: "copy", title: `复制 ${otp}` }];
  }
  const notify = self.registration.showNotification(title, options);
  // Push is an independent change hint when an open page's socket has gone stale.
  // Never fetch or persist SMS content in the service worker.
  const refresh = !isTest ? self.clients
    .matchAll({ type: "window", includeUncontrolled: true })
    .then(clients => {
      for (const client of clients) {
        try { client.postMessage({ type: "MESSAGES_CHANGED" }); } catch { /* closed client */ }
      }
    }).catch(() => {}) : Promise.resolve();
  const badge = Promise.resolve().then(() => {
    if (isTest) return;
    if (detailed && typeof payload.unread_count === "number" && payload.unread_count > 0) {
      return self.navigator?.setAppBadge?.(payload.unread_count);
    }
    return self.navigator?.clearAppBadge?.();
  }).catch(() => {});
  e.waitUntil(Promise.all([notify, refresh, badge]));
});
self.addEventListener("notificationclick", (e) => {
  const detailed = e.notification.data?.push_preview_mode === "detailed";
  const data = detailed ? e.notification.data : {};
  const action = e.action || "";
  e.notification.close();
  let candidate;
  try {
    candidate = new URL(notificationPath(data.url), self.location.origin);
    if (candidate.origin !== self.location.origin) candidate = new URL("/", self.location.origin);
  } catch {
    candidate = new URL("/", self.location.origin);
  }
  const target = candidate.pathname + candidate.search + candidate.hash;
  e.waitUntil((async () => {
    const windows = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const client of windows) {
      try {
        const clientUrl = new URL(client.url);
        if (clientUrl.origin !== self.location.origin) continue;
        let active = client;
        if ((clientUrl.pathname + clientUrl.search !== candidate.pathname + candidate.search ||
            (!detailed && clientUrl.hash)) && typeof client.navigate === "function") {
          active = (await client.navigate(candidate.href)) || client;
        }
        active.postMessage?.(detailed ? {
          type: "NOTIFICATION_OPEN",
          url: target,
          action,
          otp: typeof data.otp === "string" ? data.otp : "",
          sender: typeof data.sender === "string" ? data.sender : "",
          messageId: typeof data.messageId === "number" ? data.messageId : 0,
          body: typeof data.body === "string" ? data.body : (e.notification.body || ""),
        } : { type: "NOTIFICATION_OPEN", url: "/" });
        await active.focus?.();
        return;
      } catch { /* try another existing window before opening a new one */ }
    }
    const client = await self.clients.openWindow(target);
    await client?.focus?.();
  })());
});
// Safari/Chrome can rotate an endpoint without involving the page. Rebind it
// immediately; if the event is not supported, the next app start does the same.
self.addEventListener("pushsubscriptionchange", (e) => {
  e.waitUntil((async () => {
    const tell = async message => {
      const clients = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
      for (const client of clients) { try { client.postMessage(message); } catch { /* closed client */ } }
    };
    try {
      let subscription = e.newSubscription;
      if (!subscription) {
        const me = await fetch("/api/me", { credentials: "same-origin", headers: { Accept: "application/json" } });
        if (!me.ok) throw new Error("push_session_unavailable");
        const session = await me.json();
        if (!session.vapid_public_key) throw new Error("push_not_configured");
        subscription = await self.registration.pushManager.subscribe({
          userVisibleOnly: true,
          applicationServerKey: decodeKey(session.vapid_public_key),
        });
      }
      if (!subscription) throw new Error("push_subscription_unavailable");
      const json = subscription.toJSON();
      const bound = await fetch("/api/push", {
        method: "PUT",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ endpoint: json.endpoint, keys: json.keys }),
      });
      if (!bound.ok) throw new Error("push_binding_rejected");
      await tell({ type: "PUSH_SUBSCRIPTION_CHANGED" });
    } catch {
      // The next app start can reuse or replace this still-local subscription.
      // Never report a rotated endpoint as bound until the hub accepted it.
      await tell({ type: "PUSH_SUBSCRIPTION_FAILED" }).catch(() => {});
    }
  })());
});
