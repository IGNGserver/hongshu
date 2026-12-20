package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestIOSViewerDeniesUnreviewedRoutesAndMethods(t *testing.T) {
	for _, route := range []string{"GET /api/future", "PATCH /api/me", "DELETE /api/logout", "POST /api/messages", "GET /api/messages/read"} {
		method, path, _ := strings.Cut(route, " ")
		r := httptest.NewRequest(method, path, nil)
		r.Pattern = route
		if iosViewerAllowed(r) {
			t.Errorf("permitted %s", route)
		}
	}
	r := httptest.NewRequest("HEAD", "/api/me", nil)
	r.Pattern = "GET /api/me"
	if iosViewerAllowed(r) {
		t.Fatal("implicitly permitted HEAD")
	}
}

func TestIOSViewerRequiresScopedReadBeforeStore(t *testing.T) {
	a := &app{}
	for _, tc := range []struct {
		body   string
		status int
		code   string
	}{
		{`{"all":true,"expected_epoch":1,"message_id":3}`, 403, "forbidden"},
		{`{"sender":"A","expected_epoch":1}`, 400, "invalid_message_id"},
		{`{"sender":"A","message_id":0,"expected_epoch":1}`, 400, "invalid_message_id"},
		{`{"sender":"A","message_id":-1,"expected_epoch":1}`, 400, "invalid_message_id"},
		{`{"message_id":1,"expected_epoch":1}`, 400, "invalid_sender"},
		{`{"sender":"A","message_id":1}`, 400, "invalid_revision"},
		{`{"sender":"A","message_id":1,"expected_epoch":0}`, 400, "invalid_revision"},
		{`{"sender":"A","message_id":1,"expected_epoch":-1}`, 400, "invalid_revision"},
		{`{"sender":"A","message_id":1,"expected_epoch":null}`, 400, "invalid_revision"},
	} {
		r := httptest.NewRequest("POST", "/api/messages/read", strings.NewReader(tc.body))
		w := httptest.NewRecorder()
		a.markRead(w, r.WithContext(context.WithValue(r.Context(), deviceKey{}, Device{Kind: "ios"})))
		if w.Code != tc.status || !strings.Contains(w.Body.String(), tc.code) {
			t.Errorf("unexpected response to scoped read %s: %d %s", tc.body, w.Code, w.Body)
		}
	}
}

