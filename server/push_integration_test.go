package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	webpush "github.com/SherClockHolmes/webpush-go"
)

func pushFixture(t *testing.T) (*app, Device) {
	t.Helper()
	db := testDB(t)
	private, public, err := webpush.GenerateVAPIDKeys()
	if err != nil {
		t.Fatal(err)
	}
	a, err := newApp(db, "http://localhost:8080", "synthetic", public, private)
	if err != nil {
		t.Fatal(err)
	}
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	d, _, err := insertDevice(context.Background(), tx, "synthetic browser", "web", true)
	if err != nil {
		t.Fatal(err)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	recipient, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	auth := make([]byte, 16)
	if _, err = rand.Read(auth); err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec("INSERT INTO push_subscriptions VALUES (?,?,?,?)", d.ID, "https://push.example.invalid/synthetic", base64.RawURLEncoding.EncodeToString(recipient.PublicKey().Bytes()), base64.RawURLEncoding.EncodeToString(auth))
	if err != nil {
		t.Fatal(err)
	}
	// The source must differ from the subscribed browser at delivery, just as
	// it does when the upload transaction creates jobs.
	if _, err := db.Exec("INSERT INTO devices (id,name,kind,token_hash,created_at) VALUES ('fixture-source','Source','android',?,0)", hash("fixture-source")); err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec("INSERT INTO messages (id,device_id,fingerprint,receiver,sender,body,timestamp,subscription_id,historical) VALUES (1,?,?,?,?,?,?,?,FALSE)", "fixture-source", strings.Repeat("0", 64), "+123456789", "synthetic", "synthetic SMS", time.Now().UnixMilli(), 1)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec("INSERT INTO push_jobs (message_id,device_id,next_at,leased_until) VALUES (1,?,0,0)", d.ID)
	if err != nil {
		t.Fatal(err)
	}
	return a, d
}

func addPushJobs(t *testing.T, a *app, d Device, total int) {
	t.Helper()
	for id := 2; id <= total; id++ {
		addPushJob(t, a, d, int64(id))
	}
}

// addPushDevice registers another web device with its own subscription so
// cross-device behaviour can be exercised without changing the fixture's device.
func addPushDevice(t *testing.T, a *app, name string) Device {
	t.Helper()
	tx, err := a.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	d, _, err := insertDevice(context.Background(), tx, name, "web", true)
	if err != nil {
		t.Fatal(err)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	recipient, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	auth := make([]byte, 16)
	if _, err = rand.Read(auth); err != nil {
		t.Fatal(err)
	}
	_, err = a.db.Exec("INSERT INTO push_subscriptions VALUES (?,?,?,?)", d.ID,
		"https://push.example.invalid/"+d.ID,
		base64.RawURLEncoding.EncodeToString(recipient.PublicKey().Bytes()),
		base64.RawURLEncoding.EncodeToString(auth))
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func addPushJob(t *testing.T, a *app, d Device, messageID int64) {
	t.Helper()
	if _, err := a.db.Exec("INSERT INTO messages (id,device_id,fingerprint,receiver,sender,body,timestamp,subscription_id,historical) VALUES (?,?,?,?,?,?,?,?,FALSE)", messageID, "fixture-source", hash(fmt.Sprint(messageID)), "+123456789", "synthetic", "synthetic SMS", time.Now().UnixMilli(), 1); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO push_jobs (message_id,device_id,next_at,leased_until) VALUES (?,?,0,0)", messageID, d.ID); err != nil {
		t.Fatal(err)
	}
}

func TestIntegrationPushClaimsJustInTimeAndBoundsBatch(t *testing.T) {
	a, d := pushFixture(t)
	addPushJobs(t, a, d, 21)
	sent := 0
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		sent++
		var leased int
		if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs WHERE leased_until>0").Scan(&leased); err != nil || leased != 1 {
			t.Errorf("queued jobs leased before their send: count=%d err=%v", leased, err)
		}
		if deadline, ok := r.Context().Deadline(); !ok || time.Until(deadline) > 60*time.Second {
			t.Error("send missing bounded lease deadline")
		}
		return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	if err := a.processPushBatch(context.Background(), client, time.Now()); err != nil {
		t.Fatal(err)
	}
	var pending, leased int
	if err := a.db.QueryRow("SELECT COUNT(*),COALESCE(SUM(leased_until>0),0) FROM push_jobs").Scan(&pending, &leased); err != nil || pending != 1 || leased != 0 || sent != 20 {
		t.Fatalf("batch sent=%d pending=%d leased=%d err=%v", sent, pending, leased, err)
	}
}

func TestIntegrationPushKeepsDeviceOrderAndLeavesOtherDevicesClaimable(t *testing.T) {
	a, first := pushFixture(t)
	addPushJob(t, a, first, 2)
	second := addPushDevice(t, a, "synthetic second browser")
	addPushJob(t, a, second, 3)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	// One claim takes at most one job per device, so the second message of the first
	// device cannot overtake the leased one, while the other device stays claimable.
	jobs, err := a.claimPushJobs(ctx, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 2 {
		t.Fatalf("claimed %d jobs, want one per device", len(jobs))
	}
	devices := map[string]int{}
	for _, j := range jobs {
		devices[j.device]++
	}
	if devices[first.ID] != 1 || devices[second.ID] != 1 {
		t.Fatalf("unexpected per-device claim: %v", devices)
	}
	blocked, err := a.claimPushJobs(ctx, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if len(blocked) != 0 {
		t.Fatalf("leased device heads pre-released the tail: %d jobs", len(blocked))
	}
	var unleased int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs WHERE device_id=? AND leased_until=0", first.ID).Scan(&unleased); err != nil || unleased != 1 {
		t.Fatalf("tail of a busy device must stay queued: unleased=%d err=%v", unleased, err)
	}
}

func TestIntegrationPushSlowSendDoesNotBlockAnotherDevice(t *testing.T) {
	a, _ := pushFixture(t)
	fast := addPushDevice(t, a, "synthetic fast browser")
	addPushJob(t, a, fast, 2)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	entered := make(chan struct{})
	release := make(chan struct{})
	fastDone := make(chan struct{})
	var fastOnce, slowOnce sync.Once
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		// The fixture's subscription path identifies the deliberately slow device.
		if r.URL.Path == "/synthetic" {
			slowOnce.Do(func() { close(entered) })
			select {
			case <-release:
			case <-r.Context().Done():
				return nil, r.Context().Err()
			}
		} else {
			fastOnce.Do(func() { close(fastDone) })
		}
		return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	done := make(chan error, 1)
	go func() { done <- a.processPushBatch(ctx, client, time.Now()) }()
	select {
	case <-entered:
	case <-ctx.Done():
		t.Fatal("slow device was never contacted")
	}
	select {
	case <-fastDone:
	case <-ctx.Done():
		t.Fatal("slow device delivery blocked another device's send")
	}
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	var pending int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs").Scan(&pending); err != nil || pending != 0 {
		t.Fatalf("pending=%d err=%v", pending, err)
	}
}

func TestIntegrationPushSendCannotOutliveLease(t *testing.T) {
	a, _ := pushFixture(t)
	jobs, err := a.claimPushJobs(context.Background(), time.Now())
	if err != nil || len(jobs) != 1 {
		t.Fatal("claim", err)
	}
	j := jobs[0]
	j.lease = time.Now().Add(time.Second).UnixMilli()
	if _, err := a.db.Exec("UPDATE push_jobs SET leased_until=? WHERE id=?", j.lease, j.id); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		deadline, ok := r.Context().Deadline()
		if !ok || deadline.After(time.UnixMilli(j.lease)) {
			t.Error("HTTP call can outlive ownership")
		}
		<-r.Context().Done()
		return nil, r.Context().Err()
	})}
	if err := a.deliverPushJob(ctx, client, j); err != nil {
		t.Fatal("failed to persist retry after send deadline", err)
	}
	if ctx.Err() != nil {
		t.Fatal("send waited for parent timeout instead of lease expiry")
	}
	var attempts int
	var lease int64
	if err := a.db.QueryRow("SELECT attempts,leased_until FROM push_jobs WHERE id=?", j.id).Scan(&attempts, &lease); err != nil || attempts != 1 || lease != 0 {
		t.Fatal("expired send not left retryable", attempts, lease, err)
	}
}

