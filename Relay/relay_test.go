package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type rig struct {
	t      *testing.T
	url    string
	keys   *keys
	agent  *agent
	folder string
}

var counter atomic.Int64

func newRig(t *testing.T, connected bool) *rig {
	t.Setenv("MUDEDIT_RELAY_HOME", filepath.Join(t.TempDir(), "config"))
	k, err := derive(bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte(k.token))
	s := newServer(sum[:])
	s.pollFor, s.pickupFor = 200*time.Millisecond, 300*time.Millisecond
	h := httptest.NewServer(s.handler("TEAM.app"))
	a := newAgent(config{Server: h.URL, Machine: "studio"}, k)
	ctx, stop := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		if connected {
			a.run(ctx)
		}
		close(done)
	}()
	t.Cleanup(func() { stop(); <-done; h.Close() })
	dir, _ := filepath.EvalSymlinks(t.TempDir())
	return &rig{t: t, url: h.URL, keys: k, agent: a, folder: dir}
}

func (r *rig) file(name, text string) string {
	path := filepath.Join(r.folder, name)
	os.MkdirAll(filepath.Dir(path), 0o755)
	if err := os.WriteFile(path, []byte(text), 0o640); err != nil {
		r.t.Fatal(err)
	}
	return path
}

func (r *rig) post(token string, body []byte) (int, []byte) {
	q, _ := http.NewRequest("POST", r.url+"/v1/call/"+r.keys.routeFor("studio"), bytes.NewReader(body))
	q.Header.Set("Authorization", "Bearer "+token)
	a, err := http.DefaultClient.Do(q)
	if err != nil {
		r.t.Fatal(err)
	}
	defer a.Body.Close()
	out, _ := io.ReadAll(a.Body)
	return a.StatusCode, out
}

func (r *rig) ask(h header, data string) (header, string) {
	r.t.Helper()
	h.ID, h.Time = fmt.Sprint("q", counter.Add(1)), time.Now().Unix()
	status, out := r.post(r.keys.token, seal(r.keys.request, h, []byte(data), "studio"))
	if status != 200 {
		r.t.Fatalf("status %d %s", status, out)
	}
	reply, content, err := unseal(r.keys.reply, out, h.ID)
	if err != nil {
		r.t.Fatal(err)
	}
	return reply, string(content)
}

func TestOpenAndSave(t *testing.T) {
	r := newRig(t, true)
	path := r.file("note é.md", "one")
	id, full, err := share(path)
	if err != nil {
		t.Fatal(err)
	}
	if again, _, _ := share(path); again != id {
		t.Error("a file shared twice should keep its link")
	}
	if l := link(config{Server: "https://x", Machine: "m"}, id, full); l != "https://x/o#m/"+id+"/note%20%C3%A9.md" {
		t.Error(l)
	}
	h, text := r.ask(header{Op: "open", Share: id}, "")
	if h.Path != path || text != "one" {
		t.Fatal(h, text)
	}
	one := cksum([]byte("one"))
	if h, _ := r.ask(header{Op: "write", Path: path, Expected: one}, "two"); h.Error != "" {
		t.Fatal(h)
	}
	if h, _ := r.ask(header{Op: "write", Path: path, Expected: one}, "three"); h.Error != "changed" {
		t.Fatal(h)
	}
	if h, _ := r.ask(header{Op: "sum", Path: path}, ""); h.Sum != cksum([]byte("two")) {
		t.Fatal(h)
	}
	info, _ := os.Stat(path)
	left, _ := os.ReadDir(r.folder)
	if info.Mode().Perm() != 0o640 || len(left) != 1 {
		t.Error("mode or leftovers", info.Mode(), left)
	}
	os.Chmod(path, 0o400)
	if h, _ := r.ask(header{Op: "write", Path: path}, "x"); h.Error != "noPermission" {
		t.Error(h)
	}
	os.Remove(path)
	if h, _ := r.ask(header{Op: "read", Path: path}, ""); h.Error != "notFound" {
		t.Error(h)
	}
	unshare([]string{path})
	if h, _ := r.ask(header{Op: "open", Share: id}, ""); h.Error != "notShared" {
		t.Error(h)
	}
}

func TestOnlySharedFiles(t *testing.T) {
	r := newRig(t, true)
	doc := r.file("docs/a.md", "a")
	image := r.file("docs/img/i.png", "png")
	secret := r.file("secret.md", "s")
	outside := r.file("outside.png", "o")
	r.file("docs/other.md", "x")
	os.Symlink(secret, filepath.Join(r.folder, "docs/link.png"))
	os.Symlink(outside, filepath.Join(r.folder, "docs/out.png"))
	share(doc)
	if h, text := r.ask(header{Op: "read", Path: image}, ""); h.Error != "" || text != "png" {
		t.Error("an image below a shared file's folder should open", h)
	}
	for _, p := range []string{
		secret, outside, r.folder + "/docs/other.md", r.folder + "/docs/link.png",
		r.folder + "/docs/out.png", r.folder + "/docs/../secret.md",
		"docs/a.md", "", "/etc/passwd", "/nonexistent.png",
	} {
		for _, op := range []string{"read", "sum", "watch", "write"} {
			if h, text := r.ask(header{Op: op, Path: p}, "x"); h.Error != "notShared" || text != "" {
				t.Error(op, p, h, text)
			}
		}
	}
	if h, _ := r.ask(header{Op: "write", Path: image}, "x"); h.Error != "notShared" {
		t.Error("images are read-only", h)
	}
	if h, _ := r.ask(header{Op: "open", Share: "nope"}, ""); h.Error != "notShared" {
		t.Error(h)
	}
	if _, _, err := share(image); err == nil {
		t.Error("only text files can be shared")
	}
	// A shared file swapped for a link must not lead elsewhere.
	os.Remove(doc)
	os.Symlink(secret, doc)
	if h, _ := r.ask(header{Op: "read", Path: doc}, ""); h.Error != "notShared" {
		t.Error(h)
	}
}