func TestIntegrationIOSViewerPermissions(t *testing.T) {
	a, c, android := unreadFixture(t)
	if _, err := a.db.Exec("UPDATE call_clock SET seq=7 WHERE id=1"); err != nil {
		t.Fatal(err)
	}
	login := c.call("POST", "/api/login", "", map[string]string{"password": "synthetic", "kind": "ios"}, 200)
	token := login["token"].(string)
	id := login["device"].(map[string]any)["id"].(string)
	me := c.call("GET", "/api/me", token, nil, 200)
	for _, response := range []map[string]any{login, me} {
		d := response["device"].(map[string]any)
		if d["id"] != id || d["name"] != "iPhone / iPad" || d["kind"] != "ios" || d["admin"] != false || d["upload"] != false || d["notify"] != false || d["revoked"] != false {
			t.Fatal("login and persisted device must be restricted")
		}
	}
	if !hasFeature(me, "ios_viewer") || !hasFeature(me, "read_expected_epoch") || hasFeature(me, "call_log") || me["call_cursor"] != float64(0) || me["push_preview_mode"] != "generic" {
		t.Fatal("viewer capability mismatch")
	}
	// The middleware guards authenticated handlers independently of their
	// existing role checks and JSON decoding, including the viewer's own row.
	for _, route := range []string{
		"GET /api/ops", "GET /api/devices", "PATCH /api/devices/" + id, "DELETE /api/devices/" + id,
		"GET /api/sims", "PUT /api/sims", "GET /api/contacts", "PUT /api/contacts",
		"POST /api/messages", "GET /api/analysis/settings", "PUT /api/analysis/settings",
		"POST /api/analysis/test", "POST /api/analysis/retry", "PATCH /api/messages/1/category",
		"POST /api/calls", "GET /api/calls", "GET /api/calls/sync", "GET /api/calls/1",
		"PUT /api/push", "DELETE /api/push", "POST /api/push/test", "PATCH /api/settings",
	} {
		method, path, _ := strings.Cut(route, " ")
		if out := c.call(method, path, token, nil, 403); out["error"] != "forbidden" {
			t.Errorf("%s did not deny the viewer in middleware", route)
		}
	}
	c.call("GET", "/api/ops", "", nil, 403) // The cookie path uses the same policy.
	for _, path := range []string{"/api/metadata", "/api/recent", "/api/conversations", "/api/sync", "/api/analysis", "/api/analysis/counts", "/api/read-state", "/api/settings"} {
		c.call("GET", path, token, nil, 200)
	}
	for _, path := range []string{"/api/messages?before=3", "/api/messages?order=arrival", "/api/messages?sender=absent"} {
		if out := c.call("GET", path, token, nil, 200); out["epoch"] != me["epoch"] || out["messages"] == nil {
			t.Errorf("%s lacks restore generation", path)
		}
	}
	admin := c.call("POST", "/api/login", "", map[string]string{"password": "synthetic"}, 200)["token"].(string)
	c.call("PATCH", "/api/devices/"+id, admin, map[string]any{"notify": true, "upload": true, "name": "Tablet"}, 200)
	d := c.call("GET", "/api/me", token, nil, 200)["device"].(map[string]any)
	if d["notify"] != false || d["upload"] != false || d["name"] != "Tablet" {
		t.Fatal("unexpected administrative device edit")
	}
	for _, legacy := range []string{admin, android} {
		info := c.call("GET", "/api/me", legacy, nil, 200)
		if !hasFeature(info, "call_log") || info["call_cursor"] != float64(7) || !hasFeature(info, "ios_viewer") || !hasFeature(info, "read_expected_epoch") {
			t.Fatal("legacy capabilities regressed")
		}
		if out := c.call("GET", "/api/messages", legacy, nil, 200); len(out) != 1 || out["messages"] == nil {
			t.Fatal("legacy history shape changed")
		}
	}
	c.call("DELETE", "/api/devices/"+id, admin, nil, 200)
	c.call("GET", "/api/me", token, nil, 401)
}

func TestIntegrationIOSViewerFencesSharedReads(t *testing.T) {
	a, c, android := unreadFixture(t)
	token := c.call("POST", "/api/login", "", map[string]string{"password": "synthetic", "kind": "ios", "name": "Tablet"}, 200)["token"].(string)
	body := map[string]any{"sender": "10086", "message_id": 2, "expected_epoch": 1}
	// ID 2 exists but belongs to a different peer.
	c.call("POST", "/api/messages/read", token, body, 400)
	body["message_id"] = 1
	c.call("POST", "/api/messages/read", token, body, 200)
	if me := c.call("GET", "/api/me", android, nil, 200); me["unread_count"] != float64(2) {
		t.Fatal("shared reads did not stop at the displayed message")
	}
	snapshot := c.call("GET", "/api/read-state?epoch=1", android, nil, 200)
	if _, err := a.db.Exec("UPDATE sync_clock SET epoch=2 WHERE id=1"); err != nil {
		t.Fatal(err)
	}
	body["message_id"] = 3 // Same ID and sender exist in the restored generation.
	if out := c.call("POST", "/api/messages/read", token, body, 409); out["error"] != "epoch_changed" {
		t.Fatal("stale viewer read did not report epoch_changed")
	}
	c.call("POST", "/api/messages/read", android, map[string]any{"all": true, "expected_epoch": 1}, 409)
	after := c.call("GET", "/api/read-state?epoch=2", token, nil, 200)
	if after["revision"] != snapshot["revision"] || after["global_watermark_id"] != float64(0) || after["items"].([]any)[0].(map[string]any)["message_id"] != float64(1) {
		t.Fatal("stale write changed the restored watermarks")
	}
	if page := c.call("GET", "/api/messages?sender=10086", token, nil, 200); page["epoch"] != float64(2) {
		t.Fatal("history did not report new generation")
	}
	body["expected_epoch"] = 2
	c.call("POST", "/api/messages/read", token, body, 200)
	// An old client can still post an unguarded global read.
	c.call("POST", "/api/messages/read", android, map[string]any{"all": true}, 200)
	if me := c.call("GET", "/api/me", token, nil, 200); me["unread_count"] != float64(0) {
		t.Fatal("legacy read not reflected on iOS")
	}
}