func TestIntegrationPushWorkerClaimsAndDelivers(t *testing.T) {
	a, _ := pushFixture(t)
	sent := 0
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		sent++
		if r.Header.Get("Content-Encoding") != "aes128gcm" {
			t.Fatal("worker bypassed encryption")
		}
		return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader("")), Header: make(http.Header)}, nil
	})}
	if err := a.processPushBatch(context.Background(), client, time.Now()); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs").Scan(&count); err != nil {
		t.Fatal(err)
	}
	if sent != 1 || count != 0 || a.pushLastSuccess.Load() == 0 {
		t.Fatal("actual worker did not drain queue")
	}
}

func TestIntegrationPushLeaseAndRevocation(t *testing.T) {
	a, d := pushFixture(t)
	jobs, err := a.claimPushJobs(context.Background(), time.Now())
	if err != nil || len(jobs) != 1 {
		t.Fatalf("claim: %v", err)
	}
	second, err := a.claimPushJobs(context.Background(), time.Now())
	if err != nil || len(second) != 0 {
		t.Fatal("live lease claimed twice", err)
	}
	expired, err := a.claimPushJobs(context.Background(), time.Now().Add(61*time.Second))
	if err != nil || len(expired) != 1 {
		t.Fatal("expired lease not recoverable", err)
	}
	if _, err = a.db.Exec("UPDATE devices SET revoked=TRUE WHERE id=?", d.ID); err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Transport: transportFunc(func(*http.Request) (*http.Response, error) {
		t.Fatal("claimed revoked recipient sent")
		return nil, nil
	})}
	if err = a.deliverPushJob(context.Background(), client, expired[0]); err != nil {
		t.Fatal(err)
	}
}

