import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";
import { workerRuntime } from "./sw-harness.js";
import { runtimeSource } from "./runtime-source.js";

// Workbox keeps the module worker shell separate; exercise the push module on its
// own, including its public-message contract with existing window clients.
const pushWorker = readFileSync(new URL("../push.js", import.meta.url), "utf8");

test("push refreshes existing clients independently of WS without caching or fetching SMS", async () => {
  const messages = [];
  const runtime = workerRuntime(pushWorker, new Map(), undefined, { clients: [
    { postMessage: message => messages.push(message) },
    { postMessage: () => { throw Error("closed client"); } },
  ] });
  await runtime.push({ json: () => ({ tag: "hongshu-new" }) });
  assert.equal(runtime.notifications.length, 1);
  assert.equal(messages.length, 1);
  assert.equal(messages[0].type, "MESSAGES_CHANGED");
  assert.deepEqual(Object.keys(messages[0]), ["type"]);
  assert.equal(runtime.fetches, 0);
});

test("test notifications do not pretend that an SMS arrived", async () => {
  const runtime = workerRuntime(pushWorker, new Map(), undefined, { clients: [
    { postMessage: () => assert.fail("test notification must not refresh SMS") },
  ] });
  await runtime.push({ json: () => ({ tag: "hongshu-test" }) });
  assert.equal(runtime.notifications.length, 1);
});

test("a Push hint refreshes a signed-in page but never revives a logged-out session", async () => {
  const ctx = vm.createContext({ URLSearchParams, Uint8Array, AbortController, DOMException, console, atob });
  vm.runInContext(runtimeSource(), ctx);
  vm.runInContext(`
    refreshed=0;catchUp=async()=>{refreshed++};
    state.me={device:{id:'fixture'}};state.loggedOut=false;
  `, ctx);
  await vm.runInContext("handlePushUpdate({data:{type:'MESSAGES_CHANGED'}})", ctx);
  assert.equal(vm.runInContext("refreshed", ctx), 1);
  await vm.runInContext("handlePushUpdate({data:{type:'other'}})", ctx);
  vm.runInContext("state.loggedOut=true", ctx);
  await vm.runInContext("handlePushUpdate({data:{type:'MESSAGES_CHANGED'}})", ctx);
  assert.equal(vm.runInContext("refreshed", ctx), 1);
});

test("OTP push attaches one-tap copy action, sets unread badge, and preserves MESSAGES_CHANGED contract", async () => {
  const messages = [];
  const runtime = workerRuntime(pushWorker, new Map(), undefined, { clients: [
    { postMessage: message => messages.push(message) },
  ] });
  await runtime.push({ json: () => ({
    push_preview_mode: "detailed",
    title: "验证码 482913 · 106900",
    body: "您的验证码为482913，5分钟内有效",
    tag: "hongshu-otp-42",
    url: "/#sender=106900&otp=482913&msg=42",
    otp: "482913",
    sender: "106900",
    message_id: 42,
    unread_count: 3,
    renotify: true,
  }) });
  assert.equal(runtime.notifications.length, 1);
  assert.deepEqual(JSON.parse(JSON.stringify(runtime.notifications[0].options.actions)), [{ action: "copy", title: "复制 482913" }]);
  assert.equal(runtime.notifications[0].options.renotify, true);
  assert.equal(runtime.notifications[0].options.data.otp, "482913");
  assert.equal(runtime.notifications[0].options.data.sender, "106900");
  assert.equal(runtime.notifications[0].options.data.messageId, 42);
  assert.equal(runtime.badge, 3);
  assert.equal(messages.length, 1);
  assert.deepEqual(Object.keys(messages[0]), ["type"]);
  assert.equal(messages[0].type, "MESSAGES_CHANGED");
  assert.equal(runtime.fetches, 0);
});