func TestIntegrationIOSViewerSocketAndLogout(t *testing.T) {
	a, c, android := unreadFixture(t)
	token := c.call("POST", "/api/login", "", map[string]string{"password": "synthetic", "kind": "ios"}, 200)["token"].(string)
	if _, err := a.db.Exec("UPDATE call_clock SET seq=7 WHERE id=1"); err != nil {
		t.Fatal(err)
	}
	a.wsCheckInterval = 20 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	defer func() { cancel(); a.workers.Wait() }()
	a.startStatePoller(ctx)
	srv := httptest.NewServer(a.routes("../web"))
	defer srv.Close()
	endpoint := "ws" + strings.TrimPrefix(srv.URL, "http") + "/api/ws"
	headers := http.Header{"Authorization": []string{"Bearer " + token}, "Origin": []string{a.origin}}
	conn, _, err := websocket.DefaultDialer.Dial(endpoint, headers)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	readChange := func() {
		t.Helper()
		_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
		var frame map[string]any
		if err := conn.ReadJSON(&frame); err != nil || frame["type"] != "changed" || frame["cursor"] != float64(4) || frame["call_cursor"] != float64(0) {
			t.Fatal("missing or unscoped iOS socket event", err)
		}
	}
	readChange()
	c.call("POST", "/api/messages/read", android, map[string]any{"sender": "10086", "message_id": 1}, 200)
	readChange() // Same visible cursor but a new read revision.
	c.call("POST", "/api/logout", token, nil, 200)
	if _, _, err = conn.ReadMessage(); err == nil {
		t.Fatal("socket remained active after viewer logout")
	} else if timeout, ok := err.(interface{ Timeout() bool }); ok && timeout.Timeout() {
		t.Fatal("revoked socket was not closed")
	}
	c.call("GET", "/api/me", token, nil, 401)
	if other, res, err := websocket.DefaultDialer.Dial(endpoint, headers); err == nil {
		other.Close()
		t.Fatal("revoked viewer opened a new socket")
	} else if res == nil || res.StatusCode != 401 {
		t.Fatal("expected unauthorized socket upgrade")
	}
}

func TestIntegrationIOSViewerCannotReadAfterConcurrentLogout(t *testing.T) {
	a, c, android := unreadFixture(t)
	token := c.call("POST", "/api/login", "", map[string]string{"password": "synthetic", "kind": "ios"}, 200)["token"].(string)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	body := &pausedRequestBody{
		Reader: strings.NewReader(`{"sender":"10086","message_id":1,"expected_epoch":1}`),
		ctx:    ctx, entered: make(chan struct{}), release: make(chan struct{}),
	}
	r := httptest.NewRequest("POST", "/api/messages/read", body).WithContext(ctx)
	r.Header.Set("Authorization", "Bearer "+token)
	w := httptest.NewRecorder()
	done := make(chan struct{})
	go func() { defer close(done); a.routes("../web").ServeHTTP(w, r) }()
	select {
	case <-body.entered: // authentication completed, decoding paused
	case <-ctx.Done():
		t.Fatal("viewer read did not reach handler")
	}
	c.call("POST", "/api/logout", token, nil, 200)
	close(body.release)
	select {
	case <-done:
	case <-ctx.Done():
		t.Fatal("pending viewer read did not finish")
	}
	if w.Code != 401 {
		t.Fatalf("revoked in-flight read returned %d", w.Code)
	}
	if me := c.call("GET", "/api/me", android, nil, 200); me["unread_count"] != float64(3) {
		t.Fatal("revoked device changed read state")
	}
}
