package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net/http"
	"os"
	"sync"
	"time"
)

// agent answers for one machine's shared files. It only ever calls out.
type agent struct {
	config config
	keys   *keys
	client *http.Client
	start  time.Time

	mu   sync.Mutex
	seen map[string]time.Time
}

func newAgent(c config, k *keys) *agent {
	return &agent{
		config: c, keys: k,
		client: &http.Client{Timeout: 90 * time.Second},
		start:  time.Now(),
		seen:   map[string]time.Time{},
	}
}

const pollers = 4

func (a *agent) run(ctx context.Context) {
	var all sync.WaitGroup
	for range pollers {
		all.Go(func() { a.loop(ctx) })
	}
	all.Wait()
}

func (a *agent) loop(ctx context.Context) {
	failure, wait := "", time.Second
	for ctx.Err() == nil {
		err := a.once(ctx)
		if err == nil {
			failure, wait = "", time.Second
			continue
		}
		if ctx.Err() == nil && err.Error() != failure {
			failure = err.Error()
			log.Print(failure)
		}
		select {
		case <-time.After(wait):
		case <-ctx.Done():
		}
		wait = min(wait*2, 30*time.Second)
	}
}

func (a *agent) request(ctx context.Context, method, path string, body []byte) (*http.Response, error) {
	r, err := http.NewRequestWithContext(ctx, method, a.config.Server+path, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	r.Header.Set("Authorization", "Bearer "+a.keys.token)
	return a.client.Do(r)
}

func (a *agent) once(ctx context.Context) error {
	r, err := a.request(ctx, "GET", "/v1/poll/"+a.keys.routeFor(a.config.Machine), nil)
	if err != nil {
		return err
	}
	defer r.Body.Close()
	switch r.StatusCode {
	case http.StatusNoContent:
		return nil
	case http.StatusOK:
	default:
		return fmt.Errorf("the server answered %s", r.Status)
	}
	message, err := io.ReadAll(io.LimitReader(r.Body, maxMessage))
	if err != nil {
		return err
	}
	// Apart, so that a call waiting for a change doesn't keep others waiting.
	go func() {
		answer, err := a.answer(ctx, message)
		if err == nil {
			var sent *http.Response
			if sent, err = a.request(ctx, "POST", "/v1/reply/"+r.Header.Get("X-Call"), answer); err == nil {
				sent.Body.Close()
			}
		}
		if err != nil && ctx.Err() == nil {
			log.Print(err)
		}
	}()
	return nil
}

// fresh refuses a message the server, or anyone, plays a second time. One from
// before the agent started may have been answered by the last one, whose list
// is gone.
func (a *agent) fresh(h header) bool {
	const window = 10 * time.Minute
	age := time.Since(time.Unix(h.Time, 0))
	if h.ID == "" || age > window || age < -window || h.Time < a.start.Unix() {
		return false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for id, at := range a.seen {
		if time.Since(at) > 2*window {
			delete(a.seen, id)
		}
	}
	if _, known := a.seen[h.ID]; known {
		return false
	}
	a.seen[h.ID] = time.Now()
	return true
}

func (a *agent) answer(ctx context.Context, message []byte) ([]byte, error) {
	h, data, err := unseal(a.keys.request, message, a.config.Machine)
	if err != nil {
		return nil, err
	}
	var reply header
	var content []byte
	if a.fresh(h) {
		reply, content, err = perform(ctx, h, data)
	} else {
		err = errors.New("The request came too late. If this goes on, check the clocks of the two machines.")
	}
	if err != nil {
		content = nil
		reply = header{Error: "failed", Detail: err.Error()}
		for code, known := range map[string]error{
			"notShared": errNotShared, "changed": errChanged, "tooLarge": errTooLarge,
			"notFound": fs.ErrNotExist, "noPermission": fs.ErrPermission,
		} {
			if errors.Is(err, known) {
				reply = header{Error: code}
			}
		}
	}
	// Bound to the request it answers.
	return seal(a.keys.reply, reply, content, h.ID), nil
}

// watchFor is within the time the server gives a call.
const watchFor = 25 * time.Second

// watch answers once the file is no longer at the checksum known, or after a
// while with that same one.
func watch(ctx context.Context, path, known string) (string, error) {
	var seen fs.FileInfo
	for end := time.Now().Add(watchFor); ; {
		info, err := os.Stat(path)
		if err != nil {
			return "", err
		}
		if seen == nil || !info.ModTime().Equal(seen.ModTime()) || info.Size() != seen.Size() || !os.SameFile(info, seen) {
			seen = info
			data, err := readFile(path)
			if err != nil {
				return "", err
			}
			if sum := cksum(data); sum != known {
				return sum, nil
			}
		}
		if time.Now().After(end) {
			return known, nil
		}
		select {
		case <-time.After(200 * time.Millisecond):
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
}

func perform(ctx context.Context, h header, data []byte) (reply header, content []byte, err error) {
	path := h.Path
	if h.Op == "open" {
		shares, err := loadShares()
		if err != nil {
			return reply, nil, err
		}
		if path = shares[h.Share]; path == "" {
			return reply, nil, errNotShared
		}
	}
	reply.Path = path
	if path, err = permitted(path, h.Op == "write"); err != nil {
		return
	}
	switch h.Op {
	case "open", "read":
		content, err = readFile(path)
	case "sum":
		if content, err = readFile(path); err == nil {
			reply.Sum, content = cksum(content), nil
		}
	case "watch":
		reply.Sum, err = watch(ctx, path, h.Expected)
	case "write":
		err = writeFile(path, data, h.Expected)
	default:
		err = errors.New("unknown request")
	}
	return
}