func TestIntegrationPushSuppressesAlreadyReadMessages(t *testing.T) {
	a, _ := pushFixture(t)
	if _, err := a.db.Exec("UPDATE read_state SET global_watermark_id=1 WHERE id=1"); err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Transport: transportFunc(func(*http.Request) (*http.Response, error) {
		t.Fatal("a read message must not be pushed")
		return nil, nil
	})}
	if err := a.processPushBatch(context.Background(), client, time.Now()); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs").Scan(&count); err != nil || count != 0 {
		t.Fatalf("read message job retained: %d %v", count, err)
	}
	if a.pushSuppressed.Load() != 1 {
		t.Fatalf("suppression not counted: %d", a.pushSuppressed.Load())
	}
}

func TestIntegrationPushHonoursRetryAfterAndDropsExhaustedJobs(t *testing.T) {
	a, d := pushFixture(t)
	client := &http.Client{Transport: transportFunc(func(*http.Request) (*http.Response, error) {
		header := make(http.Header)
		header.Set("Retry-After", "120")
		return &http.Response{StatusCode: 429, Body: io.NopCloser(strings.NewReader("")), Header: header}, nil
	})}
	before := time.Now()
	if err := a.processPushBatch(context.Background(), client, before); err != nil {
		t.Fatal(err)
	}
	var next int64
	if err := a.db.QueryRow("SELECT next_at FROM push_jobs").Scan(&next); err != nil {
		t.Fatal(err)
	}
	if next < before.Add(119*time.Second).UnixMilli() {
		t.Fatalf("Retry-After ignored: next_at=%d", next)
	}
	// An exhausted job is dropped instead of retried forever.
	if _, err := a.db.Exec("UPDATE push_jobs SET attempts=50,next_at=0,leased_until=0 WHERE device_id=?", d.ID); err != nil {
		t.Fatal(err)
	}
	client.Transport = transportFunc(func(*http.Request) (*http.Response, error) {
		t.Fatal("exhausted job was sent")
		return nil, nil
	})
	if err := a.processPushBatch(context.Background(), client, time.Now()); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs").Scan(&count); err != nil || count != 0 || a.pushDropped.Load() != 1 {
		t.Fatalf("exhausted job retained: count=%d dropped=%d err=%v", count, a.pushDropped.Load(), err)
	}
}