test("notification click focuses an already-mounted root window via NOTIFICATION_OPEN without navigate reload", async () => {
  const calls = [];
  const client = {
    url: "https://example.test/",
    postMessage: msg => calls.push(["postMessage", JSON.parse(JSON.stringify(msg))]),
    navigate: async url => { calls.push(["navigate", url]); return client; },
    focus: async () => { calls.push(["focus"]); },
  };
  const runtime = workerRuntime(pushWorker, new Map(), undefined, { clients: [client] });
  await runtime.click({
    body: "您的验证码为482913",
    data: {
      push_preview_mode: "detailed",
      url: "/#sender=106900&otp=482913&msg=42",
      otp: "482913",
      sender: "106900",
      messageId: 42,
      body: "您的验证码为482913",
    },
    close() {},
  }, "copy");
  assert.equal(calls.some(([kind]) => kind === "navigate"), false);
  assert.deepEqual(calls, [
    ["postMessage", {
      type: "NOTIFICATION_OPEN",
      url: "/#sender=106900&otp=482913&msg=42",
      action: "copy",
      otp: "482913",
      sender: "106900",
      messageId: 42,
      body: "您的验证码为482913",
    }],
    ["focus"],
  ]);
  assert.equal(runtime.opened, null);
});

test("NOTIFICATION_OPEN populates in-memory OTP capsule banner on signed-in session and refreshes once", async () => {
  const ctx = vm.createContext({ URLSearchParams, Uint8Array, AbortController, DOMException, console, atob });
  vm.runInContext(runtimeSource(), ctx);
  vm.runInContext(`
    refreshed=0;catchUp=async()=>{refreshed++};
    state.me={device:{id:'fixture'},push_preview_mode:'detailed'};state.loggedOut=false;
  `, ctx);
  await vm.runInContext(`handlePushUpdate({data:{
    type:'NOTIFICATION_OPEN',
    url:'/#sender=106900&otp=482913&msg=42',
    otp:'482913',
    sender:'106900',
    messageId:42,
    body:'验证码482913'
  }})`, ctx);
  assert.equal(vm.runInContext("state.otpBanner?.otp", ctx), "482913");
  assert.equal(vm.runInContext("state.otpBanner?.sender", ctx), "106900");
  assert.equal(vm.runInContext("state.sender", ctx), "106900");
  assert.equal(vm.runInContext("refreshed", ctx), 1);

  vm.runInContext("state.loggedOut=true;state.otpBanner=null", ctx);
  await vm.runInContext("handlePushUpdate({data:{type:'NOTIFICATION_OPEN',otp:'999999',sender:'10086'}})", ctx);
  assert.equal(vm.runInContext("state.otpBanner", ctx), null);
  assert.equal(vm.runInContext("refreshed", ctx), 1);
});

const syntheticRich = {
  title: "Synthetic issuer",
  body: "Synthetic code 123456",
  sender: "Example",
  tag: "hongshu-otp-42",
  url: "/#sender=Example&otp=123456&msg=42",
  otp: "123456",
  message_id: 42,
  unread_count: 3,
  renotify: true,
};

test("generic, unknown, unmarked legacy and malformed pushes reveal only the fixed alert and hint", async () => {
  for (const data of [
    { json: () => ({ title: "鸿枢", body: "有新短信", tag: "hongshu-new", url: "/" }) },
    { json: () => ({ ...syntheticRich, push_preview_mode: "generic" }) },
    { json: () => ({ ...syntheticRich, push_preview_mode: "unknown" }) },
    { json: () => syntheticRich },
    { json: () => { throw Error("invalid"); } },
  ]) {
    const messages = [];
    const runtime = workerRuntime(pushWorker, new Map(), undefined, { clients: [
      { url: "https://example.test/", postMessage: msg => messages.push(msg) },
    ] });
    await runtime.push(data);
    assert.deepEqual(JSON.parse(JSON.stringify(runtime.notifications)), [{
      title: "鸿枢",
      options: { body: "有新短信", tag: "hongshu-new", icon: "/icon-192.png", data: { url: "/" } },
    }]);
    assert.equal(runtime.badge, 0);
    await runtime.click({ ...runtime.notifications[0].options, close() {} });
    assert.deepEqual(JSON.parse(JSON.stringify(messages)), [
      { type: "MESSAGES_CHANGED" },
      { type: "NOTIFICATION_OPEN", url: "/" },
    ]);
    assert.equal(runtime.fetches, 0);
    assert.equal(runtime.opened, null);
  }
});

test("an old notification clicked under a new worker cannot forward its code or fragment", async () => {
  const runtime = workerRuntime(pushWorker);
  await runtime.click({ data: syntheticRich, body: syntheticRich.body, close() {} }, "copy");
  assert.equal(runtime.opened, "/");
});

