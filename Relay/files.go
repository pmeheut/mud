package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// config is what a machine knows; MudEdit reads the same file.
type config struct {
	Server  string `json:"server"`
	Secret  string `json:"secret"`
	Machine string `json:"machine"`
}

func folder() string {
	if f := os.Getenv("MUDEDIT_RELAY_HOME"); f != "" {
		return f
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "mudedit")
}

func saveJSON(name string, value any) error {
	if err := os.MkdirAll(folder(), 0o700); err != nil {
		return err
	}
	text, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	t, err := os.CreateTemp(folder(), "."+name) // Readable by its owner only.
	if err != nil {
		return err
	}
	defer os.Remove(t.Name())
	_, err = t.Write(append(text, '\n'))
	if err = errors.Join(err, t.Close()); err != nil {
		return err
	}
	return os.Rename(t.Name(), filepath.Join(folder(), name))
}

func loadConfig() (c config, k *keys, err error) {
	text, err := os.ReadFile(filepath.Join(folder(), "relay.json"))
	if errors.Is(err, fs.ErrNotExist) {
		return c, nil, errors.New("this machine isn't set up: run setup or join first")
	}
	if err == nil {
		err = json.Unmarshal(text, &c)
	}
	if err != nil {
		return c, nil, err
	}
	secret, err := base64.RawURLEncoding.DecodeString(c.Secret)
	if err != nil {
		return c, nil, err
	}
	k, err = derive(secret)
	return c, k, err
}

// loadShares gives the files this machine lets the others open: link id to path.
func loadShares() (map[string]string, error) {
	shares := map[string]string{}
	text, err := os.ReadFile(filepath.Join(folder(), "shares.json"))
	if errors.Is(err, fs.ErrNotExist) {
		return shares, nil
	}
	if err == nil {
		err = json.Unmarshal(text, &shares)
	}
	return shares, err
}

// withShares changes the list, one process at a time.
func withShares(change func(map[string]string)) error {
	if err := os.MkdirAll(folder(), 0o700); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(folder(), ".lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	shares, err := loadShares()
	if err != nil {
		return err
	}
	change(shares)
	return saveJSON("shares.json", shares)
}

var textKinds = map[string]bool{
	".md": true, ".markdown": true, ".mkd": true, ".mdown": true, ".txt": true,
}

func share(path string) (id, full string, err error) {
	if full, err = filepath.Abs(path); err != nil {
		return
	}
	if full, err = filepath.EvalSymlinks(full); err != nil {
		return
	}
	info, err := os.Stat(full)
	if err != nil {
		return
	}
	if !info.Mode().IsRegular() || !textKinds[strings.ToLower(filepath.Ext(full))] {
		return "", "", errors.New("only Markdown and text files can be shared")
	}
	err = withShares(func(shares map[string]string) {
		for known, p := range shares {
			if p == full {
				id = known
				return
			}
		}
		random := make([]byte, 16)
		rand.Read(random)
		id = base64.RawURLEncoding.EncodeToString(random)
		shares[id] = full
	})
	return
}

var imageKinds = map[string]bool{
	".png": true, ".jpg": true, ".jpeg": true, ".gif": true, ".svg": true,
	".webp": true, ".bmp": true, ".ico": true, ".avif": true, ".heic": true,
	".tif": true, ".tiff": true,
}

var (
	errNotShared = errors.New("not shared")
	errTooLarge  = errors.New("too large")
	errChanged   = errors.New("changed")
)

// permitted gives the real path of a file another machine may use: a shared one,
// or, only to be read, an image beside or below a shared one.
func permitted(path string, write bool) (string, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return "", errNotShared
	}
	shares, err := loadShares()
	if err != nil {
		return "", err
	}
	shared := false
	for _, p := range shares {
		shared = shared || p == path
	}
	real, err := filepath.EvalSymlinks(path)
	if shared {
		if err != nil {
			return "", err
		}
		// Replaced by a link to somewhere else since.
		if real != path {
			return "", errNotShared
		}
		return path, nil
	}
	// The same answer whether or not it exists, so nothing can be probed.
	if err != nil || write || !imageKinds[strings.ToLower(filepath.Ext(real))] {
		return "", errNotShared
	}
	for _, p := range shares {
		if strings.HasPrefix(real, strings.TrimSuffix(filepath.Dir(p), "/")+"/") {
			return real, nil
		}
	}
	return "", errNotShared
}

func readFile(path string) ([]byte, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errNotShared
	}
	if info.Size() > maxFile {
		return nil, errTooLarge
	}
	return os.ReadFile(path)
}

// writeFile replaces a file still at the checksum expected ("" for any), through
// a temporary one so that a stop halfway leaves the original.
func writeFile(path string, data []byte, expected string) error {
	check := func() error {
		if expected == "" {
			return nil
		}
		now, err := readFile(path)
		if err == nil && cksum(now) != expected {
			err = errChanged
		}
		return err
	}
	if err := check(); err != nil {
		return err
	}
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	// A replacement would get around a read-only file.
	f, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	f.Close()
	t, err := os.CreateTemp(filepath.Dir(path), ".mudedit.")
	if err != nil {
		return err
	}
	defer os.Remove(t.Name())
	_, err = t.Write(data)
	if err = errors.Join(err, t.Chmod(info.Mode().Perm()), t.Sync(), t.Close()); err != nil {
		return err
	}
	if err := check(); err != nil {
		return err
	}
	return os.Rename(t.Name(), path)
}