func TestIntegrationPushRetryAndExpiredEndpoint(t *testing.T) {
	a, _ := pushFixture(t)
	client := &http.Client{Transport: transportFunc(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 500, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	before := time.Now()
	if err := a.processPushBatch(context.Background(), client, before); err != nil {
		t.Fatal(err)
	}
	var attempts int
	var next, lease int64
	if err := a.db.QueryRow("SELECT attempts,next_at,leased_until FROM push_jobs").Scan(&attempts, &next, &lease); err != nil {
		t.Fatal(err)
	}
	if attempts != 1 || next <= before.UnixMilli() || lease != 0 {
		t.Fatal("retry state not persisted")
	}
	client.Transport = transportFunc(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 410, Body: io.NopCloser(strings.NewReader(""))}, nil
	})
	if err := a.processPushBatch(context.Background(), client, time.Now().Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_subscriptions").Scan(&count); err != nil || count != 0 {
		t.Fatal("expired endpoint retained", err)
	}
	// Every job that could only be retried through the dead endpoint is gone too.
	var jobs int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs").Scan(&jobs); err != nil || jobs != 0 {
		t.Fatal("jobs for the dead subscription retained", jobs, err)
	}
}

func TestIntegrationPushTestEndpointAndSubscriptionState(t *testing.T) {
	a, d := pushFixture(t)
	token := strings.Repeat("a", 64)
	if _, err := a.db.Exec("UPDATE devices SET token_hash=? WHERE id=?", hash(token), d.ID); err != nil {
		t.Fatal(err)
	}
	sent := 0
	a.pushClient = &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		sent++
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(body), "测试通知") {
			t.Fatal("test notification payload sent in plaintext")
		}
		if r.Header.Get("Content-Encoding") != "aes128gcm" {
			t.Fatal("test notification is not encrypted Web Push")
		}
		return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader("")), Header: make(http.Header)}, nil
	})}
	c := apiTest{t: t, a: a}
	me := c.call("GET", "/api/me", token, nil, 200)
	if me["push_subscribed"] != true {
		t.Fatal("subscribed device did not report push_subscribed")
	}
	c.call("POST", "/api/push/test", token, nil, 200)
	if sent != 1 || a.pushLastSuccess.Load() == 0 {
		t.Fatalf("test notification sent=%d last_success=%d", sent, a.pushLastSuccess.Load())
	}
	if _, err := a.db.Exec("DELETE FROM push_subscriptions WHERE device_id=?", d.ID); err != nil {
		t.Fatal(err)
	}
	me = c.call("GET", "/api/me", token, nil, 200)
	if me["push_subscribed"] != false {
		t.Fatal("unsubscribed device still reported push_subscribed")
	}
	c.call("POST", "/api/push/test", token, nil, 404)
}

func TestIntegrationPushTestRemovesExpiredSubscription(t *testing.T) {
	a, d := pushFixture(t)
	token := strings.Repeat("b", 64)
	if _, err := a.db.Exec("UPDATE devices SET token_hash=? WHERE id=?", hash(token), d.ID); err != nil {
		t.Fatal(err)
	}
	a.pushClient = &http.Client{Transport: transportFunc(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 410, Body: io.NopCloser(strings.NewReader("")), Header: make(http.Header)}, nil
	})}
	c := apiTest{t: t, a: a}
	c.call("POST", "/api/push/test", token, nil, 410)
	var subscriptions, jobs int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_subscriptions WHERE device_id=?", d.ID).Scan(&subscriptions); err != nil || subscriptions != 0 {
		t.Fatalf("expired subscription retained: %d %v", subscriptions, err)
	}
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs WHERE device_id=?", d.ID).Scan(&jobs); err != nil || jobs != 0 {
		t.Fatalf("jobs for expired subscription retained: %d %v", jobs, err)
	}
}

