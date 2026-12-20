#!/usr/bin/env python3
"""Disposable simulator Hub. Only synthetic data and secrets made for this run."""
from __future__ import annotations

import base64
import hashlib
import json
import os
import secrets
import socket
import subprocess
import sys
import threading
import time
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qsl, urlsplit

EPOCH = 7
FEATURES = ["ios_viewer", "read_expected_epoch", "metadata_revision", "conversation_cursor",
            "sim_inventory", "arrival_order", "recent_snapshot", "outgoing_sms"]
LINES = [
    dict(device_id="phone-a", phone="+12025550101", label="Home", subscription_id=1),
    dict(device_id="phone-a", phone="+12025550102", label="Work", subscription_id=2),
]


def now() -> int:
    return time.time_ns() // 1_000_000


def device(identifier: str, name: str, kind: str) -> dict:
    return dict(id=identifier, kind=kind, name=name, admin=False, upload=kind == "android",
                notify=False, revoked=False, created_at=now())


def sample_messages() -> list[dict]:
    start = now() - 4_000
    entries = []
    for i, text in enumerate(["Earlier message", "Work update", "Meet at noon", "Your code is 001-234"]):
        code = i == 3
        line = LINES[i % 2]
        entries.append(dict(
            id=i + 101, sender="EXAMPLE" if code else "DEMO", body=text, timestamp=start + i * 1_000,
            device_id=line["device_id"], receiver=line["phone"], subscription_id=line["subscription_id"],
            contact="", historical=False, direction="in", analysis=dict(
                otp="001-234" if code else "", expires_at=start + 1_800_000 if code else 0,
                category="", manual=False, state="pending", error="", revision=i + 1
            )
        ))
    return entries


