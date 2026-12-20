package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/argon2"
)

const iosViewer = "ios"

type app struct {
	detailedPush                      bool
	db                                *sql.DB
	origin, vapidPublic, vapidPrivate string
	passwordSalt, passwordHash        []byte
	secure                            bool
	limitMu                           sync.Mutex
	limits                            map[string]*attempt
	subsMu                            sync.Mutex
	subscribers                       map[chan struct{}]struct{}
	passwordSlots                     chan struct{}
	trustedProxies                    []netip.Prefix
	pushClaimFailures                 atomic.Int64
	pushStateFailures                 atomic.Int64
	pushDeliveryFailures              atomic.Int64
	pushLastSuccess                   atomic.Int64
	pushSuppressed                    atomic.Int64
	pushDropped                       atomic.Int64
	pushClientMu                      sync.Mutex
	// pushClient is shared by deliveries and tests may inject an SSRF-safe equivalent.
	pushClient             *http.Client
	workers                sync.WaitGroup
	wsCheckInterval        time.Duration
	unreadMu               sync.Mutex
	unreadSnapshot         unreadSnapshot
	deviceUnread           map[string]unreadSnapshot
	unreadFlights          map[string]*unreadCall
	unreadQueries          atomic.Int64
	metadataMu             sync.Mutex
	metadataCache          metadataSnapshot
	aiMu                   sync.Mutex
	aiStatusCache          aiStatusSnapshot
	aiClientsMu            sync.Mutex
	aiClients              map[string]*http.Client
	aiErrorMu              sync.Mutex
	aiErrorGeneration      int64
	aiUnknown400           int
	analysisFinishFailures atomic.Int64
	// Liveness and outcome timestamps for operators; /api/ops reports them so a
	// silently stopped worker is visible without reading logs.
	startedAt           time.Time
	pushLastLoop        atomic.Int64
	analysisLastLoop    atomic.Int64
	analysisLastSuccess atomic.Int64
	workersRunning      atomic.Int64
	workersExited       atomic.Int64

	instanceID        string
	pushWake          chan struct{}
	analysisWake      chan struct{}
	backfillWake      chan struct{}
	stateRefresh      chan struct{}
	stateMu           sync.RWMutex
	state             hubState
	stateValid        bool
	stateOnce         sync.Once
	statePollInterval time.Duration
	redis             *redisCache
	redisEvents       chan struct{}
	backfillDone      atomic.Bool
	pushMore          atomic.Bool
}
type attempt struct {
	count int
	until time.Time
}
type Device struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Kind    string `json:"kind"`
	Admin   bool   `json:"admin"`
	Upload  bool   `json:"upload"`
	Notify  bool   `json:"notify"`
	Revoked bool   `json:"revoked"`
	Created int64  `json:"created_at"`
}
type deviceKey struct{}

var errCredential = errors.New("missing credential")
var errAuthUnavailable = errors.New("authentication store unavailable")