func TestIntegrationPushBuildsRichPayloadsAndAIUpgrade(t *testing.T) {
	a, d := pushFixture(t)
	a.detailedPush = true
	c := &apiTest{t: t, a: a}
	token := c.call("POST", "/api/login", "", map[string]string{"password": "synthetic", "kind": "ios"}, 200)["token"].(string)
	if me := c.call("GET", "/api/me", token, nil, 200); me["push_preview_mode"] != "detailed" {
		t.Fatal("viewer must not advertise private setup on a detailed deployment")
	}
	if _, err := a.db.Exec("INSERT INTO contacts (phone,name) VALUES ('10086','中国移动')"); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UnixMilli()
	if _, err := a.db.Exec("INSERT INTO devices (id,name,kind,token_hash,admin,upload,notify,revoked,created_at) VALUES ('source-phone','Source','android',?,FALSE,TRUE,FALSE,FALSE,0)", hash("source")); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO messages (id,device_id,fingerprint,receiver,sender,body,timestamp,subscription_id,historical,direction) VALUES (2,'source-phone',?,?,'10086','您的验证码 654321 请勿泄露',?,1,FALSE,'in')", strings.Repeat("1", 64), "+123456789", now); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO message_analysis (message_id,otp,expires_at,rule_version,state,revision) VALUES (2,'654321',0,1,'pending',1)"); err != nil {
		t.Fatal(err)
	}
	rawOTP, err := a.buildPushPayload(context.Background(), claimedPush{device: d.ID, messageID: 2})
	if err != nil {
		t.Fatal(err)
	}
	var otpPayload map[string]any
	if err := json.Unmarshal(rawOTP, &otpPayload); err != nil {
		t.Fatal(err)
	}
	if otpPayload["push_preview_mode"] != "detailed" || otpPayload["title"] != "验证码 654321 · 中国移动" || otpPayload["otp"] != "654321" || otpPayload["sender"] != "10086" || otpPayload["renotify"] != true || !strings.HasPrefix(otpPayload["url"].(string), "/#sender=10086&otp=654321&msg=2") || otpPayload["unread_count"] != float64(2) {
		t.Fatalf("unexpected rich OTP push payload: %v", otpPayload)
	}

	rawNormal, err := a.buildPushPayload(context.Background(), claimedPush{device: d.ID, messageID: 1})
	if err != nil {
		t.Fatal(err)
	}
	var normalPayload map[string]any
	if err := json.Unmarshal(rawNormal, &normalPayload); err != nil {
		t.Fatal(err)
	}
	if normalPayload["title"] != "synthetic" || normalPayload["body"] != "synthetic SMS" || normalPayload["otp"] != nil || !strings.HasPrefix(normalPayload["tag"].(string), "hongshu-msg-") {
		t.Fatalf("unexpected normal push payload: %v", normalPayload)
	}

	// Simulate async AI discovering an OTP where rules initially found none.
	if _, err := a.db.Exec("INSERT INTO messages (id,device_id,fingerprint,receiver,sender,body,timestamp,subscription_id,historical,direction) VALUES (3,'source-phone',?,'+123456789','Bank','Alert digits 998877',?,1,FALSE,'in')", strings.Repeat("2", 64), now); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO message_analysis (message_id,otp,expires_at,rule_version,state,lease_token,revision) VALUES (3,'',0,1,'processing','tok',2)"); err != nil {
		t.Fatal(err)
	}
	var gen int64
	if err := a.db.QueryRow("SELECT generation FROM ai_settings WHERE id=1").Scan(&gen); err != nil {
		t.Fatal(err)
	}
	if err := a.finishAnalysis(context.Background(), &analysisJob{ID: 3, OTP: "", Token: "tok", Settings: AISettings{Generation: gen}}, "otp", "998877", "", false); err != nil {
		t.Fatal(err)
	}
	var aiPushCount int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs WHERE message_id=3 AND device_id=?", d.ID).Scan(&aiPushCount); err != nil || aiPushCount != 1 {
		t.Fatalf("AI OTP discovery did not enqueue push job: count=%d err=%v", aiPushCount, err)
	}
}