test("a generic-mode page ignores old-worker routes and copy actions", async () => {
  const ctx = vm.createContext({ URLSearchParams, Uint8Array, AbortController, DOMException, console, atob });
  vm.runInContext(runtimeSource(), ctx);
  vm.runInContext(`
    state.me={device:{id:'fixture'},push_preview_mode:'generic'};state.loggedOut=false;
    state.page='settings';state.view='calls';state.sender='previous';
    state.pendingDisplayedRead={sender:'previous',message_id:1};
    copied=false;copyText=async()=>{copied=true};refreshed=0;catchUp=async()=>{refreshed++};
  `, ctx);
  ctx.event = { data: { type: "NOTIFICATION_OPEN", action: "copy", ...syntheticRich } };
  await vm.runInContext("handlePushUpdate(event)", ctx);
  assert.equal(ctx.copied, false);
  assert.equal(ctx.refreshed, 1);
  assert.equal(vm.runInContext("state.otpBanner", ctx), null);
  assert.equal(vm.runInContext("state.pendingDisplayedRead", ctx), null);
  assert.equal(vm.runInContext("state.page", ctx), "inbox");
  assert.equal(vm.runInContext("state.view", ctx), "sms");
  assert.equal(vm.runInContext("state.sender", ctx), "");
});

test("the hidden-page fallback coalesces and redacts unless explicitly detailed", () => {
  for (const mode of ["generic", "unknown", undefined, "detailed"]) {
    const ctx = vm.createContext({ URLSearchParams, Uint8Array, AbortController, DOMException, console, atob, mode });
    vm.runInContext(runtimeSource(), ctx);
    vm.runInContext(`
      document={visibilityState:'hidden',querySelector:()=>null};
      state.me={device:{id:'fixture',notify:true},push_preview_mode:mode};state.loggedOut=false;
      state.conversations=[1,2].map(id=>({id,sender:'fixture',body:'Synthetic OTP 123456',timestamp:Date.now(),unread_count:1,analysis:{otp:'123456'}}));
      notices=[];Notification=class {
        static permission='granted';
        constructor(title,options){notices.push({title,options})}
      };
      surfaceArrivedOtpAndFallbackNotice(0);
    `, ctx);
    if (mode === "detailed") {
      assert.equal(ctx.notices.length, 2);
      assert.match(ctx.notices[0].title, /123456/);
    } else {
      assert.deepEqual(JSON.parse(JSON.stringify(ctx.notices)), [
        { title: "鸿枢", options: { body: "有新短信", tag: "hongshu-new" } },
      ]);
    }
    vm.runInContext(`
      notices=[];
      row=state.conversations[0];
      state.conversations=[
        {...row,historical:true},
        {...row,direction:'out'},
        {...row,unread_count:0},
        {...row,timestamp:Date.now()-300_000},
        {...row,timestamp:Date.now()+60_000},
        {...row,analysis:{otp:'123456',expires_at:Date.now()-1}},
      ];
      surfaceArrivedOtpAndFallbackNotice(0);
    `, ctx);
    assert.equal(ctx.notices.length, 0);
  }
});

test("a foreground sync clears the previous detailed badge on transition to generic", async () => {
  const ctx = vm.createContext({ URLSearchParams, Uint8Array, AbortController, DOMException, console, atob });
  vm.runInContext(runtimeSource(), ctx);
  vm.runInContext(`
    navigator={setAppBadge:async n=>badge=n,clearAppBadge:async()=>badge=0};
    document={visibilityState:'visible',querySelector:()=>null};
    state.me={device:{id:'fixture'},push_preview_mode:'detailed',cursor:0,epoch:1,unread_count:3};state.loggedOut=false;
    state.epochSeen=true;state.epoch=1;state.cursor=0;
    reloadMetadata=async()=>{};refreshInbox=async()=>true;
    api=async()=>({...state.me,push_preview_mode:mode});
    mode='detailed';
  `, ctx);
  await vm.runInContext("catchUp()", ctx);
  assert.equal(ctx.badge, 3);
  ctx.mode = "generic";
  await vm.runInContext("catchUp()", ctx);
  assert.equal(ctx.badge, 0);
  assert.equal(vm.runInContext("state.unreadCount", ctx), 3);
  assert.equal(ctx.document.title, "鸿枢 · 短信中枢");
});
