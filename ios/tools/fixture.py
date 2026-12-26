#!/usr/bin/env python3
"""Disposable simulator Hub. Only synthetic data and secrets made for this run."""
from __future__ import annotations

import base64
import hashlib
import json
import os
import re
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
EXTRA_LINES = [
    *LINES,
    dict(device_id="phone-b", phone="+12025550199", label="Travel", subscription_id=3),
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


def rich_messages() -> list[dict]:
    """Optional 9/1/8 synthetic dataset spanning multiple days, lines, directions and OTP states."""
    base = now() - 90_000_000
    specs = [
        ("DEMO", "Yesterday check-in", base, EXTRA_LINES[0], "in", "Demo Contact", "", 0),
        ("DEMO", "Same group follow-up", base + 120_000, EXTRA_LINES[0], "in", "Demo Contact", "", 0),
        ("DEMO", "Switched to work card", base + 240_000, EXTRA_LINES[1], "in", "Demo Contact", "", 0),
        ("DEMO", "Reply from source phone", base + 86_400_000, EXTRA_LINES[1], "out", "Demo Contact", "", 0),
        ("DEMO", "Back on home card", base + 86_500_000, EXTRA_LINES[0], "in", "Demo Contact", "", 0),
        ("+12025550999", "Package arrived at locker", base + 87_000_000, EXTRA_LINES[2], "in", "", "", 0),
        ("TRAVEL", "Flight gate updated to B12", base + 87_600_000,
         dict(device_id="phone-a", phone="+12025550177", label="", subscription_id=9), "in", "", "", 0),
        ("CLOUD", "Historical notice", base + 88_000_000, EXTRA_LINES[0], "in", "Cloud Service", "", 0),
        ("EXAMPLE", "Verification placeholder 000-000", base + 89_990_000, EXTRA_LINES[0], "in", "",
         "000-000", base + 91_800_000),
    ]
    entries = []
    for index, (sender, text, ts, line, direction, contact, otp, expiry) in enumerate(specs):
        entries.append(dict(
            id=index + 201, sender=sender, body=text, timestamp=ts,
            device_id=line["device_id"], receiver=line["phone"], subscription_id=line["subscription_id"],
            contact=contact, historical=False, direction=direction, analysis=dict(
                otp=otp, expires_at=expiry, category="", manual=False,
                state="pending", error="", revision=index + 1
            )
        ))
    return entries


class Session:
    def __init__(self, target: str, scenario: str = "default", password: str | None = None):
        self.ui = target == "HongshuUITests"
        self.scenario = scenario
        secret = secrets.token_urlsafe(24)
        self.password = password if password is not None else (secret if self.ui else f"  测试 {secret}  ")
        self.token = secrets.token_urlsafe(32)
        if not self.ui:
            self.name = "Connected Test"
        elif scenario == "default":
            self.name = "UI Test"
        else:
            self.name = f"UI Test:{scenario}"
        self.identity = device(secrets.token_hex(12), self.name, "ios")
        if scenario == "nine":
            self.messages = rich_messages()
            self.head = self.messages[-1]["id"]
            self.sims = EXTRA_LINES
            self.devices = [device("phone-a", "Test Phone", "android"),
                            device("phone-b", "Backup Phone", "android")]
        elif scenario == "empty":
            self.messages = []
            self.head = 0
            self.sims = LINES
            self.devices = [device("phone-a", "Test Phone", "android")]
        else:
            self.messages = sample_messages()
            self.head = 104 if self.ui else 103
            self.sims = LINES
            self.devices = [device("phone-a", "Test Phone", "android")]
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
            name = body.get("name", "") if isinstance(body, dict) else ""
            if (isinstance(body, dict) and body.get("kind") == "ios"
                    and body.get("password") == self.server.ui_password
                    and (name == "UI Test" or name.startswith("UI Test:"))):
                scenario = name.split(":", 1)[1] if ":" in name else "default"
                if scenario in ("default", "nine", "empty"):
                    extra = Session("HongshuUITests", scenario=scenario, password=self.server.ui_password)
                    extra.stage = "login"
                    self.server.sessions.append(extra)
                    return self.reply(dict(device=extra.identity, token=extra.token), cookie=True)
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
            analysis_rev = max((m["analysis"]["revision"] for m in session.messages if m["id"] <= head), default=0)
            return self.reply(dict(
                device=session.identity, cursor=head, epoch=EPOCH, title="Test Hub", version="0.0.1",
                vapid_public_key="", push_subscribed=False, push_preview_mode="generic",
                ai_enabled=False, ai_paused=False, metadata_revision=1, analysis_revision=analysis_rev,
                unread_count=session.unread(), global_watermark_id=0, features=FEATURES, call_cursor=0
            ))
        if path == "/api/ws":
            return self.websocket(session)
        if path == "/api/settings":
            return self.reply(dict(title="Test Hub", server_time=now(), retention="forever"))
        if path == "/api/metadata":
            if query.get("since") == "1":
                return self.reply(dict(revision=1, epoch=EPOCH, unchanged=True))
            return self.reply(dict(revision=1, epoch=EPOCH, unchanged=False, contacts={}, sims=session.sims,
                                   devices=[*session.devices, session.identity]))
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
            analysis_rev = max((m["analysis"]["revision"] for m in session.messages if m["id"] <= head), default=0)
            items = [dict(id=m["id"], analysis=m["analysis"]) for m in session.messages
                     if m["id"] <= head and m["analysis"]["revision"] > int(query.get("after", 0))]
            return self.reply(dict(items=items, cursor=analysis_rev, more=False, epoch=EPOCH))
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
                ordered = sorted(latest.values(), key=lambda m: -m["id"])
                cursor_id = int(query["cursor"]) if query.get("cursor", "").isdigit() else None
                if cursor_id is not None:
                    ordered = [m for m in ordered if m["id"] < cursor_id]
                rows = ordered[:limit]
                more = len(ordered) > limit
                next_cursor = str(rows[-1]["id"]) if more and rows else ""
                if path == "/api/recent":
                    return self.reply(dict(messages=rows, head=head, epoch=EPOCH))
                heads = [dict(m, unread_count=session.unread(m["sender"])) for m in rows]
                self.reply(dict(conversations=heads, more=more, head=head, next_cursor=next_cursor, epoch=EPOCH))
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
        target_end = 105 if session.scenario == "default" else session.head + 1
        for head in range(session.head, target_end):
            if not session.ui and session.stage == "confirmed" and head == 104:
                session.head = 104
                session.stage = "changed"
            analysis_rev = max((m["analysis"]["revision"] for m in session.messages if m["id"] <= head), default=0)
            data = json.dumps(dict(type="changed", cursor=head, analysis_revision=analysis_rev,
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
        self.ui_password = ""

    def configure(self, project: Path, cleanup: ExitStack) -> None:
        for bundle in ("HongshuTests", "HongshuUITests"):
            session = Session(bundle)
            if session.ui:
                self.ui_password = session.password
            self.sessions.append(session)
            path = project / bundle / "Loopback.json"
            with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as file:
                cleanup.callback(path.unlink, missing_ok=True)
                json.dump(dict(port=self.server_port, password=session.password), file)

    def mark(self, name):
        self.marker.with_suffix("." + name).write_text("ok\n")


def simulator_udid(command: list[str]) -> str | None:
    for index, token in enumerate(command[:-1]):
        if token == "-destination":
            match = re.search(r"(?:^|,)id=([A-Fa-f0-9-]{36})(?:,|$)", command[index + 1])
            if match:
                return match.group(1)
    return None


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
            # Settle cold simulator boot/migration before ConnectedTests starts
            # its URLSession timeouts.
            deadline = time.monotonic() + 20 * 60
            udid = simulator_udid(command)
            if udid:
                phase = "bootstatus"
                remaining = max(0, deadline - time.monotonic())
                print(f"Settling simulator {udid} ({remaining:.0f}s remaining).", flush=True)
                boot = subprocess.run(
                    ["xcrun", "simctl", "bootstatus", udid, "-b"],
                    timeout=remaining,
                )
                if boot.returncode:
                    return boot.returncode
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
