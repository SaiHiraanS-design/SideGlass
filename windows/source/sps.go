package main

// H.264 video starts with an "SPS", a small settings block. If it does not say "frames never arrive
// out of order", Windows decoders hold several frames back just in case, which adds delay.
// patchVideo adds that promise. (It is true: the Mac never reorders frames.)

import (
	"bytes"
	"errors"
	"fmt"
)

type bitReader struct {
	b   []byte
	pos int
	bad bool
}

func (r *bitReader) bit() uint32 {
	if r.pos >= len(r.b)*8 {
		r.bad = true
		return 0
	}
	v := r.b[r.pos/8] >> (7 - r.pos%8) & 1
	r.pos++
	return uint32(v)
}
func (r *bitReader) u(n int) uint32 {
	var v uint32
	for ; n > 0; n-- {
		v = v<<1 | r.bit()
	}
	return v
}
func (r *bitReader) ue() uint32 {
	z := 0
	for r.bit() == 0 {
		if z++; z > 31 || r.bad {
			r.bad = true
			return 0
		}
	}
	return 1<<z - 1 + r.u(z)
}

type bitWriter struct {
	b []byte
	n int
}

func (w *bitWriter) bit(v uint32) {
	if w.n%8 == 0 {
		w.b = append(w.b, 0)
	}
	w.b[w.n/8] |= byte(v&1) << (7 - w.n%8)
	w.n++
}
func (w *bitWriter) u(v uint32, n int) {
	for n--; n >= 0; n-- {
		w.bit(v >> n)
	}
}
func (w *bitWriter) ue(v uint32) {
	v++
	n := 0
	for v>>n > 1 {
		n++
	}
	w.u(0, n)
	w.u(v, n+1)
}

func skipScaling(r *bitReader, size int) {
	last, next := int32(8), int32(8)
	for i := 0; i < size; i++ {
		if next != 0 {
			k := r.ue()
			d := int32(k+1) / 2
			if k%2 == 0 {
				d = -int32(k / 2)
			}
			next = (last + d + 256) % 256
		}
		if next != 0 {
			last = next
		}
	}
}

func skipHRD(r *bitReader) {
	n := r.ue()
	r.u(8)
	for i := uint32(0); i <= n && !r.bad; i++ {
		r.ue()
		r.ue()
		r.u(1)
	}
	r.u(20)
}

// patchSPS takes and returns a whole SPS unit, without its start code.
func patchSPS(nal []byte) ([]byte, error) {
	if len(nal) < 5 {
		return nil, errors.New("short SPS")
	}
	raw := bytes.ReplaceAll(nal, []byte{0, 0, 3}, []byte{0, 0})
	r := &bitReader{b: raw}
	r.u(8)
	profile := r.u(8)
	r.u(16)
	r.ue()
	switch profile {
	case 100, 110, 122, 244, 44, 83, 86, 118, 128:
		chroma := r.ue()
		if chroma == 3 {
			r.u(1)
		}
		r.ue()
		r.ue()
		r.u(1)
		if r.u(1) == 1 {
			lists := 8
			if chroma == 3 {
				lists = 12
			}
			for i := 0; i < lists; i++ {
				if r.u(1) == 1 {
					if i < 6 {
						skipScaling(r, 16)
					} else {
						skipScaling(r, 64)
					}
				}
			}
		}
	}
	r.ue()
	switch r.ue() {
	case 0:
		r.ue()
	case 1:
		r.u(1)
		r.ue()
		r.ue()
		for n := r.ue(); n > 0 && !r.bad; n-- {
			r.ue()
		}
	}
	refs := r.ue()
	r.u(1)
	r.ue()
	r.ue()
	if r.u(1) == 0 {
		r.u(1)
	}
	r.u(1)
	if r.u(1) == 1 {
		for i := 0; i < 4; i++ {
			r.ue()
		}
	}
	vuiFlag := r.pos
	hasVUI := r.u(1) == 1
	if hasVUI {
		if r.u(1) == 1 && r.u(8) == 255 {
			r.u(32)
		}
		if r.u(1) == 1 {
			r.u(1)
		}
		if r.u(1) == 1 {
			r.u(4)
			if r.u(1) == 1 {
				r.u(24)
			}
		}
		if r.u(1) == 1 {
			r.ue()
			r.ue()
		}
		if r.u(1) == 1 {
			r.u(32)
			r.u(32)
			r.u(1)
		}
		a := r.u(1) == 1
		if a {
			skipHRD(r)
		}
		b := r.u(1) == 1
		if b {
			skipHRD(r)
		}
		if a || b {
			r.u(1)
		}
		r.u(1)
	}
	end := r.pos // here the "bitstream restriction" part begins
	if r.bad {
		return nil, errors.New("SPS ended early")
	}
	w := &bitWriter{}
	copyTo := end
	if !hasVUI {
		copyTo = vuiFlag
	}
	c := &bitReader{b: raw}
	for i := 0; i < copyTo; i++ {
		w.bit(c.bit())
	}
	if !hasVUI {
		w.bit(1)
		w.u(0, 8) // every optional VUI part is absent
	}
	w.bit(1) // bitstream_restriction_flag
	w.bit(1)
	w.ue(0)
	w.ue(0)
	w.ue(16)
	w.ue(16)
	w.ue(0) // frames that may arrive out of order
	w.ue(max(refs, 1))
	w.bit(1) // end marker

	out := make([]byte, 0, len(w.b)+4)
	zeros := 0
	for _, v := range w.b {
		if zeros >= 2 && v <= 3 {
			out = append(out, 3)
			zeros = 0
		}
		out = append(out, v)
		if v == 0 {
			zeros++
		} else {
			zeros = 0
		}
	}
	return out, nil
}

var startCode = []byte{0, 0, 0, 1}

// patchVideo rewrites the SPS at the start of a keyframe and returns the codec name the browser needs.
func patchVideo(v []byte) (out []byte, codec string) {
	if len(v) < 9 || !bytes.HasPrefix(v, startCode) || v[4]&31 != 7 {
		return v, ""
	}
	end := bytes.Index(v[4:], startCode)
	if end < 0 {
		return v, ""
	}
	nal := v[4 : 4+end]
	codec = fmt.Sprintf("avc1.%02x%02x%02x", nal[1], nal[2], nal[3])
	fixed, err := patchSPS(nal)
	if err != nil {
		return v, codec
	}
	out = append(append([]byte{}, startCode...), fixed...)
	return append(out, v[4+end:]...), codec
}