func TestRefusals(t *testing.T) {
	r := newRig(t, true)
	if status, _ := r.post("wrong", nil); status != 401 {
		t.Error("a wrong token got", status)
	}
	path := r.file("a.md", "a")
	share(path)
	h := header{ID: "once", Time: time.Now().Unix(), Op: "read", Path: path}
	message := seal(r.keys.request, h, nil, "studio")
	for i, want := range []string{"", "failed"} {
		_, out := r.post(r.keys.token, message)
		if reply, _, err := unseal(r.keys.reply, out, "once"); err != nil || reply.Error != want {
			t.Error("replay", i, reply, err)
		}
	}
	h.ID, h.Time = "old", time.Now().Add(-time.Hour).Unix()
	old := seal(r.keys.request, h, nil, "studio")
	out, err := r.agent.answer(t.Context(), old)
	if err != nil {
		t.Fatal(err)
	}
	if reply, _, err := unseal(r.keys.reply, out, "old"); err != nil || reply.Error != "failed" {
		t.Error("an old message was accepted")
	}
	// Nor may one be played again to an agent that has just restarted.
	h.ID, h.Time = "before", time.Now().Add(-5*time.Second).Unix()
	out, err = newAgent(r.agent.config, r.keys).answer(t.Context(), seal(r.keys.request, h, nil, "studio"))
	if err != nil {
		t.Fatal(err)
	}
	if reply, _, err := unseal(r.keys.reply, out, "before"); err != nil || reply.Error != "failed" {
		t.Error("a message from before the start was accepted")
	}
	if _, _, err := unseal(r.keys.reply, out, "another"); err == nil {
		t.Error("an answer passed for another request's")
	}
	if _, err := r.agent.answer(t.Context(), seal(r.keys.request, h, nil, "laptop")); err == nil {
		t.Error("a message for another machine was accepted")
	}
	old[len(old)-1] ^= 1
	if _, err := r.agent.answer(t.Context(), old); err == nil {
		t.Error("a damaged message was accepted")
	}
	other, _ := derive(bytes.Repeat([]byte{8}, 32))
	if _, err := r.agent.answer(t.Context(), seal(other.request, h, nil, "studio")); err == nil {
		t.Error("another group's message was accepted")
	}
	if bytes.Contains(seal(r.keys.request, h, []byte("hello text"), ""), []byte("hello")) {
		t.Error("not encrypted")
	}
}

func TestWatch(t *testing.T) {
	r := newRig(t, true)
	path := r.file("a.md", "one")
	share(path)
	one := cksum([]byte("one"))
	var all sync.WaitGroup
	began := time.Now()
	// More than there are pollers and slots: none may hold up the others.
	for range 30 {
		all.Go(func() {
			if h, _ := r.ask(header{Op: "watch", Path: path, Expected: one}, ""); h.Sum != cksum([]byte("two")) {
				t.Error(h)
			}
		})
	}
	time.Sleep(500 * time.Millisecond)
	if h, _ := r.ask(header{Op: "sum", Path: path}, ""); h.Sum != one {
		t.Error(h)
	}
	r.file("a.md", "two")
	all.Wait()
	if took := time.Since(began); took < 500*time.Millisecond || took > 3*time.Second {
		t.Error("took", took)
	}
	if h, _ := r.ask(header{Op: "watch", Path: "/etc/passwd"}, ""); h.Error != "notShared" {
		t.Error(h)
	}
}

func TestMachineAway(t *testing.T) {
	r := newRig(t, false)
	if status, _ := r.post(r.keys.token, []byte("x")); status != 503 {
		t.Error(status)
	}
}

func TestLargeFile(t *testing.T) {
	r := newRig(t, true)
	text := strings.Repeat("0123456789abcdef", maxFile/16)
	path := r.file("big.md", text)
	share(path)
	if h, got := r.ask(header{Op: "read", Path: path}, ""); h.Error != "" || got != text {
		t.Error(h, len(got))
	}
	r.file("big.md", text+"x")
	if h, _ := r.ask(header{Op: "read", Path: path}, ""); h.Error != "tooLarge" {
		t.Error(h)
	}
}

func TestChecksumIsPOSIX(t *testing.T) {
	for _, text := range []string{"", "a", strings.Repeat("héllo\n", 1000)} {
		c := exec.Command("cksum")
		c.Stdin = strings.NewReader(text)
		out, err := c.Output()
		if err != nil || strings.TrimSpace(string(out)) != cksum([]byte(text)) {
			t.Error(string(out), cksum([]byte(text)), err)
		}
	}
}