class Session:
    def __init__(self, target: str):
        self.ui = target == "HongshuUITests"
        secret = secrets.token_urlsafe(24)
        self.password = secret if self.ui else f"  测试 {secret}  "
        self.token = secrets.token_urlsafe(32)
        self.name = "UI Test" if self.ui else "Connected Test"
        self.identity = device(secrets.token_hex(12), self.name, "ios")
        self.head = 104 if self.ui else 103
        self.messages = sample_messages()
        self.watermarks = {}
        self.revision = 1
        self.stage = "new"

    def matching(self, query: dict) -> list[dict]:
        result = []
        for item in reversed(self.messages):
            if item["id"] > self.head or item["id"] >= int(query.get("before", self.head + 1)):
                continue
            if any(query.get(k) and query[k] != item[field] for k, field in
                   (("sender", "sender"), ("device", "device_id"), ("sim", "receiver"))):
                continue
            if not any(query.get("q", "").casefold() in item[k].casefold() for k in ("sender", "body")):
                continue
            if query.get("group") in ("otp", "other") and (
                    (query["group"] == "otp") != bool(item["analysis"]["otp"])):
                continue
            result.append(item)
        return result

    def unread(self, sender=None) -> int:
        return sum(1 for row in self.messages if self.watermarks.get(row["sender"], 0) < row["id"] <= self.head
                   and sender in (None, row["sender"]))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass  # URLs may contain search terms. No request data in CI logs.

    def reply(self, response: dict, status=200, cookie=False) -> None:
        data = json.dumps(response).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if cookie:
            # Bearer-only clients must ignore a cookie from the Hub.
            self.send_header("Set-Cookie", "hongshu=unused; HttpOnly; Path=/")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.dispatch({})

    def do_POST(self):
        count = int(self.headers.get("Content-Length", 0))
        if not 0 <= count <= 4096:
            return self.reply({"error": "invalid_json"}, 400)
        self.dispatch(json.loads(self.rfile.read(count) or b"{}"))

    def dispatch(self, body):
        url = urlsplit(self.path)
        query = dict(parse_qsl(url.query))
        path = url.path
        if path == "/healthz":
            return self.reply(dict(status="ok"))
        if self.headers.get("Origin") != self.server.origin or self.headers.get("Cookie"):
            return self.reply(dict(error="origin_denied"), 403)
        if path == "/api/login" and self.command == "POST":
            for session in self.server.sessions:
                if body == dict(name=session.name, kind="ios", password=session.password) and session.stage == "new":
                    session.stage = "login"
                    return self.reply(dict(device=session.identity, token=session.token), cookie=True)
            return self.reply(dict(error="invalid_password"), 401)
        session = next((s for s in self.server.sessions
                        if self.headers.get("Authorization") == "Bearer " + s.token), None)
        if not session or session.stage in ("new", "revoked"):
            self.reply(dict(error="unauthorized"), 401)
            if session and not session.ui and session.stage == "revoked" and path == "/api/me":
                self.server.mark("roundtrip")
            return
        if path == "/api/logout" and self.command == "POST":
            if not session.ui and session.stage != "caught-up":
                return self.reply(dict(error="forbidden"), 403)
            session.stage = "revoked"
            return self.reply(dict(ok=True))
        if path == "/api/messages/read" and self.command == "POST":
            if body.get("expected_epoch") != EPOCH:
                return self.reply(dict(error="epoch_changed"), 409)
            sender, target = body.get("sender"), body.get("message_id")
            if body.get("all") or not any(m["id"] == target and m["sender"] == sender
                                          and target <= session.head for m in session.messages):
                return self.reply(dict(error="invalid_message_id"), 400)
            session.watermarks[sender] = max(target, session.watermarks.get(sender, 0))
            session.revision += 1
            return self.reply(dict(ok=True, unread_count=session.unread(), global_watermark_id=0))
        if self.command != "GET":
            return self.reply(dict(error="forbidden"), 403)

        head = session.head
        if path == "/api/me":
            if session.stage == "login":
                session.stage = "confirmed"
            return self.reply(dict(
                device=session.identity, cursor=head, epoch=EPOCH, title="Test Hub", version="0.0.1",
                vapid_public_key="", push_subscribed=False, push_preview_mode="generic",
                ai_enabled=False, ai_paused=False, metadata_revision=1, analysis_revision=head - 100,
                unread_count=session.unread(), global_watermark_id=0, features=FEATURES, call_cursor=0
            ))
        if path == "/api/ws":
            return self.websocket(session)
        if path == "/api/settings":
            return self.reply(dict(title="Test Hub", server_time=now(), retention="forever"))
        if path == "/api/metadata":
            if query.get("since") == "1":
                return self.reply(dict(revision=1, epoch=EPOCH, unchanged=True))
            return self.reply(dict(revision=1, epoch=EPOCH, unchanged=False, contacts={}, sims=LINES,
                                   devices=[device("phone-a", "Test Phone", "android"), session.identity]))
        if path == "/api/read-state":
            if int(query.get("epoch", EPOCH)) != EPOCH:
                return self.reply(dict(error="epoch_changed"), 409)
            unchanged = (query.get("since"), query.get("head")) == (str(session.revision), str(head))
            items = [dict(sender=k, message_id=v) for k, v in session.watermarks.copy().items()]
            return self.reply(dict(epoch=EPOCH, head=head, revision=session.revision, global_watermark_id=0,
                                   more=False, next="", items=[] if unchanged else items))
        limit = int(query.get("limit", 100))
        if path == "/api/sync":
            after = int(query.get("after", 0))
            if after > head:
                return self.reply(dict(error="epoch_changed"), 409)
            items = [m for m in session.messages if after < m["id"] <= head][:limit]
            cursor = items[-1]["id"] if items else head
            if after == 103 and cursor == 104 and session.stage == "changed":
                session.stage = "caught-up"
            return self.reply(dict(messages=items, cursor=cursor, more=cursor < head, epoch=EPOCH))
        if path == "/api/analysis":
            items = [dict(id=m["id"], analysis=m["analysis"]) for m in session.messages
                     if m["id"] <= head and m["analysis"]["revision"] > int(query.get("after", 0))]
            return self.reply(dict(items=items, cursor=head - 100, more=False, epoch=EPOCH))
        matches = session.matching(query)
        if path == "/api/analysis/counts":
            codes = sum(bool(m["analysis"]["otp"]) for m in matches)
            return self.reply(dict(counts=dict(all=len(matches), otp=codes, other=len(matches) - codes,
                                               pending=len(matches) - codes, personal=0, promotion=0,
                                               spam=0, notification=0)))
        if path in ("/api/recent", "/api/messages", "/api/conversations"):
            if path == "/api/messages":
                self.reply(dict(messages=matches[:limit], epoch=EPOCH))
            else:
                latest = {row["sender"]: row for row in reversed(matches)}
                rows = sorted(latest.values(), key=lambda m: -m["id"])[:limit]
                if path == "/api/recent":
                    return self.reply(dict(messages=rows, head=head, epoch=EPOCH))
                heads = [dict(m, unread_count=session.unread(m["sender"])) for m in rows]
                self.reply(dict(conversations=heads, more=False, head=head, next_cursor="", epoch=EPOCH))
            if session.ui and session.stage == "confirmed":
                self.server.mark("ui")
            return
        return self.reply(dict(error="not_found"), 404)

    def websocket(self, session):
        key = self.headers.get("Sec-WebSocket-Key")
        if not key or self.headers.get("Upgrade", "").lower() != "websocket":
            return self.reply(dict(error="forbidden"), 403)
        # RFC 6455 opening handshake, followed by small server-to-client text frames.
        digest = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        self.send_response(101)
        self.send_header("Connection", "Upgrade")
        self.send_header("Upgrade", "websocket")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(digest).decode())
        self.end_headers()
        self.close_connection = True
        for head in range(session.head, 105):
            if not session.ui and session.stage == "confirmed" and head == 104:
                session.head = 104
                session.stage = "changed"
            data = json.dumps(dict(type="changed", cursor=head, analysis_revision=head - 100,
                                   call_cursor=0)).encode()
            if len(data) >= 126:
                raise ValueError("expected a short change hint")
            self.wfile.write(bytes([0x81, len(data)]) + data)
        self.connection.settimeout(60)
        try:
            self.connection.recv(1024)  # The test closes the socket.
        except (socket.timeout, ConnectionResetError):
            pass


