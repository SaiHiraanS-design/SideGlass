package main

// A minimal WebSocket server: just what the page on this same laptop needs.

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"time"
)

type wsConn struct {
	c  net.Conn
	r  *bufio.Reader
	mu sync.Mutex
}

func upgrade(w http.ResponseWriter, r *http.Request) (*wsConn, error) {
	key := r.Header.Get("Sec-WebSocket-Key")
	hj, ok := w.(http.Hijacker)
	if key == "" || !ok {
		http.Error(w, "websocket only", http.StatusBadRequest)
		return nil, errors.New("not a websocket")
	}
	c, rw, err := hj.Hijack()
	if err != nil {
		return nil, err
	}
	sum := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
	_, err = io.WriteString(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "+
		base64.StdEncoding.EncodeToString(sum[:])+"\r\n\r\n")
	return &wsConn{c: c, r: rw.Reader}, err
}

func (w *wsConn) write(op byte, parts ...[]byte) error {
	n := 0
	for _, p := range parts {
		n += len(p)
	}
	h := []byte{0x80 | op}
	switch {
	case n < 126:
		h = append(h, byte(n))
	case n < 65536:
		h = binary.BigEndian.AppendUint16(append(h, 126), uint16(n))
	default:
		h = binary.BigEndian.AppendUint64(append(h, 127), uint64(n))
	}
	bufs := net.Buffers{h}
	bufs = append(bufs, parts...)
	w.mu.Lock()
	defer w.mu.Unlock()
	w.c.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, err := bufs.WriteTo(w.c)
	return err
}

func (w *wsConn) text(b []byte) error { return w.write(1, b) }

// read returns the next text message. The page only sends short, unsplit ones.
func (w *wsConn) read() ([]byte, error) {
	for {
		var h [2]byte
		if _, err := io.ReadFull(w.r, h[:]); err != nil {
			return nil, err
		}
		n := int(h[1] & 127)
		if n == 126 {
			var e [2]byte
			if _, err := io.ReadFull(w.r, e[:]); err != nil {
				return nil, err
			}
			n = int(binary.BigEndian.Uint16(e[:]))
		}
		if n == 127 || h[1]&128 == 0 || h[0]&128 == 0 {
			return nil, errors.New("unexpected message")
		}
		b := make([]byte, 4+n)
		if _, err := io.ReadFull(w.r, b); err != nil {
			return nil, err
		}
		mask, body := b[:4], b[4:]
		for i := range body {
			body[i] ^= mask[i%4]
		}
		switch h[0] & 15 {
		case 1:
			return body, nil
		case 8:
			return nil, io.EOF
		case 9:
			if err := w.write(10, body); err != nil {
				return nil, err
			}
		}
	}
}
