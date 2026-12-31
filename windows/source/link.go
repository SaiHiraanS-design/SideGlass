package main

// The encrypted connection to the Mac. Mirrors mac/Sources/Wire.swift.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"time"
)

const (
	port      = 47800
	maxRecord = 16 << 20

	macWelcome, macVideo, macPing, macStats = 1, 2, 3, 4
	macCursor, macCursorImage               = 5, 6
	macSwap, macShown, macNeedKey, macLeave = 7, 8, 9, 10
	pcHello, pcAck, pcNeedKey, pcPing       = 10, 11, 12, 13
	pcVideo                                 = 14
)

var errWrongCode = errors.New("wrong code")

type seal struct {
	gcm cipher.AEAD
	n   uint64
}

func newSeal(key []byte) (*seal, error) {
	b, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	g, err := cipher.NewGCM(b)
	return &seal{gcm: g}, err
}

func (s *seal) nonce() []byte {
	n := make([]byte, 12)
	binary.BigEndian.PutUint64(n[4:], s.n)
	s.n++
	return n
}

type link struct {
	c       net.Conn
	in, out *seal
	mu      sync.Mutex
}

type hello struct {
	Name   string `json:"name"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
	// "reverse" means this laptop sends its own screen to the Mac.
	Mode string `json:"mode,omitempty"`
	// The Mac then sends the cursor separately, which is much quicker than inside the video.
	DrawsCursor bool `json:"drawsCursor"`
}

func cleanCode(s string) string {
	return strings.Map(func(r rune) rune {
		if r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, strings.ToUpper(s))
}

func dial(addr, code string, h hello) (*link, error) {
	c, err := net.DialTimeout("tcp4", addr, 3*time.Second)
	if err != nil {
		return nil, err
	}
	l, err := greet(c, code, h)
	if err != nil {
		c.Close()
		return nil, err
	}
	return l, nil
}

func greet(c net.Conn, code string, h hello) (*link, error) {
	c.SetDeadline(time.Now().Add(6 * time.Second))
	me, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	mine := me.PublicKey().Bytes()
	if _, err = c.Write(append([]byte("SGL1"), mine...)); err != nil {
		return nil, err
	}
	head := make([]byte, 36)
	if _, err = io.ReadFull(c, head); err != nil {
		return nil, err
	}
	if string(head[:4]) != "SGL1" {
		return nil, errors.New("that is not SideGlass")
	}
	theirs, err := ecdh.X25519().NewPublicKey(head[4:])
	if err != nil {
		return nil, err
	}
	shared, err := me.ECDH(theirs)
	if err != nil {
		return nil, err
	}
	info := "sideglass-v1" + string(mine) + string(head[4:])
	keys, err := hkdf.Key(sha256.New, shared, []byte(cleanCode(code)), info, 64)
	if err != nil {
		return nil, err
	}
	l := &link{c: c}
	if l.out, err = newSeal(keys[:32]); err != nil {
		return nil, err
	}
	if l.in, err = newSeal(keys[32:]); err != nil {
		return nil, err
	}
	j, _ := json.Marshal(h)
	c.SetDeadline(time.Time{})
	return l, l.send(pcHello, j)
}

func (l *link) send(kind byte, body []byte) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	plain := append([]byte{kind}, body...)
	buf := make([]byte, 4, 4+len(plain)+16)
	buf = l.out.gcm.Seal(buf, l.out.nonce(), plain, nil)
	binary.BigEndian.PutUint32(buf, uint32(len(buf)-4))
	l.c.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, err := l.c.Write(buf)
	return err
}

// read returns one decrypted message. The Mac answers pings, so silence means the link is gone.
func (l *link) read(wait time.Duration) ([]byte, error) {
	l.c.SetReadDeadline(time.Now().Add(wait))
	var h [4]byte
	if _, err := io.ReadFull(l.c, h[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(h[:])
	if n == 0 {
		return nil, errWrongCode
	}
	if n < 17 || n > maxRecord {
		return nil, errors.New("bad message")
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(l.c, b); err != nil {
		return nil, err
	}
	return l.in.gcm.Open(b[:0], l.in.nonce(), b, nil)
}