func TestIntegrationPushGenericHidesQueuedOTPAndDoesNotRepeatAfterAI(t *testing.T) {
	a, d := pushFixture(t)
	ctx := context.Background()
	if _, err := a.db.Exec("UPDATE messages SET body='Synthetic code 123456' WHERE id=1"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO contacts (phone,name) VALUES ('synthetic','Synthetic issuer')"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO message_analysis (message_id,otp,expires_at,rule_version,state,lease_token,revision) VALUES (1,'',0,1,'processing','claim',1)"); err != nil {
		t.Fatal(err)
	}
	jobs, err := a.claimPushJobs(ctx, time.Now())
	if err != nil || len(jobs) != 1 {
		t.Fatal("claim", err)
	}
	if raw, err := a.buildPushPayload(ctx, jobs[0]); err != nil || string(raw) != pushMessagePayload {
		t.Fatal("queued verification message did not produce the fixed generic alert", err)
	}
	sent := 0
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		sent++
		ttl, err := strconv.Atoi(r.Header.Get("TTL"))
		if err != nil || ttl <= 0 || ttl > 300 || r.Header.Get("Content-Encoding") != "aes128gcm" {
			t.Error("generic delivery must have a short encrypted lifetime")
		}
		return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	if err := a.deliverPushJob(ctx, client, jobs[0]); err != nil || sent != 1 {
		t.Fatal("queued generic delivery", err)
	}
	var gen int64
	if err := a.db.QueryRow("SELECT generation FROM ai_settings WHERE id=1").Scan(&gen); err != nil {
		t.Fatal(err)
	}
	if err := a.finishAnalysis(ctx, &analysisJob{ID: 1, Token: "claim", Settings: AISettings{Generation: gen}}, "otp", "123456", "", false); err != nil {
		t.Fatal(err)
	}
	var jobsLeft int
	var classified bool
	if err := a.db.QueryRow("SELECT (SELECT COUNT(*) FROM push_jobs WHERE device_id=?),otp<>'' FROM message_analysis WHERE message_id=1", d.ID).Scan(&jobsLeft, &classified); err != nil || jobsLeft != 0 || !classified {
		t.Fatal("AI update must persist without a second generic notification", err)
	}
	if raw, err := a.buildPushPayload(ctx, jobs[0]); err != nil || string(raw) != pushMessagePayload {
		t.Fatal("classified OTP changed the generic alert", err)
	}
}

func TestIntegrationPushFreshnessBoundsRetriesAndRejectsInvalidSources(t *testing.T) {
	a, d := pushFixture(t)
	addPushJobs(t, a, d, 6)
	now := time.Now()
	if _, err := a.db.Exec(`UPDATE messages SET
timestamp=CASE id WHEN 1 THEN ? WHEN 2 THEN ? WHEN 6 THEN ? ELSE timestamp END,
direction=IF(id=3,'out','in'), historical=(id=4), device_id=IF(id=5,?,device_id)`,
		now.Add(-6*time.Minute).UnixMilli(), now.Add(time.Minute).UnixMilli(), now.Add(-4*time.Minute).UnixMilli(), d.ID); err != nil {
		t.Fatal(err)
	}
	sent := 0
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		sent++
		ttl, err := strconv.Atoi(r.Header.Get("TTL"))
		if err != nil || ttl <= 0 || ttl > 60 {
			t.Errorf("TTL exceeded the remaining minute: %d", ttl)
		}
		header := make(http.Header)
		header.Set("Retry-After", "120")
		return &http.Response{StatusCode: 429, Header: header, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	if err := a.processPushBatch(context.Background(), client, now); err != nil {
		t.Fatal(err)
	}
	var jobsLeft int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM push_jobs").Scan(&jobsLeft); err != nil || sent != 1 || jobsLeft != 0 || a.pushDropped.Load() != 6 {
		t.Fatalf("unexpected delivery eligibility or retry count sent=%d pending=%d dropped=%d err=%v", sent, jobsLeft, a.pushDropped.Load(), err)
	}
}
