package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	maxFile    = 10 << 20
	maxMessage = maxFile + 64<<10
)

//go:embed open.html
var openPage []byte

type call struct {
	id    string
	body  []byte
	reply chan []byte
}

// server hands each call to the machine it names and the answer back. It keeps
// nothing on disk and can't read what passes.
type server struct {
	tokenHash []byte
	pollFor   time.Duration
	pickupFor time.Duration
	replyFor  time.Duration
	slots     chan struct{}

	mu      sync.Mutex
	queues  map[string]chan *call
	pending map[string]*call
}

func newServer(tokenHash []byte) *server {
	return &server{
		tokenHash: tokenHash,
		pollFor:   25 * time.Second,
		pickupFor: 5 * time.Second,
		replyFor:  60 * time.Second,
		slots:     make(chan struct{}, 16),
		queues:    map[string]chan *call{},
		pending:   map[string]*call{},
	}
}

var routePattern = regexp.MustCompile("^[0-9a-f]{32}$")

func (s *server) handler(appID string) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /o", func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Type", "text/html; charset=utf-8")
		h.Set("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; "+
			"style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("X-Content-Type-Options", "nosniff")
		w.Write(openPage)
	})
	if appID != "" {
		// Lets macOS open links in the app without going through the page.
		site, _ := json.Marshal(map[string]any{"applinks": map[string]any{
			"details": []any{map[string]any{
				"appIDs":     []string{appID},
				"components": []any{map[string]string{"/": "/o", "#": "?*"}},
			}},
		}})
		mux.HandleFunc("GET /.well-known/apple-app-site-association", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Write(site)
		})
	}
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "ok\n")
	})
	mux.HandleFunc("POST /v1/call/{route}", s.allowed(s.call))
	mux.HandleFunc("GET /v1/poll/{route}", s.allowed(s.poll))
	mux.HandleFunc("POST /v1/reply/{id}", s.allowed(s.reply))
	return mux
}

func (s *server) allowed(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		sum := sha256.Sum256([]byte(token))
		if !ok || subtle.ConstantTimeCompare(sum[:], s.tokenHash) != 1 {
			http.Error(w, "not allowed", http.StatusUnauthorized)
			return
		}
		if route := r.PathValue("route"); route != "" && !routePattern.MatchString(route) {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		next(w, r)
	}
}

func (s *server) queue(route string) chan *call {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.queues[route] == nil {
		s.queues[route] = make(chan *call)
	}
	return s.queues[route]
}

// receive reads a message. Only so many are read at once, to bound the memory
// they take; the calls that wait for a file to change are small and don't count.
func (s *server) receive(w http.ResponseWriter, r *http.Request) ([]byte, bool) {
	select {
	case s.slots <- struct{}{}:
		defer func() { <-s.slots }()
	case <-r.Context().Done():
		return nil, false
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxMessage))
	if err != nil {
		http.Error(w, "too large", http.StatusRequestEntityTooLarge)
		return nil, false
	}
	return body, true
}

func (s *server) call(w http.ResponseWriter, r *http.Request) {
	body, ok := s.receive(w, r)
	if !ok {
		return
	}
	id := make([]byte, 16)
	rand.Read(id)
	c := &call{id: hex.EncodeToString(id), body: body, reply: make(chan []byte, 1)}
	s.mu.Lock()
	s.pending[c.id] = c
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.pending, c.id)
		s.mu.Unlock()
	}()

	select {
	case s.queue(r.PathValue("route")) <- c:
	case <-time.After(s.pickupFor):
		http.Error(w, "machine not connected", http.StatusServiceUnavailable)
		return
	case <-r.Context().Done():
		return
	}
	select {
	case answer := <-c.reply:
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Write(answer)
	case <-time.After(s.replyFor):
		http.Error(w, "no answer", http.StatusGatewayTimeout)
	case <-r.Context().Done():
	}
}

func (s *server) poll(w http.ResponseWriter, r *http.Request) {
	select {
	case c := <-s.queue(r.PathValue("route")):
		w.Header().Set("X-Call", c.id)
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Write(c.body)
	case <-time.After(s.pollFor):
		w.WriteHeader(http.StatusNoContent)
	case <-r.Context().Done():
	}
}

func (s *server) reply(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	c := s.pending[r.PathValue("id")]
	s.mu.Unlock()
	if c == nil {
		http.NotFound(w, r)
		return
	}
	body, ok := s.receive(w, r)
	if !ok {
		return
	}
	select {
	case c.reply <- body:
	default:
	}
}
