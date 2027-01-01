package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
)

// Everything the machines of one group say to each other is encrypted with keys
// derived from a secret only they hold. The server gets a token derived from the
// same secret, which says who may use it and reveals nothing else.
type keys struct {
	token          string
	request, reply cipher.AEAD
	route          []byte
}

func derive(secret []byte) (*keys, error) {
	if len(secret) != 32 {
		return nil, errors.New("the secret must be 32 bytes")
	}
	key := func(label string) []byte {
		k, err := hkdf.Key(sha256.New, secret, nil, "mudedit-relay v1 "+label, 32)
		if err != nil {
			panic(err)
		}
		return k
	}
	aead := func(label string) cipher.AEAD {
		block, err := aes.NewCipher(key(label))
		if err != nil {
			panic(err)
		}
		gcm, err := cipher.NewGCM(block)
		if err != nil {
			panic(err)
		}
		return gcm
	}
	return &keys{
		token:   base64.RawURLEncoding.EncodeToString(key("token")),
		request: aead("request"),
		reply:   aead("reply"),
		route:   key("route"),
	}, nil
}

// routeFor is the name the server knows a machine by.
func (k *keys) routeFor(machine string) string {
	sum := sha256.Sum256(append(append([]byte{}, k.route...), machine...))
	return hex.EncodeToString(sum[:16])
}

// header is the JSON part of a message; a file's bytes follow it.
type header struct {
	// Request
	ID       string `json:"id,omitempty"`
	Time     int64  `json:"time,omitempty"`
	Op       string `json:"op,omitempty"`
	Share    string `json:"share,omitempty"`
	Expected string `json:"expected,omitempty"`
	// Reply
	Error  string `json:"error,omitempty"`
	Detail string `json:"detail,omitempty"`
	Sum    string `json:"sum,omitempty"`
	// Both
	Path string `json:"path,omitempty"`
}

func seal(a cipher.AEAD, h header, data []byte, context string) []byte {
	text, _ := json.Marshal(h)
	plain := binary.BigEndian.AppendUint32(nil, uint32(len(text)))
	plain = append(append(plain, text...), data...)
	nonce := make([]byte, a.NonceSize())
	rand.Read(nonce)
	return a.Seal(nonce, nonce, plain, []byte(context))
}

func unseal(a cipher.AEAD, message []byte, context string) (h header, data []byte, err error) {
	bad := errors.New("unreadable message")
	n := a.NonceSize()
	if len(message) < n {
		return h, nil, bad
	}
	plain, err := a.Open(nil, message[:n], message[n:], []byte(context))
	if err != nil || len(plain) < 4 {
		return h, nil, bad
	}
	size := uint64(binary.BigEndian.Uint32(plain))
	if size > uint64(len(plain)-4) {
		return h, nil, bad
	}
	if json.Unmarshal(plain[4:4+size], &h) != nil {
		return h, nil, bad
	}
	return h, plain[4+size:], nil
}