class Fixture(ThreadingHTTPServer):
    def __init__(self, marker: Path):
        super().__init__(("127.0.0.1", 0), Handler)
        self.marker = marker
        self.origin = f"http://127.0.0.1:{self.server_port}"
        self.sessions = []

    def configure(self, project: Path, cleanup: ExitStack) -> None:
        for bundle in ("HongshuTests", "HongshuUITests"):
            session = Session(bundle)
            self.sessions.append(session)
            path = project / bundle / "Loopback.json"
            with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as file:
                cleanup.callback(path.unlink, missing_ok=True)
                json.dump(dict(port=self.server_port, password=session.password), file)

    def mark(self, name):
        self.marker.with_suffix("." + name).write_text("ok\n")


def run_tests(project: Path, marker: Path, command: list[str]) -> int:
    # A cold simulator can starve a background Python process. Bind and prepare
    # both bundles before invoking Xcode, without polling a startup deadline.
    with Fixture(marker) as server, ExitStack() as cleanup:
        server.configure(project, cleanup)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            # Avoid running the compiler and a cold simulator at the same time
            # on a hosted Mac. Preserve time for cleanup and diagnostic logs.
            print("Loopback Hub listening. Starting build-for-testing.", flush=True)
            phase = "build-for-testing"
            result = subprocess.run([*command, phase], timeout=300)
            if result.returncode:
                return result.returncode

            # Use separate test sessions so the hosted test app exits before
            # the UI runner starts. Both sessions share the same time budget.
            deadline = time.monotonic() + 20 * 60
            for phase in ("HongshuTests", "HongshuUITests"):
                remaining = max(0, deadline - time.monotonic())
                print(f"Testing {phase} ({remaining:.0f}s remaining).", flush=True)
                result = subprocess.run([
                    *command, f"-only-testing:{phase}", "-parallel-testing-enabled", "NO",
                    "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "180",
                    "test-without-building",
                ], timeout=remaining)
                if result.returncode:
                    return result.returncode
            return 0
        except subprocess.TimeoutExpired:
            print(f"Simulator phase {phase} timed out", file=sys.stderr, flush=True)
            return 124
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    raise SystemExit(run_tests(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]))