func hash(s string) string { b := sha256.Sum256([]byte(s)); return hex.EncodeToString(b[:]) }
func random(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}
func derivePassword(password string, salt []byte) []byte {
	return argon2.IDKey([]byte(password), salt, 2, 19*1024, 1, 32)
}
func newApp(db *sql.DB, origin, password, pub, priv string) (*app, error) {
	u, e := url.Parse(origin)
	if e != nil || u.Host == "" || u.Hostname() == "" || (u.Scheme != "https" && u.Scheme != "http") || u.User != nil || (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" {
		return nil, errors.New("PUBLIC_URL must be an origin")
	}
	if len(password) == 0 || len(password) > 1024 {
		return nil, errors.New("HONGSHU_PASSWORD must contain 1 to 1024 bytes")
	}
	salt := make([]byte, 16)
	if _, e = rand.Read(salt); e != nil {
		return nil, errors.New("password verifier initialization failed")
	}
	return &app{db: db, origin: strings.TrimRight(origin, "/"), vapidPublic: pub, vapidPrivate: priv, passwordSalt: salt, passwordHash: derivePassword(password, salt), secure: u.Scheme == "https", limits: map[string]*attempt{}, subscribers: make(map[chan struct{}]struct{}), passwordSlots: make(chan struct{}, 2), instanceID: random(8), pushWake: make(chan struct{}, 1), analysisWake: make(chan struct{}, 1), backfillWake: make(chan struct{}, 1), stateRefresh: make(chan struct{}, 1), statePollInterval: time.Second, redisEvents: make(chan struct{}, 16), startedAt: time.Now()}, nil
}
func (a *app) passwordMatches(password string) bool {
	if len(password) == 0 || len(password) > 1024 {
		return false
	}
	return subtle.ConstantTimeCompare(derivePassword(password, a.passwordSalt), a.passwordHash) == 1
}
func fail(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}
func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
	d := json.NewDecoder(r.Body)
	d.DisallowUnknownFields()
	if d.Decode(v) != nil {
		fail(w, 400, "invalid_json")
		return false
	}
	if d.Decode(&struct{}{}) != io.EOF {
		fail(w, 400, "invalid_json")
		return false
	}
	return true
}
func device(r *http.Request) Device { return r.Context().Value(deviceKey{}).(Device) }
func (a *app) lookup(r *http.Request) (Device, error) {
	token := ""
	if h := r.Header.Get("Authorization"); strings.HasPrefix(h, "Bearer ") {
		token = strings.TrimPrefix(h, "Bearer ")
	} else if c, e := r.Cookie("hongshu"); e == nil {
		token = c.Value
	}
	var d Device
	if len(token) != 64 {
		return d, errCredential
	}
	if a.db == nil {
		return d, errAuthUnavailable
	}
	err := a.db.QueryRowContext(r.Context(), "SELECT id,name,kind,admin,upload,notify,revoked,created_at FROM devices WHERE token_hash=? AND revoked=FALSE", hash(token)).Scan(&d.ID, &d.Name, &d.Kind, &d.Admin, &d.Upload, &d.Notify, &d.Revoked, &d.Created)
	return d, err
}

// New authenticated routes stay closed to the native viewer until reviewed.
// Match the registered method and pattern, excluding ServeMux's implicit HEAD.
func iosViewerAllowed(r *http.Request) bool {
	if r.Method+" "+r.URL.Path != r.Pattern {
		return false
	}
	switch r.Pattern {
	case "GET /api/me", "GET /api/metadata", "GET /api/recent",
		"GET /api/conversations", "GET /api/messages", "GET /api/sync",
		"GET /api/analysis", "GET /api/analysis/counts", "GET /api/read-state",
		"GET /api/settings", "GET /api/ws",
		"POST /api/messages/read", "POST /api/logout":
		return true
	default:
		return false
	}
}

