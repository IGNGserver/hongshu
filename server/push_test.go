package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	webpush "github.com/SherClockHolmes/webpush-go"
)

type transportFunc func(*http.Request) (*http.Response, error)

func (f transportFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
func TestWebPushStandardEncryption(t *testing.T) {
	recipient, e := ecdh.P256().GenerateKey(rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	auth := make([]byte, 16)
	if _, e = rand.Read(auth); e != nil {
		t.Fatal(e)
	}
	private, public, e := webpush.GenerateVAPIDKeys()
	if e != nil {
		t.Fatal(e)
	}
	sub := webpush.Subscription{Endpoint: "https://push.example.invalid/subscription", Keys: webpush.Keys{P256dh: base64.RawURLEncoding.EncodeToString(recipient.PublicKey().Bytes()), Auth: base64.RawURLEncoding.EncodeToString(auth)}}
	payload := []byte(`{"title":"synthetic notification"}`)
	client := &http.Client{Transport: transportFunc(func(r *http.Request) (*http.Response, error) {
		body, e := io.ReadAll(r.Body)
		if e != nil {
			t.Fatal(e)
		}
		if strings.Contains(string(body), "synthetic notification") {
			t.Fatal("push payload sent in plaintext")
		}
		if r.Header.Get("Content-Encoding") != "aes128gcm" || !strings.HasPrefix(r.Header.Get("Authorization"), "vapid ") || r.Header.Get("TTL") != "86400" {
			t.Fatal("standard Web Push headers missing")
		}
		return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader("")), Header: make(http.Header)}, nil
	})}
	res, e := webpush.SendNotificationWithContext(context.Background(), payload, &sub, &webpush.Options{HTTPClient: client, Subscriber: "mailto:synthetic@example.invalid", VAPIDPublicKey: public, VAPIDPrivateKey: private, TTL: 86400})
	if e != nil {
		t.Fatal("push encryption failed")
	}
	defer res.Body.Close()
	if res.StatusCode != 202 {
		t.Fatal("push delivery contract failed")
	}
}

func TestPushDialOrderPrefersIPv4AndKeepsIPv6(t *testing.T) {
	v6a := net.ParseIP("2001:db8::1")
	v6b := net.ParseIP("2001:db8::2")
	v4 := net.ParseIP("203.0.113.7")
	ordered := pushDialOrder([]net.IP{v6a, v4, v6b})
	if len(ordered) != 3 || ordered[0].To4() == nil || ordered[1].To4() != nil || ordered[2].To4() != nil {
		t.Fatalf("unexpected dial order: %v", ordered)
	}
}

func TestPushExpiredLeaseNeverTouchesNetworkOrStore(t *testing.T) {
	a := &app{} // An expired claim must be rejected even before consulting DB.
	client := &http.Client{Transport: transportFunc(func(*http.Request) (*http.Response, error) {
		t.Fatal("expired lease sent")
		return nil, nil
	})}
	if err := a.deliverPushJob(context.Background(), client, claimedPush{lease: time.Now().Add(-time.Second).UnixMilli()}); err != nil {
		t.Fatal(err)
	}
}

func TestPushRetryAfterAndStatusClassification(t *testing.T) {
	now := time.Date(2026, 11, 7, 12, 0, 0, 0, time.UTC)
	header := make(http.Header)
	header.Set("Retry-After", "90")
	if got := pushRetryAfter(header, now); got != 90*time.Second {
		t.Fatalf("seconds Retry-After = %s", got)
	}
	header.Set("Retry-After", now.Add(2*time.Minute).Format(http.TimeFormat))
	if got := pushRetryAfter(header, now); got != 2*time.Minute {
		t.Fatalf("HTTP-date Retry-After = %s", got)
	}
	header.Set("Retry-After", "not-a-date")
	if got := pushRetryAfter(header, now); got != 0 {
		t.Fatalf("invalid Retry-After = %s", got)
	}
	for _, status := range []int{0, 408, 425, 429, 500, 503} {
		if !retryablePushStatus(status) {
			t.Fatalf("status %d should be retryable", status)
		}
	}
	for _, status := range []int{400, 401, 403, 404, 409, 410, 413, 499} {
		if retryablePushStatus(status) {
			t.Fatalf("status %d should be permanent", status)
		}
	}
}

func TestPushGenericPayloadNeedsNoMessageOrOTPQuery(t *testing.T) {
	a := &app{} // No database. Generic payloads must not even select content.
	if a.pushPreviewMode() != "generic" {
		t.Fatal("default preview mode must hide content")
	}
	for _, id := range []int64{1, 9007199254740993} {
		got, err := a.buildPushPayload(context.Background(), claimedPush{messageID: id, device: "fixture"})
		if err != nil || string(got) != `{"title":"鸿枢","body":"有新短信","tag":"hongshu-new","url":"/"}` {
			t.Fatal("generic payload changed", err)
		}
		if queued, err := a.enqueueDiscoveredOTPPush(context.Background(), id, time.Now()); err != nil || queued {
			t.Fatal("generic mode tried to enqueue for a late classification", err)
		}
	}
}

func TestPushRejectsUnknownPreviewMode(t *testing.T) {
	t.Setenv("HONGSHU_PUSH_PREVIEW_MODE", "unknown")
	t.Setenv("HONGSHU_PASSWORD", "synthetic")
	if err := run(context.Background(), nil); err == nil || !strings.Contains(err.Error(), "HONGSHU_PUSH_PREVIEW_MODE") {
		t.Fatal("expected invalid preview mode to stop startup")
	}
}