func (a *app) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		d, e := a.lookup(r)
		if e != nil {
			if errors.Is(e, errCredential) || errors.Is(e, sql.ErrNoRows) {
				fail(w, 401, "unauthorized")
			} else {
				fail(w, 503, "database_unavailable")
			}
			return
		}
		if d.Kind == iosViewer && !iosViewerAllowed(r) {
			fail(w, 403, "forbidden")
			return
		}
		next(w, r.WithContext(context.WithValue(r.Context(), deviceKey{}, d)))
	}
}
func (a *app) cookie(w http.ResponseWriter, token string) {
	http.SetCookie(w, &http.Cookie{Name: "hongshu", Value: token, Path: "/", HttpOnly: true, Secure: a.secure, SameSite: http.SameSiteStrictMode, MaxAge: 365 * 24 * 3600})
}
func (a *app) requestSecure(r *http.Request) bool {
	// Origin is validated by middleware. Never trust arbitrary forwarded-proto.
	return a.secure || r.TLS != nil || strings.HasPrefix(strings.ToLower(r.Header.Get("Origin")), "https://")
}
func (a *app) cookieForRequest(w http.ResponseWriter, r *http.Request, token string) {
	http.SetCookie(w, &http.Cookie{Name: "hongshu", Value: token, Path: "/", HttpOnly: true, Secure: a.requestSecure(r), SameSite: http.SameSiteStrictMode, MaxAge: 365 * 24 * 3600})
}
func (a *app) configureTrustedProxies(value string) error {
	for _, entry := range strings.Split(value, ",") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		prefix, err := netip.ParsePrefix(entry)
		if err != nil {
			return errors.New("TRUSTED_PROXY_CIDRS must contain IP prefixes")
		}
		a.trustedProxies = append(a.trustedProxies, prefix)
	}
	return nil
}
func (a *app) clientAddress(r *http.Request) string {
	ip, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	peer, err := netip.ParseAddr(ip)
	if err != nil {
		return ip
	}
	for _, prefix := range a.trustedProxies {
		if prefix.Contains(peer.Unmap()) {
			// The trusted edge must overwrite this header, not append a client value.
			if forwarded, err := netip.ParseAddr(strings.TrimSpace(r.Header.Get("X-Forwarded-For"))); err == nil {
				return forwarded.Unmap().String()
			}
		}
	}
	return peer.Unmap().String()
}
func (a *app) broadcastChange() {
	a.subsMu.Lock()
	defer a.subsMu.Unlock()
	for ch := range a.subscribers {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
}
func (a *app) allowed(r *http.Request) bool {
	ip := a.clientAddress(r)
	now := time.Now()
	a.limitMu.Lock()
	defer a.limitMu.Unlock()
	for k, v := range a.limits {
		if now.After(v.until) {
			delete(a.limits, k)
		}
	}
	if len(a.limits) > 10000 {
		return false
	}
	v := a.limits[ip]
	if v == nil {
		v = &attempt{until: now.Add(time.Minute)}
		a.limits[ip] = v
	}
	v.count++
	return v.count <= 10
}
func (a *app) loginHandler(w http.ResponseWriter, r *http.Request) {
	if !a.allowed(r) {
		fail(w, 429, "rate_limited")
		return
	}
	var in struct {
		Password string  `json:"password"`
		Name     *string `json:"name"`
		Kind     *string `json:"kind"`
	}
	if !decode(w, r, &in) {
		return
	}
	select {
	case a.passwordSlots <- struct{}{}:
	default:
		fail(w, 503, "authentication_busy")
		return
	}
	matches := a.passwordMatches(in.Password)
	<-a.passwordSlots
	if !matches {
		fail(w, 401, "invalid_password")
		return
	}
	kind := "web"
	if in.Kind != nil && *in.Kind != "" {
		kind = *in.Kind
	}
	if kind != "web" && kind != "android" && kind != iosViewer {
		fail(w, 400, "invalid_device")
		return
	}
	name := "Web browser"
	if kind == "android" {
		name = "Android phone"
	} else if kind == iosViewer {
		name = "iPhone / iPad"
	}
	if in.Name != nil && strings.TrimSpace(*in.Name) != "" {
		if !validName(*in.Name) {
			fail(w, 400, "invalid_device")
			return
		}
		name = strings.TrimSpace(*in.Name)
	}
	admin := (kind == "web")
	tx, e := a.db.BeginTx(r.Context(), nil)
	if e != nil {
		fail(w, 503, "database_unavailable")
		return
	}
	defer tx.Rollback()
	d, token, e := insertDevice(r.Context(), tx, name, kind, admin)
	if e != nil || tx.Commit() != nil {
		fail(w, 503, "database_unavailable")
		return
	}
	a.cookieForRequest(w, r, token)
	writeJSON(w, 200, map[string]any{"device": d, "token": token})
}
func insertDevice(ctx context.Context, tx *sql.Tx, name, kind string, admin bool) (Device, string, error) {
	d := Device{ID: random(16), Name: name, Kind: kind, Admin: admin, Notify: kind != iosViewer, Created: time.Now().UnixMilli()}
	token := random(32)
	_, e := tx.ExecContext(ctx, "INSERT INTO devices (id,name,kind,token_hash,admin,notify,created_at) VALUES (?,?,?,?,?,?,?)", d.ID, d.Name, d.Kind, hash(token), admin, d.Notify, d.Created)
	if e == nil {
		_, e = tx.ExecContext(ctx, "UPDATE metadata_clock SET revision=revision+1 WHERE id=1")
	}
	return d, token, e
}
func validName(s string) bool {
	return len(strings.TrimSpace(s)) > 0 && len(s) <= 100 && !strings.ContainsRune(s, 0)
}
